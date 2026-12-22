import AppKit
import CadenzaCore

/// The producer of a note shown on the practice screen. Playback and live
/// transcription may hold the same pitch at once; their releases must not
/// cancel one another.
enum PracticeNoteSource: Sendable, Hashable {
    case transcription, playback
}

/// The real practice screen: the approved draft's composition, driven by the
/// transcription engine instead of the gallery's simulated clock. The
/// endless measure runs its notation across the middle of the paper - fresh
/// notes engraved at the now line, drifting left - while the keybed carries
/// whatever sounds and the panel holds the session's numbers. The transport
/// closures carry the panel's actions up to the app shell, which owns the
/// engine.
@MainActor
final class PracticeScreenView: NSView {
    private let keybed = KeybedView()
    private let staffLens: StaffLensView
    private let panel: ControlPanelLens
    /// Every section — the archive, the sheet, statistics, settings — opens
    /// here, on glass inside this one window, never in a window of its
    /// own and never by moving the practice screen out from under the user.
    private let overlay = OverlayHost()
    /// One glass container hosts the docked chrome, so Apple's material can
    /// blend and react across lenses the way it is meant to: the panel and
    /// the menu are one glass surface family, not two islands. They live in
    /// the container's `contentView`, the only place AppKit merges them and
    /// lifts them above the container itself. The measure keeps a lens of its
    /// own, at the depth its CoreText engraving was composed at.
    private let glassContainer = NSGlassEffectContainerView()
    /// the container's content: the lenses' shared coordinate space
    private let lensHost = NSView()
    /// asked by the panel and the menu for the session archive; the shell
    /// answers, since it owns the sessions
    private let onSessions: (() -> Void)?
    private let menuLens: MenuLens
    private let wordmark = makeInkLabel(
        "Cadenza",
        font: PaperTheme.displaySerif(27, weight: .semibold),
        color: PaperTheme.ink
    )
    private let statusLabel = makeInkLabel(
        "",
        font: .systemFont(ofSize: 12, weight: .medium),
        color: PaperTheme.secondaryInk
    )

    // MARK: session state

    private struct NoteIdentity: Hashable {
        let source: PracticeNoteSource
        let pitch: Int
        let onset: Double
    }

    /// Active notes keyed by producer and attack, never by pitch alone.
    private var activeNotes: [NoteIdentity: NoteEvent] = [:]
    /// The engine's single live snapshot drives the transcription keys. The
    /// event identities above still drive notation history and exact releases.
    private var transcriptionNotes: [NoteEvent] = []
    private var litPitches: Set<Int> = []
    private var soundingPitches: Set<Int> {
        Set(activeNotes.values.map(\.pitch)).union(transcriptionNotes.map(\.pitch))
    }
    private var noteCount = 0
    private var inputLevel = 0.0
    /// the whisper next to the wordmark: an error, a save, a take
    private var statusText = ""
    private var sessionStart: Date?
    private var sessionSeconds: Double = 0
    private var clockTimer: Timer?

    init(shell: PracticeShell, onSessions: (() -> Void)? = nil,
         onSheetMusic: (() -> Void)? = nil,
         onStatistics: (() -> Void)? = nil, onRefreshMIDI: (() -> Void)? = nil,
         onSettings: (() -> Void)? = nil) {
        panel = ControlPanelLens(shell: shell)
        self.onSessions = onSessions
        menuLens = MenuLens(onSessions: onSessions, onSheetMusic: onSheetMusic,
                            onStatistics: onStatistics,
                            onRefreshMIDI: onRefreshMIDI, onSettings: onSettings)
        // the measure opens the engraved sheet: same door as the menu
        staffLens = StaffLensView(onOpen: onSheetMusic ?? {})
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        let paper = PaperView()
        paper.translatesAutoresizingMaskIntoConstraints = false
        addSubview(paper)
        NSLayoutConstraint.activate([
            paper.leadingAnchor.constraint(equalTo: leadingAnchor),
            paper.trailingAnchor.constraint(equalTo: trailingAnchor),
            paper.topAnchor.constraint(equalTo: topAnchor),
            paper.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        glassContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassContainer)
        lensHost.translatesAutoresizingMaskIntoConstraints = false
        glassContainer.contentView = lensHost
        lensHost.addSubview(panel)
        lensHost.addSubview(menuLens)
        addSubview(staffLens)
        addSubview(keybed)

        wordmark.translatesAutoresizingMaskIntoConstraints = false
        addSubview(wordmark)
        let dot = StampDot()
        addSubview(dot)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusLabel)

        panel.onRequestExpand = { [weak self] in self?.onSessions?() }

        NSLayoutConstraint.activate([
            keybed.leadingAnchor.constraint(equalTo: leadingAnchor),
            keybed.trailingAnchor.constraint(equalTo: trailingAnchor),
            keybed.bottomAnchor.constraint(equalTo: bottomAnchor),
            keybed.heightAnchor.constraint(equalToConstant: 118),

            staffLens.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 36),
            // the measure keeps its own width, independent of the panel's
            // dock/center morph: tying it to the panel made the staff jump
            // when the panel moved
            staffLens.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -300),
            staffLens.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),
            staffLens.topAnchor.constraint(equalTo: wordmark.bottomAnchor, constant: 14),
            staffLens.bottomAnchor.constraint(equalTo: keybed.topAnchor, constant: -34),

