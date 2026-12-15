import AppKit
import Combine
import os

/// Ties the pieces together: mic and screen to Gemini, Gemini's voice and tool calls to the Mac.
@MainActor
final class Agent: ObservableObject {
    enum Phase: Equatable {
        /// Not set up yet.
        case off
        /// Hung up. The wake word or the Connect button starts the next call.
        case disconnected
        case connecting, ready
        case failed(String)
    }

    @Published private(set) var phase: Phase = .off { didSet { updateMood() } }
    /// The latest exchange.
    private var heardText = ""
    private var saidText = ""
    /// Gemini refused the key; the argument says why.
    var onKeyRejected: ((String) -> Void)?

    private let log = Logger(subsystem: "com.spacedive.app", category: "agent")
    private let overlay = Overlay()
    private let audio = AudioIO()
    private let wake = WakeListener()
    private lazy var toolbox = Toolbox(overlay: overlay)

    private var client: LiveClient?
    private var resumeHandle: String?
    /// The last few exchanges, for connections that can't be resumed. Kept in memory only.
    private var history: [Exchange] = []
    private var startedFresh = true
    private var failedAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    private var reconnectWhenIdle = false
    private var activity: NSObjectProtocol?
    private var hangUpAfterReply = false
    private var introduceVoice = false
    private var voiceIsNew = false
    /// What the current connection answers with.
    private var output = OutputModality.audio
    /// Set once Gemini turns TEXT down, so it is asked only once per launch.
    private var textRefused = false

    private var queue: [[ToolCall]] = []
    private var worker: Task<Void, Never>?
    private var cancelledCalls: Set<String> = []
    private var stoppedByUser = false

    private var gate = MicGate()
    /// Mic audio waiting for the connection to come up.
    private var pending: [MicGate.Action] = []
    private var capturing = false
    /// The last picture sent on the video stream of this connection.
    private var sentFingerprint: [UInt8] = []
    private var lastFrameAt = Date.distantPast
    private var lastSpeechAt = Date.distantPast

    private var escapeMonitor: Any?

    private var heardIsOld = true
    private var saidIsOld = true
    private var announceReady = false

