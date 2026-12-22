import Foundation

/// The single live-note state shared by the fast strike detector and the
/// neural window decode.
///
/// The detector is allowed to announce a provisional attack early. The decode
/// subsequently confirms, refines or rejects that same entry; it never gets a
/// second, independent note in the UI or in MIDI. Confirmed notes remain
/// active until their decoded release (or until the capture stops).
///
/// This type deliberately contains no audio, AppKit or CoreML code. Times used
/// for matching are performance seconds; `at` arguments are wall-clock seconds
/// and are used only for provisional expiry.
public struct LiveNoteStream: Sendable {
    public enum Kind: Sendable, Equatable {
        case struck, extended, released
    }

    public struct Emission: Sendable, Equatable {
        public let kind: Kind
        public let event: NoteEvent

        public init(kind: Kind, event: NoteEvent) {
            self.kind = kind
            self.event = event
        }
    }

    public struct Options: Sendable {
        /// A fast attack and its decoded counterpart may differ by this much.
        public var matchTolerance: Double = 0.30
        /// Re-decodes inside this radius are one attack, not a re-strike.
        public var duplicateTolerance: Double = 0.06
        /// A release from an older attack must not lift a newer same-pitch note.
        public var releaseTolerance: Double = 0.12
        /// Backstop for a guess when no decode ever covers it.
        public var provisionalLife: Double = 8.0
        /// How far past an attack a decode must look before absence is evidence.
        public var rejectionMargin: Double = 0.50
        /// Do not reject a new guess on the very first partially covering window.
        public var rejectionDelay: Double = 0.20
        /// Short model blips are not evidence for a provisional attack.
        public var minimumEvidenceDuration: Double = 0.055

        public init() {}
    }

    private struct Entry: Sendable {
        var note: NoteEvent
        var isProvisional: Bool
        var createdAt: Double
    }

    private let options: Options
    private var entries: [Int: Entry] = [:]

    public private(set) var confirmedCount = 0
    public private(set) var rejectedCount = 0

    public init(options: Options = Options()) {
        self.options = options
    }

    /// The current sounding notes, in performance order. This is a snapshot,
    /// not a second event path: consumers can render directly from it.
    public var soundingNotes: [NoteEvent] {
        entries.values.map(\.note).sorted {
            ($0.onset, $0.pitch) < ($1.onset, $1.pitch)
        }
    }

    public var provisionalCount: Int {
        entries.values.filter(\.isProvisional).count
    }

    /// Clears state without emitting. Call `releaseAll()` first when notes may
    /// still be sounding in a consumer.
    public mutating func reset() {
        entries.removeAll()
        confirmedCount = 0
        rejectedCount = 0
    }

    /// Adds the early detector's attack to the one live state.
    public mutating func instantStrike(_ note: NoteEvent, at: Double) -> [Emission] {
        guard Self.valid(note) else { return [] }
        guard let existing = entries[note.pitch] else {
            entries[note.pitch] = Entry(note: note, isProvisional: true, createdAt: at)
            return [Emission(kind: .struck, event: note)]
        }

        // The same attack can be seen in two adjacent analysis frames.
        if abs(existing.note.onset - note.onset) < options.duplicateTolerance {
            return []
        }
        // Detector output is ordered. An older packet must not move a newer
        // attack backwards when a reader catches up after a stall.
        guard note.onset > existing.note.onset else { return [] }

        if existing.isProvisional {
            // A real repeated key may arrive before the first guess was
            // confirmed. Replace that guess explicitly instead of dropping the
            // new attack for the whole provisional lifetime.
            let released = releasedNote(existing, end: note.onset)
            entries[note.pitch] = Entry(note: note, isProvisional: true, createdAt: at)
            return [
                Emission(kind: .released, event: released),
                Emission(kind: .struck, event: note),
            ]
        }

        // A confirmed key that is still sounding needs the decode's authority
        // for a re-strike. Once its interval has ended, the fast path may move
        // on without waiting for that decode.
        guard note.onset >= existing.note.offset - options.duplicateTolerance else { return [] }
        entries[note.pitch] = Entry(note: note, isProvisional: true, createdAt: at)
        return [
            Emission(kind: .released, event: existing.note),
            Emission(kind: .struck, event: note),
        ]
    }

    /// Applies one emission from the streaming merge to the same live state.
    public mutating func applyDecoded(_ note: NoteEvent, kind: Kind) -> [Emission] {
        guard Self.valid(note) else { return [] }
        switch kind {
        case .struck:
            return decodedStrike(note)
        case .extended:
            return decodedExtension(note)
        case .released:
            return decodedRelease(note)
        }
    }

    /// Reconciles guesses against all evidence in a decoded window, including
    /// evidence for which the merge emitted no new strike. In particular, one
    /// decoded pitch must never reject every other pitch in the same chord.
    public mutating func reconcile(
        decoded: [NoteEvent],
        windowBegin: Double,
        windowEnd: Double,
        at: Double
    ) -> [Emission] {
        var emissions: [Emission] = []
        for pitch in entries.keys.sorted() {
            guard let entry = entries[pitch], entry.isProvisional else { continue }
            if let evidence = decoded.first(where: { candidate in
                candidate.pitch == pitch
                    && candidate.duration >= options.minimumEvidenceDuration
                    && Self.matches(candidate, entry.note, tolerance: options.matchTolerance)
            }) {
                emissions.append(contentsOf: confirm(entry, with: evidence))
                continue
            }

            let covered = windowBegin <= entry.note.onset + options.matchTolerance
                && windowEnd >= entry.note.onset + options.rejectionMargin
            let oldEnough = at - entry.createdAt >= options.rejectionDelay
            guard covered, oldEnough else { continue }
            entries.removeValue(forKey: pitch)
            rejectedCount += 1
            let end = min(windowEnd, entry.note.onset + options.rejectionMargin)
            emissions.append(Emission(kind: .released, event: releasedNote(entry, end: end)))
        }
        return emissions
    }

