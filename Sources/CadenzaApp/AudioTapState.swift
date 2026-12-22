import AVFoundation
import CadenzaCore
import Foundation

/// Thread-safe sample ring for the audio tap. Holds recent performance
/// samples at the device rate; hands out one window per transcription step
/// and trims what the next window can no longer need.
final class AudioTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var ring: [Float] = []
    /// absolute sample index (since stream start) of ring[0]
    private var ringStart = 0
    private var rate: Double = 44100
    /// the tier's geometry: window spans and the ring's history budget
    private var plan: WindowPlan = .standard
    /// rms of the most recent tap buffer, read by the level timer on main
    private var latestLevel: Float = 0
    /// Per-buffer peaks let the main thread answer silence questions without
    /// scanning the whole ring while the realtime tap waits for this lock.
    private struct PeakBucket {
        let start: Int
        let end: Int
        let peak: Float
    }
    private var peakBuckets: [PeakBucket] = []
    private var peakBucketStart = 0
    /// the streaming recording of the raw microphone; untouched by gain
    /// and tuning, so the .wav is the piano as it was heard
    private var recording: WavWriter.Sink?
    /// Samples the sink has not written yet. The tap only copies them here:
    /// a disk write must never happen on the thread that is capturing audio.
    private var staging: [Float] = []
    private var stagedCount = 0
    /// stretch applied at append: a4/440, slowing content so a piano tuned
    /// sharp of A=440 still lands on a 440-referenced model
    private var pitchRatio: Double = 1.0
    /// the user's input gain, folded into the model path at append
    private var gainValue: Float = 1.0
    /// Absolute number of normalized samples produced. Every output sample is
    /// addressed from this index, so fractional chunk lengths cannot accumulate
    /// into a read-head drift.
    private var modelSampleCount = 0
    /// A few raw samples before the current chunk, enough for interpolation at
    /// a chunk boundary. `stretchHistoryStart` is their absolute raw index.
    private var stretchHistory: [Float] = []
    private var stretchHistoryStart = 0
    /// Total raw samples seen, the other side of the tuning conversion.
    private var rawConsumed = 0
    /// The raw last minute, kept while "keep the last minute" is on. Raw is
    /// what the kept take should sound like: no gain, no tuning stretch, the
    /// piano as the microphone heard it. Sixty seconds of mono float is
    /// twelve megabytes, and nothing here ever grows past the cap.
    private var retro: [Float] = []
    private var retroCap = 0
    private var rawRate: Double = 44100

    func reset(rate: Double, plan: WindowPlan = .standard, tuningA4: Double = 440,
               gain: Float = 1.0, retroSeconds: Double = 0) {
        lock.lock()
        defer { lock.unlock() }
        ring = []
        peakBuckets = []
        peakBucketStart = 0
        latestLevel = 0
        rawRate = rate
        retroCap = retroSeconds > 0 ? Int(retroSeconds * rate) : 0
        retro = []
        retro.reserveCapacity(min(retroCap, Int(rate * 65)))
        ring.reserveCapacity(Int(plan.ringHistorySeconds * rate) + Self.trimSlack(rate: rate))
        ringStart = 0
        // The append path already resamples the raw stream into a
        // 440-referenced signal. Its samples still arrive at the device rate;
        // relabelling them as rate / pitchRatio would correct the pitch twice.
        pitchRatio = tuningA4 > 0 ? tuningA4 / 440.0 : 1.0
        gainValue = gain
        self.rate = rate
        self.plan = plan
        modelSampleCount = 0
        stretchHistory = []
        stretchHistoryStart = 0
        rawConsumed = 0
    }

    /// Streams the raw microphone capture straight to a temp wav file, so a
    /// long session costs no RAM. Call sites: startRecording when capture
    /// begins, finishRecording when the session ends and saveSession moves
    /// the file into the session folder.
    func startRecording(url: URL) {
        lock.lock()
        defer { lock.unlock() }
        recording?.close()
        // The sink receives raw microphone samples, not the pitch-normalized
        // model path, so its header must always use the raw device rate.
        recording = WavWriter.Sink(url: url, rate: rawRate)
        // two seconds of slack: the drain runs twice a second, so this only
        // fills when the disk itself stalls
        staging = [Float](repeating: 0, count: Int(rawRate * 2))
        stagedCount = 0
    }

    /// Hands the staged capture to the wav sink on the caller's thread. The
    /// tap never writes: it copies into the staging buffer under the lock,
    /// which is a memcpy rather than a file write.
    func drainRecording() {
        lock.lock()
        let sink = recording
        let count = stagedCount
        guard count > 0, sink != nil else {
            lock.unlock()
            return
        }
        let chunk = Array(staging[0..<count])
        stagedCount = 0
        lock.unlock()
        sink?.append(chunk)
    }

    /// Finalizes the streaming wav and hands back its url, or nil when
    /// nothing had been recorded.
    func finishRecording() -> URL? {
        drainRecording()
        lock.lock()
        defer { lock.unlock() }
        guard let recording, recording.frameCount > 0 else {
            recording?.close()
            self.recording = nil
            return nil
        }
        recording.close()
        let url = recording.url
        self.recording = nil
        return url
    }

    /// Discards the recording in progress and deletes its file.
    func discardRecording() {
        lock.lock()
        defer { lock.unlock() }
        recording?.closeAndDelete()
        recording = nil
    }

    /// Convenience for the probes, which hold an array already.
    func append(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { append($0) }
    }

    /// The capture path. Takes a pointer so the tap does not have to allocate
    /// an array per buffer on the audio thread.
    func append(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        // Model path: gain and tuning are applied once. Output sample n is
        // always raw sample n / pitchRatio in the absolute stream; only the
        // four samples around a chunk boundary need to be remembered.
        var modelPath: [Float]? = nil
        let chunkStart = rawConsumed
        let chunkEnd = chunkStart + samples.count
        if pitchRatio != 1.0 || gainValue != 1.0 {
            // Do not emit an output whose interpolation needs a raw sample
            // that has not arrived yet. This bound is computed from the total
            // stream, never from a rounded per-chunk read head.
            let availableEnd = Int((Double(chunkEnd - 1) * pitchRatio).rounded(.down)) + 1
            let newModelSampleCount = max(modelSampleCount, availableEnd)
            let outCount = max(0, newModelSampleCount - modelSampleCount)
            var out = [Float]()
            out.reserveCapacity(outCount)
            for n in 0..<outCount {
                let outputIndex = modelSampleCount + n
                let position = Double(outputIndex) / pitchRatio
                let left = Int(position.rounded(.down))
                let fraction = position - Double(left)
                let a = rawSample(at: left, chunk: samples, chunkStart: chunkStart)
                let b = rawSample(at: left + 1, chunk: samples, chunkStart: chunkStart)
                out.append((a + (b - a) * Float(fraction)) * gainValue)
            }
            modelSampleCount = newModelSampleCount
            modelPath = out
        } else {
            modelSampleCount = chunkEnd
        }
        rawConsumed = chunkEnd
        if modelPath != nil {
            updateStretchHistory(with: samples, rawEnd: chunkEnd)
        }
        if retroCap > 0 {
            retro.append(contentsOf: samples)
            if retro.count > retroCap + Int(rawRate) {
                retro.removeFirst(retro.count - retroCap)
            }
        }
        let appendedCount: Int
        if let modelPath {
            appendedCount = modelPath.count
            ring.append(contentsOf: modelPath)
        } else {
            appendedCount = samples.count
            ring.append(contentsOf: samples)
        }
        let bucketEnd = ringStart + ring.count
        let bucketStart = bucketEnd - appendedCount
        var bucketPeak: Float = 0
        for index in (ring.count - appendedCount)..<ring.count {
            bucketPeak = max(bucketPeak, abs(ring[index]))
        }
        peakBuckets.append(PeakBucket(start: bucketStart, end: bucketEnd, peak: bucketPeak))
        if recording != nil {
            // copy, never write: the drain moves it to the file
            let needed = stagedCount + samples.count
            if needed > staging.count {
                // rare: the disk stalled for longer than the slack
                staging.append(contentsOf: repeatElement(0, count: needed - staging.count))
            }
            if let destination = staging.withUnsafeMutableBufferPointer({ $0.baseAddress }) {
                var offset = stagedCount
                for sample in samples {
                    destination[offset] = sample
                    offset += 1
                }
                stagedCount = needed
            }
        }
        var sum = 0.0
        for sample in samples { sum += Double(sample) * Double(sample) }
        latestLevel = Float(sqrt(sum / Double(max(samples.count, 1))))
        // Keep what a window could still reach back to; older audio can no
        // longer be needed. Trimming runs in batches: every removeFirst moves
        // the live history, so doing it per 85 ms buffer meant memmoving
        // megabytes a dozen times a second for no reason.
        let cap = Int(plan.ringHistorySeconds * rate)
        if ring.count > cap + Self.trimSlack(rate: rate) {
            let drop = ring.count - cap
            ring.removeFirst(drop)
            ringStart += drop
        }
        prunePeakBuckets(before: ringStart)
    }

    /// How much history may pile up above the cap before a trim pays for
    /// itself: a few seconds of audio, well under a window's worth.
    private static func trimSlack(rate: Double) -> Int {
        Int((rate * 4).rounded())
    }

    /// Reads an absolute raw index from the current chunk or the small
    /// boundary history. The final clamp is only for an exact endpoint whose
    /// interpolation fraction is zero; normal output never reads ahead.
    private func rawSample(
        at index: Int, chunk: UnsafeBufferPointer<Float>, chunkStart: Int
    ) -> Float {
        let local = index - chunkStart
        if local >= 0 && local < chunk.count { return chunk[local] }
        let historyIndex = index - stretchHistoryStart
        if historyIndex >= 0 && historyIndex < stretchHistory.count {
            return stretchHistory[historyIndex]
        }
        if local < 0 { return stretchHistory.first ?? chunk.first ?? 0 }
        return chunk.last ?? stretchHistory.last ?? 0
    }

    /// Keeps just the raw samples needed by the next chunk's interpolation.
    private func updateStretchHistory(
        with samples: UnsafeBufferPointer<Float>, rawEnd: Int
    ) {
        let keep = 4
        if samples.count >= keep {
            stretchHistory = Array(samples[(samples.count - keep)..<samples.count])
        } else {
            var combined = stretchHistory
            combined.append(contentsOf: samples)
            if combined.count > keep { combined.removeFirst(combined.count - keep) }
            stretchHistory = combined
        }
        stretchHistoryStart = rawEnd - stretchHistory.count
    }

    func currentLevel() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return latestLevel
    }

    /// Peak amplitude in the newest `seconds` of audio. The transcription
    /// engine asks this before it spends a decode: a window of silence has
    /// nothing to transcribe, and skipping it is the difference between a
    /// warm laptop and a cool one during a practice session.
    func recentPeak(seconds: Double) -> Float {
        lock.lock()
        defer { lock.unlock() }
        let span = Int((max(0, seconds) * rate).rounded())
        let end = ringStart + ring.count
        let from = max(ringStart, end - span)
        // Never prune to the caller's `from`: a short query must not discard
        // buckets a later, longer query still needs. Append prunes only to
        // ringStart, the actual retention boundary.
        prunePeakBuckets(before: ringStart)
        var peak: Float = 0
        guard peakBucketStart < peakBuckets.count else { return 0 }
        for index in peakBucketStart..<peakBuckets.count {
            let bucket = peakBuckets[index]
            guard bucket.end > from, bucket.start < end else { continue }
            if bucket.start >= from {
                peak = max(peak, bucket.peak)
            } else {
                // Only the first, partially covered buffer needs a scalar
                // read. All later buffers are represented by their maximum.
                let lower = max(from, bucket.start, ringStart)
                let upper = min(end, bucket.end)
                for sample in lower..<upper {
                    peak = max(peak, abs(ring[sample - ringStart]))
                }
            }
        }
        return peak
    }

    /// Drops buckets that can no longer intersect the requested ring range.
    /// Compaction is amortized; the audio callback never removes one element
    /// at a time from the front of a large array.
    private func prunePeakBuckets(before: Int) {
        while peakBucketStart < peakBuckets.count,
              peakBuckets[peakBucketStart].end <= before {
            peakBucketStart += 1
        }
        if peakBucketStart >= 128 {
            peakBuckets.removeFirst(peakBucketStart)
            peakBucketStart = 0
        }
    }

    /// The raw last `seconds` of capture, oldest first, with the content
    /// second the slice starts at: a kept take is cut to its notes by that
    /// number. nil while the setting is off or nothing has arrived.
    func retroAudio(seconds: Double) -> (samples: [Float], rate: Double, startSeconds: Double)? {
        lock.lock()
        defer { lock.unlock() }
        guard retroCap > 0, !retro.isEmpty else { return nil }
        let span = min(retro.count, Int(seconds * rawRate))
        guard span > 0 else { return nil }
        let from = retro.count - span
        let startSample = rawConsumed - retro.count + from
        return (Array(retro[from...]), rawRate, Double(max(startSample, 0)) / rawRate)
    }

    func receivedSeconds() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return Double(ringStart + ring.count) / rate
    }

    func deviceRate() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return rate
    }

    /// The rate of the untouched microphone samples and of the WAV sink.
    func rawDeviceRate() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return rawRate
    }

    /// Converts a pitch-normalized content time back to the raw capture clock.
    /// The sample-domain tuning stretch changes duration by `pitchRatio`.
    func rawSeconds(forContentSeconds seconds: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return seconds / (pitchRatio > 0 ? pitchRatio : 1.0)
    }

    /// Returns the window `index`'s full content, or nil while not enough of
    /// it has arrived. Window `index` covers performance seconds
    /// `index * stepSeconds - padSeconds` through `+ segmentSeconds`.
    func takeWindow(index: Int) -> [Float]? {
        lock.lock()
        let plan = self.plan
        let rate = self.rate
        lock.unlock()
        let stepSeconds = plan.stepWallSeconds
        let startSeconds = Double(index) * stepSeconds - plan.padSeconds
        let endSeconds = startSeconds + plan.segmentSeconds
        let startSample = Int((startSeconds * rate).rounded())
        let endSample = Int((endSeconds * rate).rounded())

        lock.lock()
        defer { lock.unlock() }
        guard ringStart + ring.count >= endSample else { return nil }
        var out = [Float](repeating: 0, count: max(endSample - startSample, 0))
        let from = max(startSample, ringStart)
        let to = min(endSample, ringStart + ring.count)
        if to > from {
            out.replaceSubrange((from - startSample)..<(to - startSample),
                                with: ring[(from - ringStart)..<(to - ringStart)])
        }
        // the next window starts one step later; everything before is spent
        let nextStartSample = Int(((Double(index + 1) * stepSeconds - plan.padSeconds) * rate).rounded())
        if nextStartSample > ringStart {
            let drop = min(nextStartSample - ringStart, ring.count)
            ring.removeFirst(drop)
            ringStart += drop
        }
        return out
    }

    /// The newest model-path audio after `cursor`, for the instantaneous
    /// strike detector. It reads forward only: audio that has already been
    /// trimmed from the ring can no longer be guessed at, and skipping it is
    /// what keeps the detector's own latency bounded.
    func samples(after cursor: Int, limit: Int = 16384) -> (samples: [Float], end: Int) {
        lock.lock()
        defer { lock.unlock() }
        let newest = ringStart + ring.count
        let from = max(cursor, ringStart)
        guard newest > from else { return ([], cursor) }
        let to = min(newest, from + limit)
        return (Array(ring[(from - ringStart)..<(to - ringStart)]), to)
    }

    /// Returns the streaming window ending at `edgeSeconds` content time,
    /// spanning `segmentSeconds` behind it, or nil while the edge has not
    /// arrived. Missing leading audio (the performance is younger than the
    /// window) arrives as zeros, which is what the model's leading pad
    /// semantics expect.
    func takeStreamWindow(edgeSeconds: Double) -> [Float]? {
        lock.lock()
        let plan = self.plan
        lock.unlock()
        let startSeconds = edgeSeconds - plan.segmentSeconds
        let startSample = Int((startSeconds * rate).rounded())
        let endSample = Int((edgeSeconds * rate).rounded())

        lock.lock()
        defer { lock.unlock() }
        guard ringStart + ring.count >= endSample else { return nil }
        var out = [Float](repeating: 0, count: max(endSample - startSample, 0))
        let from = max(startSample, ringStart)
        let to = min(endSample, ringStart + ring.count)
        if to > from {
            out.replaceSubrange((from - startSample)..<(to - startSample),
                                with: ring[(from - ringStart)..<(to - ringStart)])
        }
        // No trim here: the ring keeps ringHistorySeconds, which is longer
        // than a window spans, so append owns the one place history shrinks.
        return out
    }
}
