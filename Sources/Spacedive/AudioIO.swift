import AVFoundation

/// Mic in (16 kHz PCM16 mono) and Gemini's voice out (24 kHz PCM16 mono) on one engine,
/// so Apple's voice processing can cancel Spacedive's own voice out of the mic.
/// Call from the main thread; `onChunk` is delivered there too.
final class AudioIO {
    /// A PCM16 chunk, and what the local detector made of it.
    var onChunk: ((Data, SpeechDetector) -> Void)?

    var isPlaying: Bool { pendingBuffers > 0 }
    /// Loudness of the last mic chunk, 0 to 1.
    var level: Float { min(1, speech.level * 12) }

    private static let voiceFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var echoCancelled = false
    private var pendingBuffers = 0
    private var generation = 0
    private var configObserver: NSObjectProtocol?
    private var speech = SpeechDetector()

    func start() throws {
        stop()
        do {
            try startEngine(voiceProcessing: true)
        } catch {
            // Some audio devices refuse voice processing. Without it the mic is
            // muted while Spacedive talks, so it can't hear itself.
            stop()
            try startEngine(voiceProcessing: false)
        }
    }

    private func startEngine(voiceProcessing: Bool) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let input = engine.inputNode
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.voiceFormat)

        // Set by hand because the default connection copies the device's format, which
        // doesn't work with the voice unit and is briefly invalid after it fails.
        engine.connect(engine.mainMixerNode, to: engine.outputNode,
                       format: AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))

        guard input.outputFormat(forBus: 0).sampleRate > 0 else {
            throw NSError(domain: "Spacedive", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone found"])
        }
        // No explicit format: right after a device change the reported one can be
        // stale, and AVAudioEngine crashes the app on a mismatch.
        let converter = MicConverter()
        input.installTap(onBus: 0, bufferSize: 4800, format: nil) { [weak self] buffer, _ in
            guard let pcm = converter.convert(buffer) else { return }
            DispatchQueue.main.async { self?.deliver(pcm) }
        }

        self.engine = engine
        self.player = player
        echoCancelled = voiceProcessing
        engine.prepare()
        try engine.start()
        player.play()

        // Headphones plugged in, default device changed: the engine stops itself.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let self, let engine, self.engine === engine, !engine.isRunning else { return }
                try? self.start()
            }
        }
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        generation += 1
        pendingBuffers = 0
        engine?.inputNode.removeTap(onBus: 0)
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
    }

    // MARK: Mic

    private func deliver(_ pcm: Data) {
        guard engine != nil else { return }
        if !echoCancelled && isPlaying {
            let silence = Data(count: pcm.count)
            speech.hear(silence)
            onChunk?(silence, speech)
        } else {
            speech.hear(pcm)
            onChunk?(pcm, speech)
        }
    }

    // MARK: Playback

    func play(_ pcm: Data) {
        guard let player, let engine, engine.isRunning else { return }
        let count = pcm.count / 2
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: Self.voiceFormat, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        pcm.withUnsafeBytes { raw in
            for i in 0..<count {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                buffer.floatChannelData![0][i] = Float(sample) / 32768
            }
        }
        pendingBuffers += 1
        let current = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                self.pendingBuffers -= 1
            }
        }
    }

    func stopPlayback() {
        generation += 1
        pendingBuffers = 0
        player?.stop()
        if engine?.isRunning == true { player?.play() }
    }
}

/// Turns whatever the mic delivers into 16 kHz PCM16 mono. Used on the tap's thread only.
private final class MicConverter: @unchecked Sendable {
    private static let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        let rate = buffer.format.sampleRate
        if converter?.inputFormat.sampleRate != rate {
            converter = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
                .flatMap { AVAudioConverter(from: $0, to: Self.output) }
        }
        guard let converter, let source = buffer.floatChannelData, buffer.frameLength > 0,
              let mono = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: buffer.frameLength) else { return nil }
        // Voice processing can hand over many channels; only the first is the clean mic.
        mono.frameLength = buffer.frameLength
        let stride = buffer.stride
        for i in 0..<Int(buffer.frameLength) { mono.floatChannelData![0][i] = source[0][i * stride] }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.output.sampleRate / rate) + 32
        guard let result = AVAudioPCMBuffer(pcmFormat: Self.output, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: result, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, result.frameLength > 0 else { return nil }
        return Data(bytes: result.int16ChannelData![0], count: Int(result.frameLength) * 2)
    }
}

/// Rough local sound detector, for any chunk length. Gemini does the real turn detection;
/// this only decides what is worth sending at all.
struct SpeechDetector {
    private(set) var level: Float = 0
    private var floor: Float = 0.005
    private var loudTime: Double = 0

    /// Anything above the room's background, so quiet speech passes too.
    private(set) var isSound = false
    /// Clearly someone talking, for at least a moment.
    private(set) var isSpeech = false

    mutating func hear(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        let sum = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).reduce(Float(0)) { $0 + (Float($1) / 32768) * (Float($1) / 32768) }
        }
        let duration = Double(count) / 16000
        level = (sum / Float(count)).squareRoot()
        isSound = level > max(0.0025, floor * 2)
        loudTime = level > max(0.008, floor * 3) ? loudTime + duration : 0
        isSpeech = loudTime >= 0.15
        // Follow quiet at once and noise slowly, so steady noise stops counting.
        floor = level < floor ? level : floor + (level - floor) * Float(min(1, duration * 0.1))
    }
}

/// Lets sound through and keeps silence on this Mac. Live audio is billed for as long as it
/// streams, and an empty room is nobody's business.
struct MicGate {
    enum Action: Equatable { case send([Data]), endStream, keepAlive, nothing }

    /// Sent ahead of the first sound, so words don't lose their beginning.
    private static let leadIn = 0.5
    /// Well past the server's own end-of-turn silence, which needs to hear the pause.
    private static let tail = 2.0
    /// The server hangs up after 120 seconds without a message.
    private static let keepAliveEvery = 60.0

    private var waiting: [Data] = []
    private var waitingTime = 0.0
    private var quietTime = 0.0
    private(set) var isOpen = false

    mutating func pass(_ chunk: Data, isSound: Bool) -> Action {
        let duration = Double(chunk.count / 2) / 16000
        quietTime = isSound ? 0 : quietTime + duration
        if isOpen {
            guard quietTime >= Self.tail else { return .send([chunk]) }
            isOpen = false
            quietTime = 0
            return .endStream
        }
        waiting.append(chunk)
        waitingTime += duration
        while waitingTime > Self.leadIn, waiting.count > 1 {
            waitingTime -= Double(waiting.removeFirst().count / 2) / 16000
        }
        if isSound {
            defer { waiting = []; waitingTime = 0 }
            isOpen = true
            return .send(waiting)
        }
        if quietTime >= Self.keepAliveEvery {
            quietTime = 0
            return .keepAlive
        }
        return .nothing
    }
}
