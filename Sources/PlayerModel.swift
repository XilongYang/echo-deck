import AVFoundation
import MediaPlayer
import Observation
import UIKit

@MainActor
@Observable
final class PlayerModel {
    var title = "No audio"
    var duration: TimeInterval = 0
    var currentTime: TimeInterval = 0
    static let secondsPerRev = 1.8
    /// Platter angle (degrees), accumulated only from position *changes*: it turns when the position is rotated to (play, scratch, seek, record head) and stays put on jumps.
    var platterAngle: Double = 0
    var isPlaying = false
    var isScrubbing = false
    var hasOriginal = false
    var hasAudio: Bool { hasOriginal || hasRecording }
    var canControl: Bool { hasAudio || isRecording }
    var rate: Float = 1.0
    var levelL: Float = 0
    var levelR: Float = 0
    var cues: [Cue] = []
    var loopCueID: Int?
    var errorMessage: String?
    var infoMessage: String?
    var isTranscribing = false
    var resetDots = 0
    var resetFlash = false
    var showAzureSettings = false

    /// A-B loop state: off → A set → B set (loop active)
    enum ABState { case off, a, ab }
    var abState: ABState = .off
    @ObservationIgnored private var loopA: TimeInterval?
    @ObservationIgnored private var loopB: TimeInterval?
    @ObservationIgnored private var lastWraps: UInt64 = 0
    @ObservationIgnored private var lastScrubSpeed = 0.0
    @ObservationIgnored private var seekAtLimit = false
    @ObservationIgnored private var fastSeekPressTime: CFTimeInterval = 0
    @ObservationIgnored private var fastSeekPressPos: TimeInterval = 0
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var resetTask: Task<Void, Never>?
    @ObservationIgnored private var resetPressTime: CFTimeInterval = 0
    @ObservationIgnored private var resetFired = false
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var savedAudioName: String?
    @ObservationIgnored private var savedSubtitleRaw: String?
    @ObservationIgnored private var savedSubtitleExt: String?
    @ObservationIgnored private let haptic = UIImpactFeedbackGenerator(style: .rigid)

    var lowerBound: TimeInterval {
        (source == .original && !isRecording) ? (loopA ?? 0) : 0
    }
    var upperBound: TimeInterval {
        guard source == .original && !isRecording else { return duration }
        if let b = loopB { return b }
        if let a = loopA { return min(duration, a + Self.maxLoopSeconds) }
        return duration
    }

    /// Max A-B loop length (s): reaching A + this sets B automatically.
    static let maxLoopSeconds = 55.0
    /// Ring-buffer window (s): 30 s on each side of the playhead with no loop; must exceed the loop cap to leave room for interpolation.
    static let windowSeconds = 60.0
    static let windowBehind = 30.0
    /// Audio up to this length loads whole; longer uses the ring buffer. Override with UserDefaults `inMemoryLimitSeconds`.
    static var inMemoryLimitSeconds: Double {
        let v = UserDefaults.standard.double(forKey: "inMemoryLimitSeconds")
        return v > 0 ? v : 300
    }

    enum Source { case original, recording }
    var source: Source = .original
    var isRecording = false
    var hasRecording = false
    var sourceLetter: String { (isRecording || source == .recording) ? "R" : "A" }

    static let maxRecordingSeconds = 300.0

    @ObservationIgnored private let originalDeck = Deck()
    @ObservationIgnored private let recordingDeck = Deck()
    /// Playback head over the timeline being recorded, so scratching while recording is audible.
    @ObservationIgnored private let liveDeck = Deck()
    @ObservationIgnored private var liveNode: AVAudioSourceNode?
    @ObservationIgnored private var originalNode: AVAudioSourceNode?
    @ObservationIgnored private var recordingNode: AVAudioSourceNode?
    /// Original's position when recording started (switching back resumes here).
    @ObservationIgnored private var recordingStartPosition: TimeInterval = 0
    @ObservationIgnored private let mic = MicRecorder()
    /// Record head (timeline position): follows the wall clock, or the hand while scratching.
    @ObservationIgnored private var recordHead: TimeInterval = 0
    @ObservationIgnored private var recordAnchorHead: TimeInterval = 0
    @ObservationIgnored private var recordAnchorTime: CFTimeInterval = 0
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let timePitch = AVAudioUnitTimePitch()
    private var deck: Deck { source == .original ? originalDeck : recordingDeck }
    private var activeNode: AVAudioSourceNode? { source == .original ? originalNode : recordingNode }
    @ObservationIgnored private var graphReady = false
    @ObservationIgnored private var routedDirect: Bool?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var platterRefTime: TimeInterval = 0
    @ObservationIgnored private var seekDir = 0
    @ObservationIgnored private var seekPos: TimeInterval = 0
    @ObservationIgnored private var seekTimer: Timer?
    @ObservationIgnored private var lastSeekTick = CACurrentMediaTime()

