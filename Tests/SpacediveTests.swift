import AppKit
import Testing
@testable import Spacedive

@Suite struct KeysTests {
    @Test func parsesCombos() throws {
        #expect(try Keys.parse("cmd+shift+t") == .init(modifiers: ["cmd", "shift"], key: "t"))
        #expect(try Keys.parse("Enter") == .init(key: "enter"))
        #expect(try Keys.parse("Page Down") == .init(key: "pagedown"))
        #expect(try Keys.parse("cmd++") == .init(modifiers: ["cmd", "shift"], key: "="))
        #expect(try Keys.parse("cmd+plus") == .init(modifiers: ["cmd", "shift"], key: "="))
        #expect(try Keys.parse("shift") == .init(modifiers: ["shift"]))
        #expect(throws: ActionError.self) { try Keys.parse("hyper+q") }
        #expect(throws: ActionError.self) { try Keys.parse("a+b") }
        #expect(throws: ActionError.self) { try Keys.parse("") }
    }
}

@Suite struct KeyNameTests {
    /// Or "key_up command" would leave a key held that "key_down cmd" pressed.
    @Test func everyKeyHasOneName() throws {
        for (one, other) in [("command", "cmd"), ("control+c", "ctrl+c"), ("alt+tab", "option+tab"), ("return", "enter"), ("delete", "backspace"),
                             ("esc", "escape"), ("space bar", "space"), ("arrow_up", "up"), ("cmd+minus", "cmd+-")] {
            #expect(try Keys.parse(one) == Keys.parse(other), "\(one)")
        }
        #expect(Set(Keys.codes.values).count == Keys.codes.count)
        #expect(Keys.stroke(for: " ")?.code == 49)
    }
}

/// Without these flags macOS ignores Ctrl+arrow and F11, and there is no way out of a full screen app.
@Suite struct SystemShortcutTests {
    @Test func arrowsAndFunctionKeysCarryWhatAKeyboardSends() {
        for key in ["left", "right", "up", "down"] {
            #expect(Keys.hardwareFlags(for: Keys.codes[key]!) == [.maskSecondaryFn, .maskNumericPad], "\(key)")
        }
        for key in (1...12).map({ "f\($0)" }) + ["home", "end", "pageup", "pagedown", "forwarddelete"] {
            #expect(Keys.hardwareFlags(for: Keys.codes[key]!) == .maskSecondaryFn, "\(key)")
        }
        for key in ["a", " ", "enter", "backspace", "escape", "tab", "1"] {
            #expect(Keys.hardwareFlags(for: Keys.codes[key]!).isEmpty, "\(key)")
        }
    }
}

@Suite struct TakeoverTests {
    private func moves(x: Double, y: Double, _ now: Double, _ mouse: inout Takeover) -> Bool { mouse.moved(x: x, y: y, at: now) }

