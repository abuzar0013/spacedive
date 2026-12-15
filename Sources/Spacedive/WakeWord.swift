import AVFoundation
import Speech

/// Waits for "Hey Juno" while the call is disconnected. Runs entirely on this Mac: it uses
/// Apple's on-device recognition and has no online fallback.
@MainActor
final class WakeListener {
    /// What the user calls the assistant. Picked by testing: the recognizer gets it right in
    /// Indian, British and American voices, and everyday Hindi or English doesn't trigger it.
    nonisolated static let name = "Juno"

    /// Called with the audio from the wake phrase on, so that a request made in the same
    /// breath isn't lost.
    var onWake: (([Data]) -> Void)?
    /// Handed to the call on waking, because the user may still be talking.
    private(set) var gate = MicGate()

    private let recognizer: SFSpeechRecognizer? = {
        let locales = Locale.current.region?.identifier == "IN" ? ["en-IN", "en-US"] : ["en-US", "en-IN"]
        return locales.lazy.compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }.first { $0.supportsOnDeviceRecognition }
    }()
    private var attempt: Attempt?

    // MARK: Permission

    static var isDenied: Bool { [.denied, .restricted].contains(SFSpeechRecognizer.authorizationStatus()) }
    var isUsable: Bool { recognizer != nil && SFSpeechRecognizer.authorizationStatus() == .authorized }

    static func askPermission(then done: @escaping @MainActor () -> Void) {
        SFSpeechRecognizer.requestAuthorization { _ in DispatchQueue.main.async { done() } }
    }

    // MARK: Listening

    func hear(_ chunk: Data, isSound: Bool) {
        switch gate.pass(chunk, isSound: isSound) {
        case .send(let chunks):
            let current = attempt ?? begin()
            for chunk in chunks { current?.add(chunk, isSound: isSound) }
            // Long stretches of talk or television: start over now and then, with a
            // second of overlap in case the name falls on the seam.
            if let current, current.seconds > 15 {
                current.finish()
                attempt = nil
                let next = begin()
                for chunk in current.audio.suffix(10) { next?.add(chunk, isSound: true) }
            }
        case .endStream:
            attempt?.finish()
            attempt = nil
        case .keepAlive, .nothing:
            break
        }
    }

    func reset() {
        attempt?.cancel()
        attempt = nil
        gate = MicGate()
    }

    private func begin() -> Attempt? {
        guard let recognizer, isUsable else { return nil }
        let new = Attempt()
        new.task = recognizer.recognitionTask(with: new.request) { [weak self, weak new] result, _ in
            // Errors here only mean that nothing was recognized.
            guard let text = result?.bestTranscription.formattedString else { return }
            MainActor.assumeIsolated {
                guard let self, let new, !new.isOver, Self.isCall(text) else { return }
                new.cancel()
                self.onWake?(new.audioFromWakePhrase)
            }
        }
        attempt = new
        return new
    }

    /// "Hey Juno" anywhere, or a sentence that starts with the name.
    nonisolated static func isCall(_ text: String) -> Bool {
        // "Play" is what the recognizer makes of "hey" in some American voices.
        let greetings: Set = ["hey", "hi", "hello", "ok", "okay", "he", "hay", "oh", "are", "arre", "arey", "play"]
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        return words.indices.contains { words[$0] == name.lowercased() && ($0 == 0 || greetings.contains(words[$0 - 1])) }
    }

    /// One stretch of sound being recognized.
    private final class Attempt {
        let request = SFSpeechAudioBufferRecognitionRequest()
        var task: SFSpeechRecognitionTask?
        private(set) var audio: [Data] = []
        private(set) var seconds = 0.0
        private(set) var isOver = false
        private var lastSound = 0.0
        private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

        init() {
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = .search
            request.contextualStrings = ["Hey \(WakeListener.name)", WakeListener.name]
        }

        func add(_ chunk: Data, isSound: Bool) {
            audio.append(chunk)
            seconds += Double(chunk.count) / 32000
            if isSound { lastSound = seconds }
            let frames = AVAudioFrameCount(chunk.count / 2)
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: frames) else { return }
            buffer.frameLength = frames
            chunk.withUnsafeBytes { buffer.int16ChannelData![0].update(from: $0.bindMemory(to: Int16.self).baseAddress!, count: Int(frames)) }
            request.append(buffer)
        }

        /// Whatever was said well before the name stays on this Mac.
        var audioFromWakePhrase: [Data] {
            var position = 0.0
            return audio.filter { chunk in
                position += Double(chunk.count) / 32000
                return position > lastSound - 3
            }
        }

        func finish() { request.endAudio() }

        func cancel() {
            isOver = true
            task?.cancel()
        }
    }
}