    var currentCueID: Int? {
        guard source == .original, !isRecording else { return nil }
        return cues.last(where: { $0.start <= currentTime })?.id
    }

    init() {
        Self.removeOldDebugLogs()
        setupRemoteCommands()
        observeAudioSystem()
    }

    // MARK: Audio engine self-recovery

    /// The system stops the engine after long backgrounding, interruptions and route changes: restart it. A stale "playing" flag would otherwise make play pause.
    private func observeAudioSystem() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                guard let self else { return }
                switch raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
                case .began:
                    if !self.isRecording, self.hasAudio {
                        self.deck.setPlaying(false)
                        self.isPlaying = false
                        self.updateNowPlaying()
                    }
                case .ended:
                    self.ensureAudioRunning()
                default: break
                }
            }
        }
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.ensureAudioRunning() }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.routedDirect = nil
                self?.ensureAudioRunning()
                self?.applyRoute()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.ensureAudioRunning() }
        }
    }

    private func ensureAudioRunning() {
        guard hasAudio, !isRecording, !engine.isRunning else { return }
        do {
            try configureSession()
            try ensureEngineRunning()
        } catch {
            errorMessage = "Couldn't restart audio: \(error.localizedDescription)"
        }
    }

    private static func removeOldDebugLogs() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        for name in ["latency.log", "volumekeys.log"] {
            try? FileManager.default.removeItem(at: docs.appendingPathComponent(name))
        }
    }

    /// Playback + recording: speaker output, A2DP only (no call-mode Bluetooth mic) so headphones keep their quality.
    private func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .default,
                          options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try? s.setPreferredIOBufferDuration(0.005)
        try s.setActive(true)
    }

    private func ensureEngineRunning() throws {
        if !graphReady {
            engine.attach(timePitch)
            graphReady = true
        }
        // Touch the mixer first: prepare() throws an uncatchable ObjC exception if nothing is connected to the output
        _ = engine.mainMixerNode
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    // MARK: Import

    func loadAudio(from url: URL) {
        guard !isRecording else {
            errorMessage = "Stop recording before opening a file"
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dest = docs.appendingPathComponent(url.lastPathComponent)
            // No copy when the file is already in Documents (it would delete the source first)
            if url.standardizedFileURL.resolvingSymlinksInPath().path
                != dest.standardizedFileURL.resolvingSymlinksInPath().path {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: url, to: dest)
            }

            let file = try AVAudioFile(forReading: dest)
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            var buf: AVAudioPCMBuffer?
            var streaming: AudioWindow?
            if seconds <= Self.inMemoryLimitSeconds {
                guard let b = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: AVAudioFrameCount(file.length)
                ) else {
                    errorMessage = "Couldn't allocate the audio buffer"
                    return
                }
                try file.read(into: b)
                buf = b
            } else {
                streaming = try AudioWindow(url: dest, windowSeconds: Self.windowSeconds)
            }

            try configureSession()

            deck.setPlaying(false)
            engine.stop()
            if let old = originalNode { engine.detach(old) }
            source = .original

            if let buf { originalDeck.load(buf) } else if let streaming { originalDeck.loadStreaming(streaming) }
            originalNode = makeNode(for: originalDeck)
            if !graphReady {
                engine.attach(timePitch)
                graphReady = true
            }
            timePitch.rate = rate
            routedDirect = nil
            applyRoute()
            engine.prepare()
            try engine.start()

            title = url.deletingPathExtension().lastPathComponent
            duration = Double(deck.length) / deck.sampleRate
            currentTime = 0
            rebasePlatter()
            isPlaying = false
            isScrubbing = false
            cues = []
            hasOriginal = true
            clearLoop()
            startTimer()
            updateNowPlaying()
            savedAudioName = dest.lastPathComponent
            savedSubtitleRaw = nil
            savedSubtitleExt = nil
            persist()
        } catch {
            errorMessage = "Couldn't load the audio: \(error.localizedDescription)"
        }
    }

    func loadSubtitle(from url: URL) {
        guard hasOriginal else {
            errorMessage = "Open an audio file before opening subtitles"
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            errorMessage = "Couldn't read the subtitle file"
            return
        }
        var raw: String?
        for e in [String.Encoding.utf8, .utf16, .shiftJIS] {
            if let s = String(data: data, encoding: e) { raw = s; break }
        }
        guard let raw else {
            errorMessage = "Unrecognized subtitle encoding"
            return
        }
        applySubtitle(raw, ext: url.pathExtension)
    }

    /// After opening audio, load a same-named `.srt` (then `.lrc`) from the audio's directory or Documents.
    func loadMatchingSubtitle(for audioURL: URL) {
        guard hasOriginal, savedAudioName == audioURL.lastPathComponent else { return }
        let access = audioURL.startAccessingSecurityScopedResource()
        defer { if access { audioURL.stopAccessingSecurityScopedResource() } }
        let base = audioURL.deletingPathExtension().lastPathComponent
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        for dir in [audioURL.deletingLastPathComponent(), docs] {
            for ext in ["srt", "lrc"] {
                let names: [String]
                if let listing = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                    names = listing.filter { $0.lowercased() == "\(base.lowercased()).\(ext)" }
                } else {
                    names = ["\(base).\(ext)", "\(base).\(ext.uppercased())"]
                }
                for name in names {
                    let url = dir.appendingPathComponent(name)
                    guard (try? Data(contentsOf: url)) != nil else { continue }
                    loadSubtitle(from: url)
                    if !cues.isEmpty { return }
                }
            }
        }
    }

    private func applySubtitle(_ raw: String, ext: String) {
        // Sort and renumber: sentence jumps rely on order
        let parsed = SubtitleParser.parse(raw, ext: ext)
            .sorted { $0.start < $1.start }
            .enumerated().map { Cue(id: $0.offset, start: $0.element.start, end: $0.element.end, text: $0.element.text) }
        if parsed.isEmpty {
            errorMessage = "No subtitles found (SRT / LRC supported)"
        }
        cues = parsed
        loopCueID = nil
        savedSubtitleRaw = parsed.isEmpty ? nil : raw
        savedSubtitleExt = parsed.isEmpty ? nil : ext
        persist()
    }

    // MARK: Long-press reset

    func beginResetHold() {
        resetTask?.cancel()
        resetDots = 0
        resetFired = false
        resetPressTime = CACurrentMediaTime()
        resetTask = Task { @MainActor in
            for i in 1...3 {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                resetDots = i
                haptic.impactOccurred()
            }
            resetFired = true
            resetFlash = true
            haptic.impactOccurred(intensity: 1)
            try? await Task.sleep(for: .milliseconds(220))
            resetFlash = false
            resetDots = 0
            resetAll()
        }
    }

    func endResetHold() -> Bool {
        if resetFired { return false }
        resetTask?.cancel()
        resetTask = nil
        resetDots = 0
        return CACurrentMediaTime() - resetPressTime < 0.5
    }

    private func resetAll() {
        endFastSeek(allowJump: false)
        if isScrubbing { endScrub() }
        if isRecording {
            _ = mic.stop()
            isRecording = false
            teardownLivePlayback()
        }
        originalDeck.setPlaying(false)
        recordingDeck.setPlaying(false)
        loopA = nil
        loopB = nil
        applyLoop()
        engine.stop()
        if let n = originalNode { engine.detach(n); originalNode = nil }
        if let n = recordingNode { engine.detach(n); recordingNode = nil }
        originalDeck.unload()
        recordingDeck.unload()
        routedDirect = nil
        source = .original
        hasOriginal = false
        hasRecording = false
        isPlaying = false
        isScrubbing = false
        abState = .off
        loopCueID = nil
        cues = []
        title = "No audio"
        duration = 0
        currentTime = 0
        rebasePlatter()
        rate = 1.0
        timePitch.rate = 1.0
        levelL = 0
        levelR = 0
        recordingStartPosition = 0
        savedAudioName = nil
        savedSubtitleRaw = nil
        savedSubtitleExt = nil
        UserDefaults.standard.removeObject(forKey: Self.stateKey)
        errorMessage = nil
        infoMessage = nil
        isTranscribing = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Generating subtitles with Azure

    /// Long-press with no subtitles: transcribe with Azure, save the `.srt` beside the audio (never overwriting) and load it; opens the settings sheet if no key is set.
    func generateSubtitles() {
        guard hasOriginal, cues.isEmpty, !isTranscribing, !isRecording, let name = savedAudioName else { return }
        guard let credentials = AzureCredentialStore.load() else {
            showAzureSettings = true
            return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        isTranscribing = true
        Task {
            do {
                let transcript = try await AzureTranscriber.transcribe(
                    fileURL: docs.appendingPathComponent(name), credentials: credentials)
                guard savedAudioName == name else { isTranscribing = false; return }
                let sentences = Resegmenter.sentences(from: transcript)
                guard !sentences.isEmpty else { throw AzureTranscriptionError.noSpeech }
                let srt = SRTWriter.srt(sentences)
                let fileName = try SRTWriter.save(srt, besideAudioNamed: name, in: docs)
                applySubtitle(srt, ext: "srt")
                infoMessage = "Generated \(sentences.count) subtitles and saved them as \(fileName) in the app's Documents folder (visible in the Files app)."
            } catch AzureTranscriptionError.rejected {
                errorMessage = AzureTranscriptionError.rejected.localizedDescription
                showAzureSettings = true
            } catch {
                errorMessage = error.localizedDescription
            }
            isTranscribing = false
        }
    }

    // MARK: Jump by sentence / loop

    /// Previous / next sentence; previous restarts the current one after 1 s. Moves an active sentence loop along.
    func jumpCue(_ delta: Int) {
        guard hasOriginal, source == .original, !isRecording, !cues.isEmpty else { return }
        let t = currentTime
        let cur = cues.lastIndex(where: { $0.start <= t + 0.05 })
        let idx: Int
        if delta > 0 {
            idx = (cur ?? -1) + 1
            if idx >= cues.count { hitLimit(); return }
        } else if let c = cur {
            idx = (t - cues[c].start > 1.0) ? c : max(0, c - 1)
        } else {
            idx = 0
        }
        if loopCueID != nil {
            setSentenceLoop(cues[idx])
        } else {
            seek(to: cues[idx].start)
        }
    }

    func toggleCueLoop(_ cue: Cue) {
        guard hasOriginal, source == .original, !isRecording else { return }
        if loopCueID == cue.id {
            clearLoop()
        } else {
            setSentenceLoop(cue)
            if !isPlaying { togglePlay() }
        }
    }

    private func setSentenceLoop(_ cue: Cue) {
        loopA = cue.start
        loopB = min(max(cue.end, cue.start + 0.3), duration, cue.start + Self.maxLoopSeconds)
        abState = .ab
        loopCueID = cue.id
        applyLoop()
        seek(to: cue.start)
    }

    // MARK: State memory

    private static let stateKey = "session.v1"

    private struct Saved: Codable {
        var audio: String
        var subtitle: String?
        var subtitleExt: String?
        var position: Double
        var loopA: Double?
        var loopB: Double?
        var rate: Float
    }

    func persist() {
        guard hasOriginal, let name = savedAudioName else { return }
        let s = Saved(audio: name, subtitle: savedSubtitleRaw, subtitleExt: savedSubtitleExt,
                      position: originalDeck.snapshot().pos / originalDeck.sampleRate,
                      loopA: loopA, loopB: loopB, rate: rate)
        if let d = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(d, forKey: Self.stateKey)
        }
    }

    func restoreSession() {
        guard !restored else { return }
        restored = true
        guard let d = UserDefaults.standard.data(forKey: Self.stateKey),
              let s = try? JSONDecoder().decode(Saved.self, from: d) else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(s.audio)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        loadAudio(from: url)
        guard hasOriginal else { errorMessage = nil; return }
        setRate(s.rate)
        if let raw = s.subtitle { applySubtitle(raw, ext: s.subtitleExt ?? "srt") }
        if let a = s.loopA {
            loopA = a
            loopB = s.loopB.map { min($0, a + Self.maxLoopSeconds) }
            abState = loopB != nil ? .ab : .a
            if let b = s.loopB {
                loopCueID = cues.first(where: { abs($0.start - a) < 0.01 && abs(min($0.end, duration) - b) < 0.35 })?.id
            }
            applyLoop()
        }
        var p = s.position
        if p >= duration - 0.5 { p = loopA ?? 0 }
        seek(to: p)
        persist()
    }

    // MARK: A-B loop

    func toggleABLoop() {
        guard hasOriginal, source == .original, !isRecording else { return }
        switch abState {
        case .off:
            loopA = currentTime
            abState = .a
        case .a:
            guard let a = loopA, currentTime - a >= 0.1 else { return }
            loopB = currentTime
            abState = .ab
        case .ab:
            clearLoop()
            return
        }
        applyLoop()
    }

    private func clearLoop() {
        loopA = nil
        loopB = nil
        abState = .off
        loopCueID = nil
        applyLoop()
    }

    private func applyLoop() {
        let sr = originalDeck.sampleRate
        // A set, B not yet: arm a provisional loop at A + cap; reaching it becomes B
        let armedB: Double? = loopB ?? loopA.flatMap { $0 + Self.maxLoopSeconds < duration ? $0 + Self.maxLoopSeconds : nil }
        originalDeck.setLimits(lo: (loopA ?? 0) * sr, hi: armedB.map { $0 * sr } ?? .infinity)
        originalDeck.setLoop(a: loopA.map { $0 * sr }, b: armedB.map { $0 * sr })
    }

    private func engageAutoB() {
        guard abState == .a, let a = loopA else { return }
        loopB = min(a + Self.maxLoopSeconds, duration)
        abState = .ab
        applyLoop()
        haptic.impactOccurred()
    }

    func hitLimit() {
        haptic.impactOccurred()
    }

    // MARK: Platter angle

    private func advancePlatter() {
        let dt = currentTime - platterRefTime
        platterRefTime = currentTime
        guard dt != 0 else { return }
        platterAngle = (platterAngle + dt / Self.secondsPerRev * 360).truncatingRemainder(dividingBy: 360)
    }

    private func rebasePlatter() { platterRefTime = currentTime }

    // MARK: Playback control

    func togglePlay() {
        guard hasAudio, !isRecording else { return }
        ensureAudioRunning()
        guard engine.isRunning else { return }
        let playing = deck.snapshot().playing
        deck.setPlaying(!playing)
        isPlaying = !playing
        currentTime = deck.snapshot().pos / deck.sampleRate     // Replaying from the end restarts at 0; the platter doesn't follow the jump
        rebasePlatter()
        updateNowPlaying()
    }

    func seek(to time: TimeInterval) {
        guard hasAudio, !isRecording else { return }
        let t = min(max(lowerBound, time), upperBound)
        deck.seek(frames: t * deck.sampleRate)
        currentTime = t
        rebasePlatter()
        updateNowPlaying()
    }

    func skip(_ seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func setRate(_ r: Float) {
        rate = r
        if !isScrubbing { timePitch.rate = r; applyRoute() }
        updateNowPlaying()
    }

    /// AVAudioUnitTimePitch adds ~90 ms of latency even when bypassed, so route around it at 1x, scrubbing and fast seek.
    private func applyRoute() {
        guard let node = activeNode else { return }
        let direct = isScrubbing || abs(rate - 1.0) < 0.001
        guard routedDirect != direct else { return }
        let fmt = node.outputFormat(forBus: 0)
        engine.disconnectNodeOutput(node)
        engine.disconnectNodeOutput(timePitch)
        if direct {
            engine.connect(node, to: engine.mainMixerNode, format: fmt)
        } else {
            engine.connect(node, to: timePitch, format: fmt)
            engine.connect(timePitch, to: engine.mainMixerNode, format: fmt)
        }
        routedDirect = direct
    }

    /// ■: pause, clear A-B (first, or 0 would clamp to A), go to 0.
    func stop() {
        guard hasAudio, !isRecording else { return }
        if isPlaying { togglePlay() }
        clearLoop()
        seek(to: 0)
    }

    // MARK: Recording / original switch

    private func makeNode(for d: Deck) -> AVAudioSourceNode {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: d.sampleRate, channels: 2)!
        let node = d.makeSourceNode(format: fmt)
        engine.attach(node)
        return node
    }

    func toggleRecording() {
        if isRecording { finishRecording(); return }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                if granted {
                    self.beginRecording()
                } else {
                    self.errorMessage = "Microphone access is off. Allow Echo Deck in Settings › Privacy & Security › Microphone."
                }
            }
        }
    }

    private func beginRecording() {
        guard !isRecording else { return }
        endFastSeek()
        if isScrubbing { endScrub() }
        do {
            try configureSession()
            try ensureEngineRunning()
        } catch {
            errorMessage = "Couldn't start recording: \(error.localizedDescription)"
            return
        }
        // Original position P: 0 with no original; with the recording selected, where the original was frozen
        let p: TimeInterval
        if !hasOriginal {
            p = 0
        } else if source == .original {
            p = currentTime
        } else {
            p = originalDeck.snapshot().pos / originalDeck.sampleRate
        }
        if deck.snapshot().playing { deck.setPlaying(false) }
        if source == .recording, hasOriginal { activate(.original, seekTo: nil, play: false) }
        do {
            try mic.start(maxSeconds: Self.maxRecordingSeconds)
        } catch {
            errorMessage = "Couldn't start recording: \(error.localizedDescription)"
            return
        }
        setupLivePlayback()
        recordingStartPosition = p
        recordHead = 0
        recordAnchorHead = 0
        recordAnchorTime = CACurrentMediaTime()
        isRecording = true
        isPlaying = false
        duration = Self.maxRecordingSeconds
        currentTime = 0
        rebasePlatter()
        startTimer()
        updateNowPlaying()
    }

    private func finishRecording() {
        guard isRecording else { return }
        endFastSeek()
        if isScrubbing { endScrub() }
        let (samples, sr) = mic.stop()
        isRecording = false
        teardownLivePlayback()
        guard samples.count >= Int(sr * 0.3),                           // Too short: treat as an accidental tap and keep the previous take
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr,
                                      channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))
        else {
            syncFromDeck()
            return
        }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        if let old = recordingNode { engine.detach(old) }
        recordingDeck.load(buf)
        recordingNode = makeNode(for: recordingDeck)
        hasRecording = true
        try? ensureEngineRunning()
        activate(.recording, seekTo: 0, play: true)
    }

    /// Connect the recording timeline to the engine; audible only while scratching / fast seeking.
    private func setupLivePlayback() {
        guard let tl = mic.timeline else { return }
        liveDeck.load(tl)
        liveDeck.setLiveLength(0)
        let node = makeNode(for: liveDeck)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: liveDeck.sampleRate, channels: 2)!
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        liveNode = node
    }

    private func teardownLivePlayback() {
        if let n = liveNode {
            engine.disconnectNodeOutput(n)
            engine.detach(n)                  // Detach the node before freeing the buffer
            liveNode = nil
        }
        liveDeck.unload()
    }

    private func syncFromDeck() {
        let d = deck
        duration = Double(d.length) / d.sampleRate
        currentTime = d.snapshot().pos / d.sampleRate
        rebasePlatter()
    }

    func toggleSource() {
        guard hasOriginal, hasRecording, !isRecording else { return }
        if source == .original {
            activate(.recording, seekTo: 0, play: true)
        } else {
            activate(.original, seekTo: recordingStartPosition, play: true)
        }
    }

    private func activate(_ s: Source, seekTo: TimeInterval?, play: Bool) {
        endFastSeek(allowJump: false)
        if isScrubbing { endScrub() }
        deck.setPlaying(false)
        if let old = activeNode { engine.disconnectNodeOutput(old) }
        source = s
        routedDirect = nil
        applyRoute()
        let d = deck
        duration = Double(d.length) / d.sampleRate
        if let t = seekTo { d.seek(frames: min(max(t, lowerBound), upperBound) * d.sampleRate) }
        currentTime = d.snapshot().pos / d.sampleRate
        rebasePlatter()
        if play { d.setPlaying(true) }
        isPlaying = play
        updateNowPlaying()
    }

    // MARK: Hold to fast-forward / rewind (5x)

    static let fastSeekSpeed = 5.0
    /// Past 5 s of holding it goes to 50x and mutes (it would only be noise).
    static let fastSeekBoostAfter = 5.0
    static let fastSeekBoostSpeed = 50.0
    @ObservationIgnored private var fastSeekMuted = false

    func beginFastSeek(direction d: Int) {
        guard canControl, !isScrubbing else { return }
        let v = Double(d) * Self.fastSeekSpeed
        seekAtLimit = false
        fastSeekPressTime = CACurrentMediaTime()
        fastSeekPressPos = currentTime
        beginScrub(initialVelocity: v)
        seekPos = currentTime
        seekDir = d
        lastSeekTick = CACurrentMediaTime()
        scrub(to: seekPos, velocity: v)
        seekTimer = Self.commonModeTimer(interval: 1.0 / 60.0) { [weak self] in
            Task { @MainActor in self?.seekTick() }
        }
    }

    /// A tap (< 0.2 s) with subtitles undoes the slight seek and jumps by sentence instead.
    func endFastSeek(allowJump: Bool = true) {
        guard seekDir != 0 else { return }
        let dir = seekDir
        seekTimer?.invalidate()
        seekTimer = nil
        seekDir = 0
        endScrub()
        if fastSeekMuted { fastSeekMuted = false; engine.mainMixerNode.outputVolume = 1 }
        if allowJump, !cues.isEmpty, source == .original, !isRecording,
           CACurrentMediaTime() - fastSeekPressTime < 0.2 {
            seek(to: fastSeekPressPos)
            jumpCue(dir)
        }
    }

    private func seekTick() {
        guard seekDir != 0 else { return }
        let now = CACurrentMediaTime()
        let dt = now - lastSeekTick
        lastSeekTick = now
        let boosted = now - fastSeekPressTime >= Self.fastSeekBoostAfter
        if boosted && !fastSeekMuted { fastSeekMuted = true; engine.mainMixerNode.outputVolume = 0 }
        let speed = boosted ? Self.fastSeekBoostSpeed : Self.fastSeekSpeed
        let v = Double(seekDir) * speed
        let raw = seekPos + v * dt
        seekPos = min(max(raw, lowerBound), upperBound)
        if raw != seekPos {
            if !seekAtLimit { seekAtLimit = true; hitLimit() }
        } else {
            seekAtLimit = false
        }
        scrub(to: seekPos, velocity: v)
    }

    // MARK: Scratching

    func beginScrub(initialVelocity: Double = 0) {
        guard canControl, !isScrubbing else { return }
        isScrubbing = true
        if isRecording {
            mic.setWriting(false)
            liveDeck.setLiveLength(mic.extentFrames)
            liveDeck.seek(frames: recordHead * liveDeck.sampleRate)
            liveDeck.beginScratch(velocity: initialVelocity * liveDeck.sampleRate)
            return
        }
        ensureAudioRunning()
        applyRoute()
        deck.beginScratch(velocity: initialVelocity * deck.sampleRate)
        timePitch.rate = 1.0
    }

    func scrub(to time: TimeInterval, velocity: Double) {
        guard isScrubbing else { return }
        let lo = lowerBound, hi = upperBound
        let t = min(max(lo, time), hi)
        currentTime = t
        advancePlatter()
        // Pinned at a limit while still pushed outward: zero the velocity so audio doesn't extrapolate past it
        let v = ((t >= hi && velocity > 0) || (t <= lo && velocity < 0)) ? 0 : velocity
        lastScrubSpeed = v
        if isRecording {
            recordHead = t
            liveDeck.setScratch(frames: t * liveDeck.sampleRate, velocity: v * liveDeck.sampleRate)
            return
        }
        deck.setScratch(frames: t * deck.sampleRate, velocity: v * deck.sampleRate)
    }

    func endScrub() {
        guard isScrubbing else { return }
        isScrubbing = false
        if isRecording {
            liveDeck.endScratch()
            recordAnchorHead = recordHead
            recordAnchorTime = CACurrentMediaTime()
            mic.seekWrite(seconds: recordHead)
            mic.setWriting(true)
            return
        }
        deck.endScratch()
        lastScrubSpeed = 0
        deck.window?.prepareSync(around: Int(deck.snapshot().pos))
        timePitch.rate = rate
        applyRoute()
        currentTime = deck.snapshot().pos / deck.sampleRate     // Playback lags the finger slightly: that small rebound doesn't drive the platter
        rebasePlatter()
        updateNowPlaying()
    }

    // MARK: Timer (syncs the audio thread's position to the UI)

    /// Tell the ring buffer what to hold: around the playhead; from A while only A is set; pinned over [A, B] while looping.
    private func updateWindow() {
        guard let w = originalDeck.window else { return }
        // Fast drags (> 8x) are muted: don't move the window; endScrub reloads on release
        if isScrubbing && abs(lastScrubSpeed) > 8 { return }
        let sr = w.sampleRate, cap = w.capacity, total = w.totalFrames
        let pos = Int(originalDeck.snapshot().pos)
        var lo: Int
        if let a = loopA, let b = loopB, Int((b - a) * sr) <= cap {
            let pad = (cap - Int((b - a) * sr)) / 2
            lo = Int(a * sr) - pad
        } else if let a = loopA {
            lo = Int(a * sr)
        } else {
            lo = pos - Int(Self.windowBehind * sr)
        }
        lo = max(0, min(lo, total - cap))
        w.setDesired(lo: lo, hi: lo + cap, focus: pos, hysteresis: Int(sr))
    }

    /// Timer in .common mode: scrolling the subtitle list switches the run loop to tracking mode and would freeze a default-mode timer (and the platter).
    private static func commonModeTimer(interval: TimeInterval, _ fire: @escaping () -> Void) -> Timer {
        let t = Timer(timeInterval: interval, repeats: true) { _ in fire() }
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Self.commonModeTimer(interval: 1.0 / 60.0) { [weak self] in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        tickCount &+= 1
        if tickCount % 60 == 0 { persist() }
        if isRecording {
            // Recording: time follows the wall clock (mic blocks are too coarse to drive the display); while scratching, the hand.
            if !isScrubbing {
                recordHead = recordAnchorHead + (CACurrentMediaTime() - recordAnchorTime)
                currentTime = recordHead
                advancePlatter()
            }
            let rms = mic.takeLevel()
            if isScrubbing {
                let p = liveDeck.takeLevels()
                levelL = Self.meter(levelL, peak: p.left)
                levelR = Self.meter(levelR, peak: p.right)
            } else {
                levelL = Self.meter(levelL, peak: rms)
                levelR = Self.meter(levelR, peak: rms)
            }
            if recordHead >= Self.maxRecordingSeconds || mic.isFull { finishRecording() }
            return
        }
        guard hasAudio else { return }
        let s = deck.snapshot()
        if s.playing && !engine.isRunning {
            ensureAudioRunning()
            if !engine.isRunning { deck.setPlaying(false) }
        }
        if !isScrubbing {
            currentTime = s.pos / deck.sampleRate
            if s.wraps != lastWraps {
                lastWraps = s.wraps
                rebasePlatter()
                if abState == .a { engageAutoB() }
            } else {
                advancePlatter()
            }
        }
        if abState == .a, let a = loopA, currentTime >= a + Self.maxLoopSeconds - 0.02 {
            engageAutoB()
        }
        updateWindow()
        if isPlaying != s.playing {
            isPlaying = s.playing
            updateNowPlaying()
        }
        let peaks = deck.takeLevels()
        levelL = Self.meter(levelL, peak: peaks.left)
        levelR = Self.meter(levelR, peak: peaks.right)
    }

    /// Level meter scale: -54…0 dB → 0…1, instant attack, ~0.4 s release.
    private static func meter(_ current: Float, peak: Float) -> Float {
        let db = peak > 0 ? 20 * log10(peak) : -120   // `peak` is actually RMS here
        let target = min(max((db + 54) / 54, 0), 1)
        return max(target, current - 1.0 / (0.4 * 60))
    }

    // MARK: Lock screen / headphones / Control Center

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()

        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let s = self, !s.isPlaying { s.togglePlay() }
            }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let s = self, s.isPlaying { s.togglePlay() }
            }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlay() }
            return .success
        }
        c.skipBackwardCommand.preferredIntervals = [5]
        c.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(-5) }
            return .success
        }
        c.skipForwardCommand.preferredIntervals = [5]
        c.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(5) }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.jumpCue(1) }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.jumpCue(-1) }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let pos = e.positionTime
            Task { @MainActor in self?.seek(to: pos) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard hasAudio else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: hasOriginal ? title : "Recording",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
        ]
    }
}