    @Test func reachingForTheMouseCountsAndANudgeDoesNot() {
        var nudge = Takeover()
        nudge.taskStarted(at: 10)
        #expect(moves(x: 6, y: 3, 11, &nudge) == false)
        #expect(moves(x: 6, y: 3, 11.05, &nudge) == false)
        // Jitter back and forth never adds up.
        for i in 0..<500 { #expect(moves(x: i % 2 == 0 ? 3 : -3, y: 0, 12 + Double(i) * 0.01, &nudge) == false) }

        var reach = Takeover()
        reach.taskStarted(at: 10)
        let took = (0..<10).map { reach.moved(x: 10, y: 0, at: 11 + Double($0) * 0.02) }
        #expect(took == [false, false, false, true, true, true, true, true, true, true])
    }

    @Test func movingWhileAskingIsNotTakingOver() {
        var mouse = Takeover()
        _ = mouse.moved(x: 30, y: 0, at: 9.9)
        mouse.taskStarted(at: 10)
        for i in 0..<45 { #expect(moves(x: 10, y: 0, 10 + Double(i) * 0.02, &mouse) == false) }
        // Still going a second later: they mean it.
        let took = (0..<10).map { mouse.moved(x: 10, y: 0, at: 11.01 + Double($0) * 0.02) }
        #expect(took.contains(true))
    }

    @Test func explainingLeavesTheMouseToTheUser() {
        func possible(hands: Bool = true, working: Bool = false, talking: Bool = false) -> Bool {
            Takeover.isPossible(usedHands: hands, isWorking: working, isTalking: talking)
        }
        #expect(possible(working: true))
        #expect(possible()) // thinking about the next step
        #expect(possible(working: true, talking: true))
        #expect(!possible(talking: true)) // the spoken answer at the end
        #expect(!possible(hands: false, working: true)) // "where is the export button?"
    }
}

@Suite struct HaltTests {
    @Test func aLateTranscriptDoesNotRestartAStoppedTask() {
        var halt = Halt()
        halt.stop(.escape, calls: ["1", "2"], at: 10)
        halt.heardWords(at: 10.8) // the end of the request, transcribed late
        #expect(halt.reason == .escape)
        #expect(halt.reason(for: "3") == .escape)
    }

    @Test func aNewRequestEndsTheStopButNotForTheOldCalls() {
        var halt = Halt()
        halt.stop(.mouse, calls: ["1", "2"], at: 10)
        halt.userIsSpeaking()
        halt.heardWords(at: 11)
        #expect(halt.reason == nil)
        #expect(halt.reason(for: "1") == .mouse)
        #expect(halt.reason(for: "2") == .mouse)
        #expect(halt.reason(for: "3") == nil)
        halt.answered(["1"])
        #expect(halt.reason(for: "1") == nil)

        // Too quiet for the mic's speech detector, but long after the stop.
        halt.stop(.escape, calls: [], at: 20)
        halt.heardWords(at: 24)
        #expect(halt.reason == nil)
    }

    @Test func onlyEscCutsOffTheVoice() {
        #expect(Halt.Reason.escape.silences)
        #expect(!Halt.Reason.mouse.silences)
        #expect(!Halt.Reason.typing.silences)
    }

    @Test func speechBeforeTheStopDoesNotCount() {
        var halt = Halt()
        halt.userIsSpeaking()
        halt.stop(.escape, calls: [], at: 10)
        halt.heardWords(at: 10.5)
        #expect(halt.reason == .escape)
    }
}

@Suite struct SettlingTests {
    private func picture(_ shade: UInt8) -> [UInt8] { Array(repeating: shade, count: 48 * 30) }

    /// When waiting ends, for what a glimpse every 50 ms would show.
    private func end(quiet: Double = 0.25, limit: Double = 0.7, _ screen: (Double) -> UInt8) -> Double {
        var settling = Settling(quiet: quiet, limit: limit, before: picture(0))
        for step in 1...100 {
            let time = Double(step) * 0.05
            if settling.isDone(picture(screen(time)), at: time) { return time }
        }
        return .infinity
    }

    @Test func waitsOnlyAsLongAsTheScreenNeeds() {
        #expect(abs(end { $0 < 0.1 ? 0 : 100 } - 0.35) < 0.06) // reacts at once
        #expect(abs(end { _ in 0 } - 0.7) < 0.01)                // nothing happens: the old fixed wait
        #expect(abs(end { UInt8($0 * 1000 / 5) } - 0.7) < 0.01)  // never stops moving
        #expect(abs(end { $0 < 0.1 ? 0 : $0 < 0.3 ? 100 : 200 } - 0.55) < 0.06) // a second change starts over
    }

    @MainActor @Test func returnGetsTimeToLoadAPage() {
        func wait(_ name: String, _ args: [String: Any] = [:]) -> (quiet: Double, limit: Double) { Toolbox.settling(after: ToolCall(id: "1", name: name, args: args)) }
        let typed = wait("type", ["text": "lo-fi", "press_enter": true])
        #expect(typed == wait("press_key", ["key": "Return"]) && typed == wait("hotkey", ["keys": "cmd+enter"]))
        #expect(wait("type", ["text": "lo-fi"]) == (0.2, 0.7))
        #expect(wait("press_key", ["key": "tab"]) == (0.2, 0.7))
        // The suggestions close at once and the page follows half a second later.
        #expect(end(quiet: typed.quiet, limit: typed.limit) { $0 < 0.1 ? 0 : $0 < 0.45 ? 100 : 200 } > 0.8)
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
        let found = Frame(bounds: .zero, image: cgImage).readText()
        let button = try #require(found.first { $0.label.contains("Submit") })
        #expect((750...850).contains(button.x) && (800...870).contains(button.y))
    }

    /// Corners are where rounding and clamping go wrong.
    @Test func reachesEveryCornerAndEdge() {
        for bounds in [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: -1920, y: 200, width: 1920, height: 1080), CGRect(x: 1440, y: -300, width: 2560, height: 1440)] {
            for dx in [0, 1, 12, bounds.width / 2, bounds.width - 12, bounds.width - 1] {
                for dy in [0, 1, 12, bounds.height / 2, bounds.height - 12, bounds.height - 1] {
                    let real = CGPoint(x: bounds.minX + dx, y: bounds.minY + dy)
                    let seen = Screen.toNormalized(real, in: bounds)
                    let back = Screen.toScreen(x: Double(seen.x), y: Double(seen.y), in: bounds)
                    #expect(abs(back.x - real.x) <= 2 && abs(back.y - real.y) <= 2, "\(real) came back as \(back)")
                    #expect(bounds.contains(back))
                }
            }
            // The model sometimes counts to 1000.
            #expect(Screen.toScreen(x: 1000, y: 1000, in: bounds) == CGPoint(x: bounds.maxX - 1, y: bounds.maxY - 1))
        }
    }

    @Test func staysOutOfHotCornersOnly() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        func moved(_ x: CGFloat, _ y: CGFloat) -> CGPoint { Screen.avoidingHotCorner(CGPoint(x: x, y: y), in: bounds) }
        #expect(moved(0, 0) == CGPoint(x: 5, y: 5) && moved(1439, 899) == CGPoint(x: 1434, y: 894))
        #expect(moved(1439, 0) == CGPoint(x: 1434, y: 5) && moved(2, 899) == CGPoint(x: 5, y: 894))
        // Edges, where a hidden Dock or menu bar waits, and anything else stay as they are.
        for (x, y) in [(720, 0), (720, 899), (0, 450), (1439, 450), (14, 14), (1426, 886), (700, 300)] as [(CGFloat, CGFloat)] { #expect(moved(x, y) == CGPoint(x: x, y: y)) }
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

    @Test func thePointerKeepsUpWhenFramesAreDropped() {
        /// What is left of the distance after a tenth of a second, at a given frame rate.
        func left(fps: Double) -> Double { (0..<Int(fps / 10)).reduce(1.0) { rest, _ in rest * (1 - Overlay.catchUp(after: 1 / fps)) } }
        #expect(left(fps: 60) < 0.03)
        #expect(abs(left(fps: 60) - left(fps: 20)) < 0.01)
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
        for call in ["Hey Juno", "hey juno YouTube kholo", "Juno open Safari", "so anyway hey Juno what is this", "Arre Juno suno", "Hey Juneau"] {
            #expect(WakeListener.wordsAfterCall(in: call) != nil, "\(call)")
        }
        for other in ["Hey you know what let us order food", "Are June mein chalte hain", "I read about Juno", "play some music", "hey", "", "Juneau is in Alaska", "Hi John", "Do you know", "Hey Juna", "Hey Junaid kal milte hain"] {
            #expect(WakeListener.wordsAfterCall(in: other) == nil, "\(other)")
        }
    }

    /// The name alone gets a plain "Yes?", a request goes to Gemini as it was spoken.
    @Test func tellsACallFromARequest() {
        for only in ["Hey Juno", "hey juno hey juno", "Juno"] { #expect(WakeListener.wordsAfterCall(in: only) == [], "\(only)") }
        #expect(WakeListener.wordsAfterCall(in: "Hey Juno YouTube kholo") == ["youtube", "kholo"])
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
        let image = try #require(NSBitmapImageRep(data: frame.jpeg()))
        #expect(max(image.pixelsWide, image.pixelsHigh) <= 1536)
        #expect(abs(Double(image.pixelsWide) / Double(image.pixelsHigh) - frame.bounds.width / frame.bounds.height) < 0.01)
    }

    /// One comes before every action, so it has to be quick.
    @Test(.enabled(if: CGPreflightScreenCaptureAccess())) func glimpsesAreCheap() async throws {
        let first = try #require(await Screen.glimpse())
        #expect(first.count == 48 * 30)
        let start = Date()
        _ = await Screen.glimpse()
        #expect(Date().timeIntervalSince(start) < 0.5)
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
