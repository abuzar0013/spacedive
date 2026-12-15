import AppKit
import Testing
@testable import Spacedive

@Suite struct KeysTests {
    @Test func parsesCombos() throws {
        #expect(try Keys.parse("cmd+shift+t") == .init(modifiers: ["cmd", "shift"], key: "t"))
        #expect(try Keys.parse("Enter") == .init(key: "enter"))
        #expect(try Keys.parse("Page Down") == .init(key: "pagedown"))
        #expect(try Keys.parse("cmd++") == .init(modifiers: ["cmd", "shift"], key: "="))
        #expect(try Keys.parse("shift") == .init(modifiers: ["shift"]))
        #expect(throws: ActionError.self) { try Keys.parse("hyper+q") }
        #expect(throws: ActionError.self) { try Keys.parse("a+b") }
        #expect(throws: ActionError.self) { try Keys.parse("") }
    }
}

@Suite struct TypingTests {
    @Test func findsTheRealKeyBehindACharacter() throws {
        let star = try #require(Keys.stroke(for: "*")), capital = try #require(Keys.stroke(for: "Q")), four = try #require(Keys.stroke(for: "4"))
        #expect(star.code == 28 && star.shift)
        #expect(capital.code == 12 && capital.shift)
        #expect(four.code == 21 && !four.shift)
        #expect(Keys.stroke(for: "न") == nil)
        #expect(Keys.stroke(for: "👋") == nil)
    }
}

@Suite struct ScreenTests {
    /// The fallback for apps without accessible controls has to place text correctly.
    @Test func readsTextWithItsPosition() throws {
        let image = NSImage(size: NSSize(width: 1000, height: 600), flipped: true) { rect in
            NSColor.white.setFill(); rect.fill()
            ("Submit order" as NSString).draw(at: NSPoint(x: 700, y: 480), withAttributes: [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black])
            return true
        }
        let cgImage = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let found = Frame(jpeg: Data(), bounds: .zero, image: cgImage).readText()
        let button = try #require(found.first { $0.label.contains("Submit") })
        #expect((750...850).contains(button.x) && (800...870).contains(button.y))
    }

    @Test func mapsCoordinatesOnASecondDisplay() {
        let bounds = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        #expect(Screen.toScreen(x: 0, y: 0, in: bounds) == CGPoint(x: -1920, y: 100))
        #expect(Screen.toScreen(x: 999, y: 5000, in: bounds) == CGPoint(x: -1, y: 1179))
        let n = Screen.toNormalized(Screen.toScreen(x: 412, y: 733, in: bounds), in: bounds)
        #expect(n == (412, 733))
    }
}

@Suite struct LiveTests {
    /// Screenshots sent any other way during a tool call never reach the model.
    @Test func screenshotTravelsInsideTheToolResponse() throws {
        let json = ToolResponse(id: "1", name: "click", body: ["result": "done"], screenshot: Data([1, 2, 3])).json
        let part = try #require((json["parts"] as? [[String: Any]])?.first?["inlineData"] as? [String: String])
        #expect(part == ["mimeType": "image/jpeg", "data": "AQID"])
        #expect(ToolResponse(id: "1", name: "click", body: [:]).json["parts"] == nil)
    }

    @MainActor @Test func setupIsValidJSON() throws {
        let setup = LiveClient.setupMessage(output: .audio, voice: .charon, tools: Toolbox.declarations, resumeHandle: nil)
        #expect(JSONSerialization.isValidJSONObject(setup))
        let body = try #require(setup["setup"] as? [String: Any])
        #expect(body["model"] as? String == "models/gemini-4-live")
        #expect((body["sessionResumption"] as? [String: String])?.isEmpty == true)
    }

    @Test func parsesSeveralPartsInOneMessage() throws {
        let json = """
        {"serverContent": {"modelTurn": {"parts": [{"inlineData": {"data": "AAAA"}}, {"inlineData": {"data": "AAAA"}}]},
                           "outputTranscription": {"text": "ok"}, "turnComplete": true},
         "toolCall": {"functionCalls": [{"id": "1", "name": "click", "args": {"x": 5, "y": 6}}]}}
        """
        let message = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let events = LiveClient.parse(message)
        #expect(events.count == 5)
        guard case .toolCalls(let calls) = events[4] else { Issue.record("no tool call"); return }
        #expect(calls[0].args["x"] as? Double == 5)
    }