            wordmark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 38),
            wordmark.topAnchor.constraint(equalTo: topAnchor, constant: 22),

            dot.leadingAnchor.constraint(equalTo: wordmark.trailingAnchor, constant: 7),
            dot.bottomAnchor.constraint(equalTo: wordmark.bottomAnchor, constant: -6),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),

            statusLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 14),
            statusLabel.bottomAnchor.constraint(equalTo: wordmark.bottomAnchor, constant: -3),

            // the floating lenses carry explicit sizes at required priority:
            // intrinsic consultation proved unreliable here, so geometry is
            // pinned, never guessed
            glassContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassContainer.topAnchor.constraint(equalTo: topAnchor),
            glassContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            menuLens.widthAnchor.constraint(equalToConstant: 75),
            menuLens.heightAnchor.constraint(equalToConstant: 40),
            menuLens.trailingAnchor.constraint(equalTo: lensHost.trailingAnchor, constant: -28),
            menuLens.topAnchor.constraint(equalTo: lensHost.topAnchor, constant: 20),

            // the panel is only as tall as its rows: the lens wraps the
            // content instead of stretching blank air around it
            panel.centerYAnchor.constraint(equalTo: lensHost.centerYAnchor),
            panel.trailingAnchor.constraint(equalTo: lensHost.trailingAnchor, constant: -30),
            panel.widthAnchor.constraint(equalToConstant: 240),
        ])

        // the overlay sits above every other layer: one window, one place
        // where a section can appear
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: engine events

    /// A note begins sounding: light the key, engrave it at the now line.
    func noteStruck(_ event: NoteEvent, source: PracticeNoteSource = .transcription) {
        if let existing = matchingIdentity(for: event, source: source, tolerance: 0.001) {
            activeNotes[existing] = event
            staffLens.stripView.noteExtended(
                event, source: source, replacingOnset: existing.onset
            )
            syncKeybed()
            refresh()
            return
        }
        let identity = NoteIdentity(source: source, pitch: event.pitch, onset: event.onset)
        activeNotes[identity] = event
        staffLens.stripView.noteStruck(pitch: event.pitch, onset: event.onset, source: source)
        syncKeybed()
        refresh()
    }

    /// A decode refined an attack that is already on screen. Update that
    /// note's identity and duration without adding a second notehead.
    func noteExtended(_ event: NoteEvent, source: PracticeNoteSource = .transcription) {
        guard let existing = matchingIdentity(for: event, source: source, tolerance: 0.30) else {
            noteStruck(event, source: source)
            return
        }
        activeNotes.removeValue(forKey: existing)
        let updated = NoteIdentity(source: source, pitch: event.pitch, onset: event.onset)
        activeNotes[updated] = event
        staffLens.stripView.noteExtended(
            event, source: source, replacingOnset: existing.onset
        )
        syncKeybed()
        refresh()
    }

    /// A note stops sounding: release only the matching attack, and lift the
    /// key only when no other producer still holds that pitch.
    func noteReleased(_ event: NoteEvent, source: PracticeNoteSource = .transcription) {
        guard let existing = matchingIdentity(for: event, source: source, tolerance: 0.30) else {
            return
        }
        activeNotes.removeValue(forKey: existing)
        staffLens.stripView.noteReleased(
            pitch: existing.pitch, onset: existing.onset, source: source
        )
        syncKeybed()
        refresh()
    }

    private func matchingIdentity(
        for event: NoteEvent, source: PracticeNoteSource, tolerance: Double
    ) -> NoteIdentity? {
        let candidates = activeNotes.keys.filter {
            $0.source == source && $0.pitch == event.pitch
                && abs($0.onset - event.onset) <= tolerance
        }
        if let exact = candidates.first(where: { $0.onset == event.onset }) {
            return exact
        }
        return candidates.min {
            abs($0.onset - event.onset) < abs($1.onset - event.onset)
        }
    }

    /// The framing the page will be cut by, handed to the running staff so
    /// its barlines, key and meter are the printed page's own.
    func setSheetFraming(_ framing: ScoreFraming?) {
        staffLens.stripView.framing = framing
    }

    func setSessions(_ sessions: [SessionRecord], playing: SessionRecord?) {
        panel.setSessions(sessions, playing: playing)
    }

    // MARK: sections on glass

    /// Shows a section in the card: the room stays where it is, the card
    /// arrives with the app's one spring, a click outside or Escape closes it.
    func presentOverlay(_ content: NSView, size: NSSize, onDismiss: (() -> Void)? = nil) {
        overlay.present(content, size: size, onDismiss: onDismiss)
    }

    func dismissOverlay(animated: Bool = true) {
        overlay.dismiss(animated: animated)
    }

    var overlayPresented: Bool { overlay.isPresented }

    /// A section may be rebuilt in place while it is open — the archive after
    /// a rename, the sheet while notes land.
    func refreshOverlayContent(_ content: NSView) {
        overlay.replaceContent(content)
    }

    /// The input as the tap measured it, 0 to 1 on a decibel curve.
    func setInputLevel(_ level: Double) {
        inputLevel = min(1, max(0, level))
        refresh()
    }

    /// The engine's canonical live snapshot. This is the authority for the
    /// transcription keys; playback keys are unioned in `syncKeybed()`.
    func setTranscriptionSounding(_ notes: [NoteEvent]) {
        // The snapshot is authoritative if an event was missed. Remove only
        // stale transcription identities; playback and same-pitch notes from
        // the other producer are deliberately left untouched.
        let stale = activeNotes.filter { identity, _ in
            identity.source == .transcription && !notes.contains { note in
                note.pitch == identity.pitch && abs(note.onset - identity.onset) <= 0.30
            }
        }
        for (identity, _) in stale {
            activeNotes.removeValue(forKey: identity)
            staffLens.stripView.noteReleased(
                pitch: identity.pitch, onset: identity.onset, source: identity.source
            )
        }
        transcriptionNotes = notes
        syncKeybed()
        refresh()
    }

    func setNoteCount(_ count: Int) {
        noteCount = count
        refresh()
    }

    /// The whisper next to the wordmark; empty means nothing to say.
    func setStatus(_ text: String, error: Bool) {
        statusText = text
        statusLabel.stringValue = text
        statusLabel.textColor = error ? PaperTheme.stamp : PaperTheme.secondaryInk
    }

    func syncTransport() {
        panel.syncTransport()
    }

    /// Whether a play-along (listening while a session plays) runs; the
    /// panel's play/pause button stays usable during one.
    func panelPlayAlong(_ running: Bool) {
        panel.playAlongRunning = running
        panel.syncTransport()
    }

    /// Listening began: the session clock runs.
    func sessionStarted() {
        if sessionStart == nil {
            activeNotes.removeAll()
            transcriptionNotes = []
            litPitches = []
            keybed.releaseAll()
            staffLens.stripView.clear()
        }
        sessionStart = Date()
        sessionSeconds = 0
        staffLens.stripView.startTimeline()
        refresh()
        guard clockTimer == nil else { return }
        clockTimer = Clock.every(1.0) { [weak self] in self?.tickClock() }
    }

    /// Listening ended: the clock settles, nothing stays lit, the running
    /// notation becomes blank paper again.
    func sessionStopped() {
        clockTimer?.invalidate()
        clockTimer = nil
        sessionStart = nil
        activeNotes.removeAll()
        transcriptionNotes = []
        litPitches = []
        keybed.releaseAll()
        staffLens.stripView.clear()
        refresh()
    }

    // MARK: session internals

    private func tickClock() {
        guard let sessionStart else { return }
        sessionSeconds = Date().timeIntervalSince(sessionStart)
        refresh()
    }

    /// Reconciles the physical keys with the active identities and the engine
    /// snapshot. A pitch stays lit while either source
    /// holds it, and disappears as soon as neither does.
    private func syncKeybed() {
        let desired = soundingPitches
        for pitch in desired.subtracting(litPitches) {
            let velocity = transcriptionNotes.first(where: { $0.pitch == pitch })?.velocity
                ?? activeNotes.first(where: { $0.key.pitch == pitch })?.value.velocity
                ?? 96
            keybed.press(pitch: pitch, velocity: velocity)
        }
        for pitch in litPitches.subtracting(desired) {
            keybed.release(pitch: pitch)
        }
        litPitches = desired
    }

    /// The panel reads the whole session state each time any of it moves.
    private func refresh() {
        panel.setSession(
            time: sessionTimeString(sessionSeconds),
            notes: "\(noteCount) notes",
            level: levelTarget,
            sounding: !soundingPitches.isEmpty
        )
    }

    /// The level the microphone hears, already mapped from decibels by the
    /// engine: the line is the room, not a count of keys.
    private var levelTarget: Double {
        inputLevel
    }

    // MARK: shot diagnostics

    var debugActiveNotes: [NoteEvent] { Array(activeNotes.values) }
    var debugLitPitches: Set<Int> { litPitches }
    var debugStaffNotes: [(source: PracticeNoteSource, pitch: Int, onset: Double, released: Bool)] {
        staffLens.stripView.debugNotes
    }

    /// Rectangles where the practice screen's ink should reach the screen,
    /// for the gallery's live capture report.
    func inkRects() -> [(String, NSRect)] {
        paperInkRects(panel: panel, wordmark: wordmark, in: self)
    }
}