    init() {
        audio.onChunk = { [weak self] pcm, detector in
            MainActor.assumeIsolated { self?.heard(pcm, detector) }
        }
        wake.onWake = { [weak self] audio in self?.answer(audio) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.phase == .disconnected { return self.waitForWakeWord() }
                guard self.phase == .ready || self.phase == .connecting else { return }
                try? self.audio.start()
                self.connect()
            }
        }
    }

    // MARK: Lifecycle

    /// Starts a call. `announce` says so under the cursor once it is up, for the first run.
    func start(announce: Bool = false) {
        guard Settings.apiKey != nil else { return }
        stop()
        announceReady = announce
        watchEscape()
        do {
            try audio.start()
        } catch {
            fail("Microphone problem: \(error.localizedDescription)")
            return
        }
        stayAwake()
        failedAttempts = 0
        connect()
    }

    /// Everything off, the mic included.
    func stop() {
        reconnectTask?.cancel()
        dropConnection()
        audio.stop()
        overlay.hide()
        wake.reset()
        gate = MicGate()
        pending = []
        introduceVoice = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        phase = .off
    }

    /// Keeps macOS from napping a windowless app while it listens.
    private func stayAwake() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Listening")
    }

    // MARK: Hanging up and waking

    /// Ends the call but keeps the app around. The mic goes off with it, unless the user
    /// turned on the wake word.
    func hangUp() {
        log.info("hung up")
        stop()
        phase = .disconnected
        if Settings.voiceOutput { NSSound(named: "Bottle")?.play() }
        waitForWakeWord()
    }

    func wakeWordChanged() {
        if phase == .disconnected {
            waitForWakeWord()
        } else if Settings.wakeWord, !wake.isUsable, !WakeListener.isDenied {
            WakeListener.askPermission {}
        }
    }

    private func waitForWakeWord() {
        wake.reset()
        guard Settings.wakeWord else { return audio.stop() }
        guard wake.isUsable else {
            audio.stop()
            if !WakeListener.isDenied {
                WakeListener.askPermission { [weak self] in
                    guard let self, self.phase == .disconnected, self.wake.isUsable else { return }
                    self.waitForWakeWord()
                }
            }
            return
        }
        do {
            try audio.start()
            stayAwake()
        } catch {
            log.error("wake word mic: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The user said the name. The mic keeps running, and what they said goes out first.
    private func answer(_ spoken: [Data]) {
        guard phase == .disconnected else { return }
        log.info("woken up")
        gate = wake.gate
        pending = [.send(spoken)]
        // Recognized only after the user went quiet, so no pause will follow from the mic.
        // The server needs to hear one, or it waits for the end of the sentence forever.
        if !gate.isOpen { pending += [.send([Data(count: 32000)]), .endStream] }
        wake.reset()
        if Settings.voiceOutput { NSSound(named: "Pop")?.play() }
        watchEscape()
        failedAttempts = 0
        connect()
    }

    /// Esc stops whatever is running, except when Spacedive pressed it itself.
    /// Installed on start: a monitor added before Accessibility is granted stays deaf.
    private func watchEscape() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53,
                  event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Computer.eventTag else { return }
            MainActor.assumeIsolated { self?.interruptByUser() }
        }
    }

    func voiceOutputChanged() {
        if Settings.voiceOutput { overlay.hideCaption() } else { audio.stopPlayback() }
        saidIsOld = true
        // The modality is fixed when connecting, so switching it takes a new connection.
        if wantedOutput != output { reconnectWhenIdle = true }
    }

    /// The voice is fixed per connection too, and a resumed one falls back to the old voice,
    /// so this starts a fresh one and hands it the history. During a call the new voice says
    /// something, so the user hears what they picked.
    func voiceChanged() {
        voiceIsNew = true
        guard phase == .ready || phase == .connecting, output == .audio else { return }
        introduceVoice = true
        reconnectWhenIdle = true
    }

    private var wantedOutput: OutputModality { Settings.voiceOutput || textRefused ? .audio : .text }

    private func dropConnection() {
        client?.close()
        client = nil
        queue = []
        worker?.cancel()
        toolbox.computer.releaseAll()
        audio.stopPlayback()
        reconnectWhenIdle = false
        hangUpAfterReply = false
        // Whatever comes next is a new exchange, even if the last one was cut short.
        heardIsOld = true
        saidIsOld = true
    }

    private func connect() {
        guard let key = Settings.apiKey else { return }
        reconnectTask?.cancel()
        dropConnection()
        phase = .connecting
        sentFingerprint = []
        output = wantedOutput
        if voiceIsNew {
            voiceIsNew = false
            resumeHandle = nil
        }
        startedFresh = resumeHandle == nil
        let client = LiveClient()
        self.client = client
        client.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        client.connect(apiKey: key, output: output, voice: Settings.voice, tools: Toolbox.declarations, resumeHandle: resumeHandle)
    }

    private func fail(_ message: String) {
        stop()
        phase = .failed(message)
        overlay.showCaption(message, for: 10)
    }

    private func connectionClosed(_ failure: LiveFailure) {
        let wasReady = phase == .ready
        log.error("session closed: \(failure.detail, privacy: .public)")
        dropConnection()
        if failure.kind == .modalityRefused, output == .text {
            // gemini-4-live answers only in audio today. Show the transcript of that instead.
            textRefused = true
            return connect()
        }
        if failure.needsUser {
            fail(failure.message)
            if failure.kind == .invalidKey { onKeyRejected?(failure.message) }
            return
        }
        // A stale resume handle fails setup; the next try starts a fresh conversation.
        if !wasReady { resumeHandle = nil }
        failedAttempts += 1
        if failure.kind == .unknown, failedAttempts >= 5 {
            fail(failure.detail.isEmpty ? "Gemini keeps closing the session. Check the key's plan in AI Studio." : failure.detail)
            return
        }
        phase = .connecting
        // The routine 10-minute reconnect takes a second and stays invisible; a call that
        // is really gone takes the pointer with it.
        if failedAttempts == 2 {
            overlay.hidePointer()
            overlay.showCaption(failure.message, for: 6)
        }
        let delay = failedAttempts == 1 ? 0.3 : min(30, pow(2, Double(failedAttempts - 1)))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func reconnectIfDue() {
        guard reconnectWhenIdle, phase == .ready, worker == nil, queue.isEmpty, !audio.isPlaying,
              Date().timeIntervalSince(lastSpeechAt) > 2 else { return }
        connect()
    }

    // MARK: Events from Gemini

    private func handle(_ event: LiveEvent) {
        switch event {
        case .ready:
            phase = .ready
            overlay.show()
            if announceReady {
                announceReady = false
                overlay.showCaption("Ready. Just talk to me. Esc stops me.", for: 5)
            }
            if startedFresh { client?.sendHistory(history) }
            if introduceVoice {
                introduceVoice = false
                client?.sendText("(The user just picked this voice for you. Say one short sentence so they can hear it, in the language you have been speaking.)")
            }
            if !pending.isEmpty {
                Task {
                    await sendFrame()
                    let waiting = pending
                    pending = []
                    waiting.forEach(transmit)
                }
            }
            let current = client
            Task { [weak self] in
                // Only a connection that lasts clears the failure count, or a
                // session that dies right after setup would be retried at full speed.
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, let current, self.client === current else { return }
                self.failedAttempts = 0
            }
        case .audio(let pcm):
            if Settings.voiceOutput { audio.play(pcm) }
        case .outputText(let text):
            saidText = saidIsOld ? text : saidText + text
            saidIsOld = false
            heardIsOld = true
            if !Settings.voiceOutput || output == .text { overlay.showCaption(saidText) }
        case .inputText(let text):
            heardText = heardIsOld ? text : heardText + text
            heardIsOld = false
            // Speech too quiet for the local detector still deserves a fresh look.
            if worker == nil, Date().timeIntervalSince(lastFrameAt) > 2 { sendFrameSoon() }
        case .interrupted:
            audio.stopPlayback()
            overlay.hideCaption()
            saidIsOld = true
        case .turnComplete:
            if !saidIsOld {
                history = (history + [Exchange(heard: heardText, said: saidText)]).suffix(12)
            }
            saidIsOld = true
            heardIsOld = true
            if !Settings.voiceOutput || output == .text { overlay.hideCaption(after: min(15, 3 + Double(saidText.count) * 0.05)) }
            if hangUpAfterReply { hangUpOnceQuiet() }
        case .toolCalls(let calls):
            saidIsOld = true
            heardIsOld = true
            queue.append(calls)
            runNext()
        case .toolCallsCancelled(let ids):
            cancelledCalls.formUnion(ids)
            worker?.cancel()
            hangUpAfterReply = false
        case .resumeHandle(let handle):
            resumeHandle = handle
        case .goAway:
            reconnectWhenIdle = true
        case .closed(let failure):
            connectionClosed(failure)
        }
    }

    // MARK: Microphone and screen

    private func heard(_ pcm: Data, _ detector: SpeechDetector) {
        if phase == .disconnected { return wake.hear(pcm, isSound: detector.isSound) }
        guard phase == .ready || phase == .connecting else { return }
        let action = gate.pass(pcm, isSound: detector.isSound)
        if phase == .ready, pending.isEmpty {
            transmit(action)
        } else if action != .nothing, action != .keepAlive, pending.count < 300 {
            // Still connecting: hold on to what the user is saying.
            pending.append(action)
        }
        if detector.isSpeech {
            lastSpeechAt = Date()
            // Screenshots go out only while someone talks and after actions, not
            // around the clock: cheaper, and the idle screen stays private.
            if worker == nil { sendFrameSoon() }
        }
        updateMood()
        reconnectIfDue()
    }

    private func transmit(_ action: MicGate.Action) {
        switch action {
        case .send(let chunks): chunks.forEach { client?.sendAudio($0) }
        case .endStream: client?.endAudioStream()
        case .keepAlive:
            client?.sendAudio(Data(count: 3200))
            client?.endAudioStream()
        case .nothing: break
        }
    }

    private func sendFrameSoon() {
        guard phase == .ready, !capturing, Date().timeIntervalSince(lastFrameAt) >= 1 else { return }
        Task { await sendFrame() }
    }

    private func sendFrame() async {
        capturing = true
        defer { capturing = false }
        // A tool call that started meanwhile brings its own, newer screenshot.
        guard let frame = try? await Screen.capture(), worker == nil else { return }
        toolbox.bounds = frame.bounds
        lastFrameAt = Date()
        // The same picture again would only add tokens that every later turn pays for.
        let fingerprint = frame.fingerprint
        guard Frame.changed(fingerprint, sentFingerprint) else { return }
        sentFingerprint = fingerprint
        client?.sendFrame(frame.jpeg)
    }

    // MARK: Tool calls

    private func runNext() {
        guard worker == nil, !queue.isEmpty, let client else { return }
        let calls = queue.removeFirst()
        stoppedByUser = false
        worker = Task { [weak self] in
            await self?.run(calls, for: client)
            self?.worker = nil
            self?.updateMood()
            self?.runNext()
        }
        updateMood()
    }

    private func run(_ calls: [ToolCall], for client: LiveClient) async {
        var responses: [ToolResponse] = []
        for call in calls {
            log.info("tool \(call.name, privacy: .public)")
            if call.name == Toolbox.endCall {
                hangUpAfterReply = true
                responses.append(ToolResponse(id: call.id, name: call.name, body: ["result": "Hanging up now. If you already said goodbye, say nothing more."]))
                continue
            }
            var body: [String: Any]
            do {
                try Task.checkCancellation()
                body = try await toolbox.run(call)
            } catch is CancellationError {
                toolbox.computer.releaseAll()
                body = ["error": "Cancelled"]
            } catch {
                body = ["error": error.localizedDescription]
            }
            responses.append(ToolResponse(id: call.id, name: call.name, body: body))
        }

        if !Task.isCancelled, let last = calls.last, last.name != Toolbox.endCall {
            do {
                try await toolbox.computer.pause(calls.map { Toolbox.settleTime(after: $0.name) }.max() ?? 0)
                let frame = try await Screen.capture()
                toolbox.bounds = frame.bounds
                lastFrameAt = Date()
                responses[responses.count - 1].screenshot = frame.jpeg
                let facts = await toolbox.screenFacts(after: last, frame: frame)
                if !facts.isEmpty { responses[responses.count - 1].body["screen"] = facts }
            } catch is CancellationError {
                // Answered below, if the server still wants an answer.
            } catch {
                responses[responses.count - 1].body["screenshot"] = "unavailable: \(error.localizedDescription)"
            }
        }

        guard self.client === client else { return }
        var wanted = responses.filter { !cancelledCalls.contains($0.id) }
        cancelledCalls.subtract(calls.map(\.id))
        guard !wanted.isEmpty else { return }
        if stoppedByUser {
            for i in wanted.indices { wanted[i].body["error"] = "The user pressed Esc to stop you. Stop and wait for them." }
        }
        // Keeps the reply in the user's language, and the request in view when a long task
        // pushes the original out of the compressed context.
        if !heardText.isEmpty { wanted[wanted.count - 1].body["user_said"] = heardText }
        client.sendToolResponses(wanted)
        if hangUpAfterReply {
            // In case no goodbye comes.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, self.client === client, self.hangUpAfterReply else { return }
                self.hangUpOnceQuiet()
            }
        }
    }

    private func hangUpOnceQuiet() {
        hangUpAfterReply = false
        let current = client
        Task { [weak self] in
            while let self, self.client === current, self.audio.isPlaying { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard let self, let current, self.client === current else { return }
            self.hangUp()
        }
    }

    private func interruptByUser() {
        guard worker != nil || audio.isPlaying else { return }
        if worker != nil {
            stoppedByUser = true
            worker?.cancel()
        }
        audio.stopPlayback()
        overlay.hideCaption()
    }

    private func updateMood() {
        overlay.level = CGFloat(audio.level)
        if phase != .ready { overlay.mood = .offline }
        else if worker != nil { overlay.mood = .working }
        else if Date().timeIntervalSince(lastSpeechAt) < 0.6 { overlay.mood = .hearing }
        else { overlay.mood = .listening }
    }
}