    /// Talks to the real endpoint: a made-up key must come back as "invalid key".
    @MainActor @Test(.timeLimit(.minutes(1))) func realServerRejectsABadKey() async {
        let client = LiveClient()
        let failure: LiveFailure = await withCheckedContinuation { done in
            client.onEvent = { if case .closed(let failure) = $0 { done.resume(returning: failure) } }
            client.connect(apiKey: "not-a-real-key", output: .audio, voice: .charon, tools: Toolbox.declarations, resumeHandle: nil)
        }
        print("server said:", failure.detail)
        #expect(failure.kind == .invalidKey)
    }

    @MainActor @Test func modalityFollowsTheRequest() throws {
        func parts(_ output: OutputModality) throws -> (modalities: [String]?, hasVoice: Bool, hasTranscript: Bool) {
            let setup = try #require(LiveClient.setupMessage(output: output, voice: .kore, tools: [], resumeHandle: nil)["setup"] as? [String: Any])
            let generation = try #require(setup["generationConfig"] as? [String: Any])
            return (generation["responseModalities"] as? [String], generation["speechConfig"] != nil, setup["outputAudioTranscription"] != nil)
        }
        let json = String(data: try JSONSerialization.data(withJSONObject: LiveClient.setupMessage(output: .audio, voice: .kore, tools: [], resumeHandle: nil)), encoding: .utf8)
        #expect(json?.contains(#""voiceName":"Kore""#) == true)
        #expect(try parts(.audio) == (["AUDIO"], true, true))
        #expect(try parts(.text) == (["TEXT"], false, false))
        let events = LiveClient.parse(["serverContent": ["modelTurn": ["parts": [["text": "hi"], ["text": "hm", "thought": true]]]]])
        #expect(events.count == 1)
    }

    @Test func historyKeepsRolesAndAsksForNothing() throws {
        let message = LiveClient.historyMessage([Exchange(heard: "hi", said: "hello"), Exchange(heard: "", said: "still here")])
        let content = try #require(message["clientContent"] as? [String: Any])
        #expect(content["turnComplete"] as? Bool == false)
        #expect((content["turns"] as? [[String: Any]])?.map { $0["role"] as? String } == ["user", "model", "model"])
    }

    @Test func classifiesFailures() {
        #expect(LiveFailure.classify("Your prepayment credits are depleted. Please go to AI Studio at") == .billing)
        #expect(LiveFailure.classify("The requested combination of response modalities (TEXT) is not supported by the model.") == .modalityRefused)
        #expect(LiveFailure.classify("API key not valid. Please pass a valid API key.") == .invalidKey)
        #expect(LiveFailure.classify("You exceeded your current quota") == .billing)
        #expect(LiveFailure.classify("") == .unknown)
    }
}

@MainActor @Suite struct ToolboxTests {
    /// Every declared tool must have code behind it. Empty arguments make the ones
    /// that act fail before touching the mouse or keyboard.
    @Test func everyToolNeedingArgumentsIsHandled() async {
        let toolbox = Toolbox(overlay: Overlay())
        for function in Toolbox.functions {
            let name = function["name"] as! String
            guard let parameters = function["parameters"] as? [String: Any], parameters["required"] != nil, name != "wait" else { continue }
            do {
                _ = try await toolbox.run(ToolCall(id: "1", name: name, args: [:]))
                Issue.record("\(name) ran without its required arguments")
            } catch {
                #expect(!error.localizedDescription.contains("no tool called"), "\(name) is not handled")
            }
        }
    }