    /// Releases guesses that never received a decode. Confirmed notes are
    /// deliberately left alone: their release belongs to the merge.
    public mutating func expire(at: Double) -> [Emission] {
        var emissions: [Emission] = []
        for pitch in entries.keys.sorted() {
            guard let entry = entries[pitch], entry.isProvisional,
                  at - entry.createdAt >= options.provisionalLife else { continue }
            entries.removeValue(forKey: pitch)
            rejectedCount += 1
            // Expiry is wall-clock transport bookkeeping. Do not turn that
            // lifetime into a fabricated content-clock offset; consumers
            // release immediately and keep the last known note interval.
            emissions.append(Emission(kind: .released, event: entry.note))
        }
        return emissions
    }

    /// Releases every active note exactly once and empties the state.
    public mutating func releaseAll() -> [Emission] {
        let active = entries.values.sorted {
            ($0.note.onset, $0.note.pitch) < ($1.note.onset, $1.note.pitch)
        }
        entries.removeAll()
        return active.map { Emission(kind: .released, event: $0.note) }
    }

    // MARK: decoded transitions

    private mutating func decodedStrike(_ note: NoteEvent) -> [Emission] {
        guard let existing = entries[note.pitch] else {
            entries[note.pitch] = Entry(note: note, isProvisional: false, createdAt: 0)
            return [Emission(kind: .struck, event: note)]
        }

        if existing.isProvisional,
           Self.matches(note, existing.note, tolerance: options.matchTolerance) {
            return confirm(existing, with: note)
        }
        if !existing.isProvisional,
           abs(existing.note.onset - note.onset) < options.duplicateTolerance {
            entries[note.pitch] = Entry(note: note, isProvisional: false,
                                        createdAt: existing.createdAt)
            return [Emission(kind: .extended, event: note)]
        }
        // A late window can return an older attack after a newer one has
        // already been published. It must not replace the newer live note.
        if note.onset < existing.note.onset - options.duplicateTolerance {
            return []
        }

        var emissions: [Emission] = []
        if existing.isProvisional {
            emissions.append(Emission(
                kind: .released,
                event: releasedNote(existing, end: note.onset)
            ))
        } else {
            emissions.append(Emission(kind: .released, event: existing.note))
        }
        entries[note.pitch] = Entry(note: note, isProvisional: false, createdAt: 0)
        emissions.append(Emission(kind: .struck, event: note))
        return emissions
    }

    private mutating func decodedExtension(_ note: NoteEvent) -> [Emission] {
        guard let existing = entries[note.pitch] else {
            // If the merge knows a continuation but this stream missed its
            // strike (for example across a capture restart), do not leave the
            // UI silently without that note.
            entries[note.pitch] = Entry(note: note, isProvisional: false, createdAt: 0)
            return [Emission(kind: .struck, event: note)]
        }
        guard Self.matches(note, existing.note, tolerance: options.matchTolerance) else {
            return []
        }
        if existing.isProvisional {
            return confirm(existing, with: note)
        }
        entries[note.pitch] = Entry(note: note, isProvisional: false,
                                    createdAt: existing.createdAt)
        return [Emission(kind: .extended, event: note)]
    }

    private mutating func decodedRelease(_ note: NoteEvent) -> [Emission] {
        guard let existing = entries[note.pitch] else { return [] }
        // An old release arriving after a re-strike is stale. The onset guard
        // is what protects the newer key from being lifted by the older note.
        if note.onset < existing.note.onset - options.releaseTolerance {
            return []
        }
        guard Self.matches(note, existing.note, tolerance: options.matchTolerance) else {
            return []
        }
        entries.removeValue(forKey: note.pitch)
        let end = max(note.offset, existing.note.onset + 0.05)
        return [Emission(kind: .released, event: releasedNote(existing, end: end))]
    }

    private mutating func confirm(_ existing: Entry, with note: NoteEvent) -> [Emission] {
        entries[note.pitch] = Entry(note: note, isProvisional: false,
                                    createdAt: existing.createdAt)
        confirmedCount += 1
        // This is a refinement of the already announced attack, not a second
        // strike. Consumers can update duration/state without re-engraving a
        // duplicate notehead or sending a second MIDI note-on.
        return [Emission(kind: .extended, event: note)]
    }

    private func releasedNote(_ entry: Entry, end: Double? = nil) -> NoteEvent {
        var note = entry.note
        if let end, end.isFinite {
            note.duration = max(0.05, end - note.onset)
            note.keyDuration = min(note.keyDuration, note.duration)
        }
        return note
    }

    private static func matches(_ a: NoteEvent, _ b: NoteEvent, tolerance: Double) -> Bool {
        guard a.pitch == b.pitch else { return false }
        if abs(a.onset - b.onset) <= tolerance { return true }
        // A continuation can start at a window boundary rather than at the
        // original attack. Overlap is evidence, but only around the attack;
        // an old interval may not capture a newer same-pitch strike.
        return a.onset <= b.onset + tolerance
            && a.offset >= b.onset - tolerance
            && b.onset <= a.offset + tolerance
    }

    private static func valid(_ note: NoteEvent) -> Bool {
        (21...108).contains(note.pitch) && note.onset.isFinite && note.duration.isFinite
    }
}
