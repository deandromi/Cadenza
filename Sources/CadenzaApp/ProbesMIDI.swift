import AppKit
import AVFoundation
import CadenzaCore
import UniformTypeIdentifiers
import CoreML
import Foundation
import CoreText

extension SmokeMain {
/// The MIDI side of the probes: writing a file from audio, reading one back,
/// the converter and the simulated session.
    /// Synthesizes a MIDI file into a raw f32 mono capture at the given rate:
    /// each note becomes a piano-ish tone (six decaying harmonics), which is
    /// the cleanest audio the engine can ever see — the "at its best" case.
    /// Prints every ground-truth note as "gt note:" lines for offline
    /// precision/recall matching against --replay-stream output.
    /// Usage: --synth-midi <file.mid> <out.f32> [rate] [maxSeconds]
    static func runSynthMidi(path: String, out: String, rate: Double, maxSeconds: Double?) {
        guard let file = try? MidiReader.read(url: URL(fileURLWithPath: path)) else {
            print("synth-midi FAILED: cannot read \(path)")
            exit(1)
        }
        let limit = maxSeconds ?? .infinity
        let notes = file.notes.filter { $0.onset < limit }
        let buffer = synthTones(notes, rate: rate, limit: limit)
        let count = buffer.count
        for note in notes {
            print(String(format: "gt note: %d @%.3f-%.3f v%d", note.pitch, note.onset, note.onset + note.duration, note.velocity))
        }
        let data = Data(bytes: buffer, count: buffer.count * MemoryLayout<Float>.size)
        do {
            try data.write(to: URL(fileURLWithPath: out))
            print("synth-midi: \(notes.count) notes -> \(out) (\(count) samples at \(Int(rate)) Hz)")
        } catch {
            print("synth-midi FAILED: \(error)")
            exit(1)
        }
    }

    /// The clean audio a probe can ask for: six decaying harmonics per note,
    /// the same tone for --synth-midi and the latency probe, so the two never
    /// drift apart.
    static func synthTones(_ notes: [NoteEvent], rate: Double, limit: Double = .infinity) -> [Float] {
        let tail = 2.0
        let total = min(notes.map { $0.onset + $0.duration }.max() ?? 0, limit) + tail
        let count = Int(total * rate)
        var buffer = [Float](repeating: 0, count: max(count, 1))
        for note in notes {
            let freq = 440.0 * pow(2.0, (Double(note.pitch) - 69.0) / 12.0)
            let amp = Double(note.velocity) / 127.0 * 0.4
            let start = Int(note.onset * rate)
            let end = min(count, Int((note.onset + note.duration) * rate))
            guard start < end else { continue }
            let dur = max(0.05, note.duration)
            let tau = min(1.8, max(0.25, dur * 0.6))
            var phase = 0.0
            let step = 2.0 * Double.pi * freq / rate
            for i in start..<end {
                let t = Double(i - start) / rate
                var s = 0.0
                for k in 1...6 {
                    s += sin(Double(k) * phase) / Double(k)
                }
                let env = exp(-t / tau) * min(1.0, t / 0.005 + 0.05)
                buffer[i] += Float(amp * env * s * 0.22)
                phase += step
            }
        }
        return buffer
    }

    /// The pedal round trip: a note struck and kept ringing by the pedal is
    /// written with the key's own length plus a sustain span, and reading the
    /// file back must give the sheet the key's length and the pedal's span —
    /// the two facts the engraver needs and the one the writer used to lose.
    private static func checkPedalRoundTrip() throws {
        let notes = [
            NoteEvent(pitch: 60, velocity: 70, onset: 1.0, duration: 4.0, keyDuration: 0.5),
            NoteEvent(pitch: 64, velocity: 70, onset: 1.0, duration: 4.0, keyDuration: 0.5),
        ]
        let url = URL(fileURLWithPath: "/tmp/cadenza_pedal.mid")
        try MidiFileWriter.write(notes, to: url)
        guard let file = try? MidiReader.read(url: url) else {
            print("midi probe FAILED: the pedal file does not read back")
            exit(1)
        }
        let keyed = file.heldNotes
        guard keyed.count == 2,
              keyed.allSatisfy({ abs($0.duration - 0.5) < 0.02 }) else {
            print("midi probe FAILED: key lengths came back as \(keyed.map(\.duration))")
            exit(1)
        }
        guard file.sustainPedals.count == 1,
              abs(file.sustainPedals[0].start - 1.5) < 0.03,
              abs(file.sustainPedals[0].end - 5.0) < 0.03 else {
            print("midi probe FAILED: pedal spans came back as \(file.sustainPedals)")
            exit(1)
        }
        let sounding = file.notes
        guard sounding.allSatisfy({ abs($0.duration - 4.0) < 0.05 }) else {
            print("midi probe FAILED: the pedal no longer sustains (\(sounding.map(\.duration)))")
            exit(1)
        }
        print("midi probe PASSED: keys 0.5 s, pedal 1.5-5.0 s, sound 4.0 s")
    }