    @Test func opensOnlyWebLinks() {
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "ssh://host", "https://"] {
            #expect(throws: ActionError.self) { try Computer().openURL(bad) }
        }
    }

    @Test func findsApps() {
        #expect(Computer.findApp("Notes")?.lastPathComponent == "Notes.app")
        #expect(Computer.findApp("finder")?.lastPathComponent == "Finder.app")
        #expect(Computer.findApp("safari") != nil)
        #expect(Computer.findApp("no such app at all") == nil)
    }

    @Test func captionKeepsTheLatestWords() {
        let text = (0..<200).map { "word\($0)" }.joined(separator: " ")
        let tail = Overlay.tail(text)
        #expect(tail.hasPrefix("…word") && tail.hasSuffix("word199") && tail.count <= 281)
    }
}

@Suite struct SpeechTests {
    private func tone(_ amplitude: Double) -> Data {
        var data = Data()
        for i in 0..<1600 { withUnsafeBytes(of: Int16(sin(Double(i) * 0.2) * amplitude * 32767).littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    @Test func noticesSpeechOverSilence() {
        var detector = SpeechDetector()
        func hears(_ amplitude: Double) -> Bool { detector.hear(tone(amplitude)); return detector.isSpeech }
        for _ in 0..<20 { #expect(hears(0.001) == false) }
        _ = hears(0.2)
        #expect(hears(0.2))
        #expect(hears(0.001) == false)
    }
}

@Suite struct WakeWordTests {
    @Test func wakesOnlyWhenCalled() {
        for call in ["Hey Juno", "hey juno YouTube kholo", "Juno open Safari", "so anyway hey Juno what is this", "Arre Juno suno"] {
            #expect(WakeListener.isCall(call), "\(call)")
        }
        for other in ["Hey you know what let us order food", "Are June mein chalte hain", "I read about Juno", "play some music", "hey", ""] {
            #expect(!WakeListener.isCall(other), "\(other)")
        }
    }
}

@Suite struct MicGateTests {
    private let chunk = Data(count: 3200) // 100 ms

    @Test func sendsSoundWithItsLeadInAndStopsAfterSilence() {
        var gate = MicGate()
        for _ in 0..<50 { #expect(isNothing(&gate, sound: false)) }
        guard case .send(let first) = gate.pass(chunk, isSound: true) else { Issue.record("sound was dropped"); return }
        #expect(first.count == 5)
        // A pause inside a sentence stays open.
        for _ in 0..<15 { #expect(sends(&gate, sound: false)) }
        #expect(sends(&gate, sound: true))
        for _ in 0..<19 { #expect(sends(&gate, sound: false)) }
        let end = gate.pass(chunk, isSound: false)
        #expect(end == .endStream)
        #expect(isNothing(&gate, sound: false))
    }

    @Test func keepsAnIdleSessionAlive() {
        var gate = MicGate()
        let actions = (0..<1500).map { _ in gate.pass(chunk, isSound: false) }
        #expect(actions.filter { $0 == .keepAlive }.count == 2)
        #expect(actions.filter { $0 != .keepAlive && $0 != .nothing }.isEmpty)
    }

    private func sends(_ gate: inout MicGate, sound: Bool) -> Bool { if case .send = gate.pass(chunk, isSound: sound) { return true } else { return false } }
    private func isNothing(_ gate: inout MicGate, sound: Bool) -> Bool { gate.pass(chunk, isSound: sound) == .nothing }
}

@Suite struct LiveMachineTests {
    /// Needs Screen Recording for the app running the tests.
    @Test(.enabled(if: CGPreflightScreenCaptureAccess())) func capturesTheScreen() async throws {
        let frame = try await Screen.capture()
        let image = try #require(NSBitmapImageRep(data: frame.jpeg))
        #expect(max(image.pixelsWide, image.pixelsHigh) <= 1536)
        #expect(abs(Double(image.pixelsWide) / Double(image.pixelsHigh) - frame.bounds.width / frame.bounds.height) < 0.01)
    }

    @Test(.enabled(if: AXIsProcessTrusted())) func readsElementsOfTheFrontApp() throws {
        let app = try #require(NSWorkspace.shared.frontmostApplication)
        let start = Date()
        let found = UIElements.read(pid: app.processIdentifier, in: CGDisplayBounds(CGMainDisplayID()))
        #expect(Date().timeIntervalSince(start) < 4)
        print("elements found:", found.count)
        #expect(found.allSatisfy { (0...999).contains($0.x) && (0...999).contains($0.y) })
    }
}
