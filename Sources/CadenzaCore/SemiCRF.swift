/// A decoded interval in frame coordinates (inclusive start/end frames).
public struct FrameInterval: Equatable, Sendable {
    public let start: Int
    public let end: Int
    public init(start: Int, end: Int) { self.start = start; self.end = end }
}

/// Port of transkun's NeuralSemiCRFInterval.viterbiBackward decode: per-symbol
/// suffix DP over interval scores with a per-frame skip (noise) score.
///
/// Score layout: `score[(end * frameCount + begin) * symbolCount + symbol]`
/// (C-order [end][begin][symbol]), skip layout: `skip[frame * symbolCount + symbol]`.
public enum SemiCRFDecoder {
    public static func decode(
        score: [Float],
        skip: [Float],
        frameCount T: Int,
        symbolCount P: Int,
        forcedStartPos: [Int]? = nil
    ) -> [[FrameInterval]] {
        score.withUnsafeBufferPointer { scoreBuffer in
            skip.withUnsafeBufferPointer { skipBuffer in
                decode(score: scoreBuffer, skip: skipBuffer, frameCount: T,
                       symbolCount: P, forcedStartPos: forcedStartPos)
            }
        }
    }

    /// The buffer form: the backbone's score tensor is 172 MB for a 16 s
    /// window, so the app decodes straight from CoreML's output memory
    /// instead of copying it first.
    public static func decode(
        score: UnsafeBufferPointer<Float>,
        skip: UnsafeBufferPointer<Float>,
        frameCount T: Int,
        symbolCount P: Int,
        forcedStartPos: [Int]? = nil
    ) -> [[FrameInterval]] {
        guard Self.validGeometry(scoreCount: score.count, skipCount: skip.count, T: T, P: P) else {
            return Array(repeating: [], count: max(0, P))
        }
        var result: [[FrameInterval]] = Array(repeating: [], count: P)
        for p in 0..<P {
            let start: Int
            if let forcedStartPos, forcedStartPos.indices.contains(p) {
                start = forcedStartPos[p]
            } else {
                start = 0
            }
            result[p] = decodeSymbol(score: score, skip: skip, T: T, P: P, p: p,
                                     start: start)
        }
        return result
    }

    /// The per-symbol suffix DP. Symbols are independent, so callers that
    /// have spare cores may run this concurrently for each symbol; the
    /// result depends only on the inputs, never on scheduling.
    public static func decodeSymbol(
        score: [Float], skip: [Float], T: Int, P: Int, p: Int, start: Int
    ) -> [FrameInterval] {
        score.withUnsafeBufferPointer { scoreBuffer in
            skip.withUnsafeBufferPointer { skipBuffer in
                decodeSymbol(score: scoreBuffer, skip: skipBuffer, T: T, P: P, p: p, start: start)
            }
        }
    }

    public static func decodeSymbol(
        score: UnsafeBufferPointer<Float>, skip: UnsafeBufferPointer<Float>,
        T: Int, P: Int, p: Int, start: Int
    ) -> [FrameInterval] {
        guard Self.validGeometry(scoreCount: score.count, skipCount: skip.count, T: T, P: P),
              p >= 0, p < P else { return [] }
        var q = [Float](repeating: 0, count: T)
        var ptr = [Int](repeating: -1, count: T)

        let diagLast = score[((T - 1) * T + (T - 1)) * P + p]
        q[T - 1] = max(0, diagLast)

        for i in 1..<T {
            let t = T - 1 - i
            var best = q[t + 1] + skip[t * P + p]   // skip one frame
            var bestEnd = -1
            for b in (t + 1)..<T {
                let v = q[b] + score[(b * T + t) * P + p]
                if v > best { best = v; bestEnd = b }
            }
            let diag = score[(t * T + t) * P + p]
            q[t] = best + (diag > 0 ? diag : 0)
            ptr[t] = bestEnd
        }

        var intervals: [FrameInterval] = []
        var j = max(0, min(start, T - 1))
        while j < T - 1 {
            if score[(j * T + j) * P + p] > 0 {
                intervals.append(FrameInterval(start: j, end: j))
            }
            let b = ptr[j]
            if b < 0 {
                j += 1
            } else {
                intervals.append(FrameInterval(start: j, end: b))
                j = b
            }
        }
        if score[((T - 1) * T + (T - 1)) * P + p] > 0 {
            intervals.append(FrameInterval(start: T - 1, end: T - 1))
        }
        return intervals
    }

    /// Validates the tensor geometry before any worker indexes raw CoreML
    /// memory. The multiplication checks also keep malformed metadata from
    /// overflowing into a seemingly valid size.
    private static func validGeometry(scoreCount: Int, skipCount: Int, T: Int, P: Int) -> Bool {
        guard T > 0, P > 0, T <= Int.max / T else { return false }
        let frameSquares = T * T
        guard P <= Int.max / frameSquares else { return false }
        let requiredScore = frameSquares * P
        let requiredSkip = (T - 1) * P
        return scoreCount >= requiredScore && skipCount >= requiredSkip
    }
}