    /// A file has to say the same thing as the page: the tempo and meter a
    /// take implies go into the header, and the note times survive them.
    private static func checkFramedRoundTrip(notes: [NoteEvent]) throws {
        let framing = ScoreFraming(beatsPerMinute: 189,
                                   timeSignature: TimeSignature(beatsPerMeasure: 3, beatUnit: 4),
                                   key: KeySignature(tonic: 0, isMinor: false))
        let url = URL(fileURLWithPath: "/tmp/cadenza_framed.mid")
        try MidiFileWriter.write(notes, to: url, framing: framing)
        guard let file = try? MidiReader.read(url: url) else {
            print("midi probe FAILED: the framed file does not read back")
            exit(1)
        }
        guard abs(file.initialTempo - 189) < 1 else {
            print("midi probe FAILED: the file says \(file.initialTempo) bpm, the page says 189")
            exit(1)
        }
        let meter = file.timeSignatures.first?.signature
        guard meter?.beatsPerMeasure == 3, meter?.beatUnit == 4 else {
            print("midi probe FAILED: the file says \(String(describing: meter)), the page says 3/4")
            exit(1)
        }
        guard let e4 = file.notes.first(where: { $0.pitch == 64 }),
              abs(e4.onset - 0.5) < 0.01, abs(e4.duration - 1.0) < 0.02 else {
            print("midi probe FAILED: a framed file moved its notes")
            exit(1)
        }
        print("midi probe: framed file reads 189 bpm, 3/4, notes where they were")
    }

    /// MIDI file writer check: three notes in, structurally parsed back out.
    static func runMidiProbe() {
        var notes: [NoteEvent] = [
            NoteEvent(pitch: 60, velocity: 39, onset: 0.0, duration: 2.0),
            NoteEvent(pitch: 64, velocity: 48, onset: 0.5, duration: 1.0),
            NoteEvent(pitch: 67, velocity: 46, onset: 0.0, duration: 2.5),
        ]
        notes.sort { $0.onset < $1.onset }
        let url = URL(fileURLWithPath: "/tmp/cadenza_smoke.mid")
        do {
            try MidiFileWriter.write(notes, to: url)
            try checkFramedRoundTrip(notes: notes)
            let data = try Data(contentsOf: url)
            let bytes = [UInt8](data)

            func be16(_ i: Int) -> UInt16 { UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]) }
            func be32(_ i: Int) -> UInt32 { UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3]) }

            guard bytes.count > 14,
                  String(decoding: bytes[0..<4], as: UTF8.self) == "MThd",
                  be32(4) == 6,
                  be16(8) == 0, be16(10) == 1, be16(12) == 480,
                  String(decoding: bytes[14..<18], as: UTF8.self) == "MTrk",
                  Int(be32(18)) == bytes.count - 22 else {
                print("midi probe FAILED: structure invalid")
                exit(1)
            }
            // the track payload must carry the three note-ons and their
            // note-offs exactly once each
            let payload = Array(bytes[22...])
            var on60 = 0, on64 = 0, on67 = 0
            var off60 = 0
            for i in 0..<(payload.count - 2) {
                if payload[i] == 0x90 {
                    if payload[i + 1] == 60 { on60 += 1 }
                    if payload[i + 1] == 64 { on64 += 1 }
                    if payload[i + 1] == 67 { on67 += 1 }
                } else if payload[i] == 0x80 {
                    if payload[i + 1] == 60 { off60 += 1 }
                }
            }
            guard on60 == 1, on64 == 1, on67 == 1, off60 == 1 else {
                print("midi probe FAILED: on/off counts wrong (\(on60), \(on64), \(on67), off60 \(off60))")
                exit(1)
            }
            print("midi probe PASSED: \(bytes.count) bytes, 3 note-ons, 1 note-off found")
            try Self.checkPedalRoundTrip()
        } catch {
            print("midi probe FAILED: \(error)")
            exit(1)
        }
    }

    /// Converter matrix probe: which buffer sizes, directions and layouts
    /// the AVAudioConverter accepts on this machine.
    static func runConverterProbe() {
        let cases: [(String, AVAudioFormat, AVAudioFormat)] = [
            ("deinterleaved", Self.fmt(44100, false), Self.fmt(48000, false)),
            ("interleaved", Self.fmt(44100, true), Self.fmt(48000, true)),
            ("standard", AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!,
                               AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!),
        ]
        for (name, src, dst) in cases {
            guard let conv = AVAudioConverter(from: src, to: dst) else {
                print("probe: \(name) converter nil")
                continue
            }
            for n in [1000, 352800] {
                guard let ib = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(n)) else { continue }
                ib.frameLength = AVAudioFrameCount(n)
                // capacity must cover both the converted length and, for the
                // convenience API, the input length itself
                let cap = AVAudioFrameCount(max(Double(n) * dst.sampleRate / src.sampleRate, Double(n))) + 4096
                guard let ob = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap) else { continue }
                do {
                    try conv.convert(to: ob, from: ib)
                    print("probe: \(name) n=\(n) ok out=\(ob.frameLength)")
                } catch {
                    print("probe: \(name) n=\(n) FAIL \(error.localizedDescription)")
                }
            }
        }
        // callback flavor, deinterleaved, the way v1 used it
        let src = Self.fmt(44100, false), dst = Self.fmt(48000, false)
        if let conv = AVAudioConverter(from: src, to: dst) {
            conv.sampleRateConverterAlgorithm = "cplx"
            for n in [1000, 352800] {
                guard let ib = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(n)) else { continue }
                ib.frameLength = AVAudioFrameCount(n)
                let cap = AVAudioFrameCount(Double(n) * 48000 / 44100) + 8192
                guard let ob = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap) else { continue }
                do {
                    try conv.convert(to: ob, from: ib)
                    print("probe: sinc algorithm n=\(n) ok out=\(ob.frameLength)")
                } catch {
                    print("probe: sinc algorithm n=\(n) FAIL \(error.localizedDescription)")
                }
            }
        }
    }

    static func fmt(_ rate: Double, _ interleaved: Bool) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: interleaved)!
    }

    /// Headless check of the app's own inference path: feeds the golden
    /// fixture window through InferenceContext.run exactly as captured
    /// audio would arrive, then prints the notes it produces.
    ///
    /// Expected result for the fixture (verified against the Python
    /// transcribe() reference): 60@0.000-3.986 v39, 64@0.000-3.985 v48,
    /// 67@0.000-4.003 v46.
    static func run(audioPath: String?) {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var dir = CommandLine.arguments.count > 2
            ? URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            : root
        for _ in 0..<6 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Models/tensors").path) { break }
            dir = dir.deletingLastPathComponent()
        }
        let tensors = dir.appendingPathComponent("Models/tensors", isDirectory: true)
        let model = dir.appendingPathComponent("Models/TranskunBackbone.mlpackage", isDirectory: true)
        let audioURL = URL(fileURLWithPath: audioPath ?? "Fixtures/golden/audio_window.f32")
        print("smoke: tensors \(tensors.path)")
        print("smoke: model \(model.path)")

        do {
            let context = try InferenceContext(tensorsDir: tensors, modelURL: model)
            let audio = readF32(audioURL)
            print("smoke: \(audio.count) samples from \(audioURL.path)")

            let result = context.run(windowIndex: 0, edgeSeconds: WindowPlan.standard.segmentSeconds - WindowPlan.standard.padSeconds,
                                     samples: audio,
                                     deviceRate: 44100,
                                     forcedStartPos: Array(repeating: WindowPlan.standard.padFrames, count: WindowGeometry.symbols.count),
                                     plan: .standard)
            guard let result else {
                print("smoke FAILED: no result")
                exit(1)
            }
            for event in result.events {
                let duration = event.offsetSeconds - event.onsetSeconds
                print(String(format: "smoke note: %d@%.3f-%.3f v%d", event.pitch, event.onsetSeconds, event.onsetSeconds + duration, event.velocity))
            }
            let pitches = Set(result.events.map(\.pitch))
            guard pitches == [60, 64, 67] else {
                print("smoke FAILED: expected pitches 60, 64, 67, got \(pitches.sorted())")
                exit(1)
            }
            print("smoke PASSED")
        } catch {
            print("smoke FAILED: \(error)")
            exit(1)
        }
    }

    /// Proves the session recording path end to end, without a microphone:
    /// one second of a sine is fed through the tap the way the capture thread
    /// feeds it, drained the way the level timer drains it, and the wav the
    /// sink wrote is read back and checked. Run with `--record-probe`.
    @MainActor
    static func runRecordProbe() {
        let url = URL(fileURLWithPath: "/tmp/cadenza-record-probe.wav")
        try? FileManager.default.removeItem(at: url)
        let rate = 48000.0
        let tapState = AudioTapState()
        // two seconds of rolling minute, so the one second fed below has to
        // come back whole: this is what "keep last minute" writes to disk
        tapState.reset(rate: rate, retroSeconds: 2)
        tapState.startRecording(url: url)
        var phase = 0.0
        var fed = 0
        let total = Int(rate)
        let chunk = 4096
        while fed < total {
            let count = min(chunk, total - fed)
            var samples = [Float](repeating: 0, count: count)
            for index in 0..<count {
                samples[index] = Float(sin(phase)) * 0.5
                phase += 2 * Double.pi * 440 / rate
            }
            samples.withUnsafeBufferPointer { tapState.append($0) }
            fed += count
            // the timer drains twice a second; drain as if it had
            if fed % (chunk * 6) == 0 { tapState.drainRecording() }
        }
        guard let written = tapState.finishRecording() else {
            print("record-probe FAILED: no recording was written")
            return
        }
        let data = (try? Data(contentsOf: written)) ?? Data()
        let payload = max(0, data.count - 44)
        let frames = payload / 2
        // read the samples back: 16-bit PCM, so a 0.5 sine is ~16384
        var peak: Int16 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let pcm = base.advanced(by: 44).assumingMemoryBound(to: Int16.self)
            for index in 0..<frames { peak = max(peak, abs(pcm[index])) }
        }
        let expected = Int(rate)
        print(String(format: "record-probe: %d frames of %d expected, peak %d of ~16384 at %@",
                     frames, expected, Int(peak), written.lastPathComponent))

        // the rolling minute: raw, with the content second it starts at, so a
        // kept take can be cut to the notes that belong to it
        var retroPassed = false
        if let retro = tapState.retroAudio(seconds: 2) {
            let peakRetro = retro.samples.map { abs($0) }.max() ?? 0
            print(String(format: "record-probe: rolling minute %d frames at %.0f Hz from %.2f s, peak %.2f",
                         retro.samples.count, retro.rate, retro.startSeconds, peakRetro))
            retroPassed = abs(retro.samples.count - expected) <= 8192
                && abs(retro.rate - rate) < 1
                && retro.startSeconds < 0.1
                && peakRetro > 0.4
        } else {
            print("record-probe: rolling minute came back empty")
        }

        let passed = abs(frames - expected) <= 4096 && peak > 8000 && retroPassed
        print(passed ? "record-probe PASSED" : "record-probe FAILED")
    }

    /// Exercises the non-default tuning path and the cached peak queries
    /// without a microphone. Run with `--tap-probe`.
    static func runTapStateProbe() -> Bool {
        var passed = true
        func check(_ condition: Bool, _ label: String) {
            if !condition {
                passed = false
                print("tap-probe FAILED: \(label)")
            }
        }

        let rate = 48000.0
        let tuning = 415.0
        let seconds = 1.5
        let total = Int(rate * seconds)
        let tap = AudioTapState()
        tap.reset(rate: rate, tuningA4: tuning)
        let frequency = tuning
        var fed = 0
        while fed < total {
            let count = min(512, total - fed)
            var samples = [Float](repeating: 0, count: count)
            for index in 0..<count {
                let time = Double(fed + index) / rate
                var value = 0.0
                for harmonic in 1...6 {
                    value += sin(2 * Double.pi * frequency * Double(harmonic) * time) / Double(harmonic)
                }
                let envelope = exp(-time / 1.2) * min(1.0, time / 0.004 + 0.02)
                samples[index] = Float(0.22 * envelope * value)
            }
            tap.append(samples)
            fed += count
        }

        let ratio = tuning / 440.0
        check(abs(tap.deviceRate() - rate) < 0.001, "model samples keep the device rate")
        check(abs(tap.rawDeviceRate() - rate) < 0.001, "raw samples keep the device rate")
        let content = tap.receivedSeconds()
        check(abs(content - seconds * ratio) < 0.03,
              "content clock is stretched once (\(content) vs \(seconds * ratio))")
        check(abs(tap.rawSeconds(forContentSeconds: content) - seconds) < 0.03,
              "content time maps back to the raw clock")

        let (modelSamples, _) = tap.samples(after: 0, limit: total * 2)
        check(!modelSamples.isEmpty, "the normalized ring is readable")
        for span in [0.01, 0.10, 0.50] {
            let count = min(modelSamples.count, Int(span * tap.deviceRate()))
            let expected = modelSamples.suffix(count).map { abs($0) }.max() ?? 0
            let actual = tap.recentPeak(seconds: span)
            print(String(format: "tap-probe peak %.2fs: cached %.6f brute %.6f", span, actual, expected))
            check(abs(actual - expected) < 1e-6,
                  "cached peak matches a brute-force scan at \(span)s")
        }

        let detector = InstantOnsetDetector(rate: tap.deviceRate())
        var strikes: [InstantOnsetDetector.Strike] = []
        var cursor = 0
        while cursor < modelSamples.count && strikes.isEmpty {
            let end = min(cursor + 512, modelSamples.count)
            strikes.append(contentsOf: detector.push(
                Array(modelSamples[cursor..<end]), startingAt: cursor
            ))
            cursor = end
        }
        check(strikes.contains { $0.pitch == 69 },
              "415 Hz is normalized to A4 once, not twice: \(strikes.map(\.pitch))")

        // Independent late-sample comparison: y[n] must be raw[n / ratio],
        // with no accumulating chunk-rounding drift.
        let driftRate = 48000.0
        let driftRatio = 442.0 / 440.0
        let driftCount = Int(2 * driftRate)
        var raw = [Float]()
        raw.reserveCapacity(driftCount)
        for index in 0..<driftCount {
            raw.append(Float(sin(2 * Double.pi * 442.0 * Double(index) / driftRate)))
        }
        let driftTap = AudioTapState()
        driftTap.reset(rate: driftRate, tuningA4: 442.0)
        for start in stride(from: 0, to: raw.count, by: 512) {
            driftTap.append(Array(raw[start..<min(start + 512, raw.count)]))
        }
        let (normalized, _) = driftTap.samples(after: 0, limit: driftCount * 2)
        var maxError: Float = 0
        for index in max(0, normalized.count - 2048)..<normalized.count {
            let position = Double(index) / driftRatio
            let left = Int(position.rounded(.down))
            guard left + 1 < raw.count else { continue }
            let fraction = Float(position - Double(left))
            let expected = raw[left] + (raw[left + 1] - raw[left]) * fraction
            maxError = max(maxError, abs(normalized[index] - expected))
        }
        check(maxError < 0.0002,
              "absolute tuning interpolation does not drift (max error \(maxError))")

        let url = URL(fileURLWithPath: "/tmp/cadenza-tap-probe.wav")
        try? FileManager.default.removeItem(at: url)
        tap.startRecording(url: url)
        tap.append([Float](repeating: 0, count: 512))
        if let written = tap.finishRecording(), let data = try? Data(contentsOf: written) {
            let bytes = [UInt8](data[24..<28])
            let headerRate = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            check(headerRate == UInt32(rate), "WAV header uses the raw rate: \(headerRate)")
        } else {
            check(false, "the tuning probe writes a WAV")
        }

        // Force the ring through its trim boundary, then ask short before
        // long. A short query must never discard history a later query needs.
        let trimmed = AudioTapState()
        let trimRate = 1000.0
        trimmed.reset(rate: trimRate)
        var sampleIndex = 0
        for _ in 0..<80 {
            var chunk = [Float](repeating: 0, count: 512)
            for index in chunk.indices {
                chunk[index] = Float(((sampleIndex * 37) % 101) - 50) / 50.0
                sampleIndex += 1
            }
            trimmed.append(chunk)
        }
        let (retained, _) = trimmed.samples(after: 0, limit: 100_000)
        for span in [0.01, 0.10, 1.0, 40.0] {
            let count = min(retained.count, Int(span * trimmed.deviceRate()))
            let expected = retained.suffix(count).map { abs($0) }.max() ?? 0
            let actual = trimmed.recentPeak(seconds: span)
            check(abs(actual - expected) < 1e-6,
                  "trimmed ring peak matches at \(span)s (\(actual) vs \(expected))")
        }

        print(passed ? "tap-probe PASSED" : "tap-probe FAILED")
        return passed
    }
}
