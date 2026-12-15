import AppKit
import ApplicationServices

/// What Gemini can do on this Mac: the declarations it sees, and the code behind them.
@MainActor
final class Toolbox {
    let computer = Computer()
    private let overlay: Overlay
    /// Display area of the screenshot the model is looking at; its coordinates refer to this.
    var bounds = CGDisplayBounds(CGMainDisplayID())

    init(overlay: Overlay) { self.overlay = overlay }

    // MARK: Declarations

    private static func number(_ text: String) -> [String: Any] { ["type": "NUMBER", "description": text] }
    private static func string(_ text: String) -> [String: Any] { ["type": "STRING", "description": text] }
    private static func flag(_ text: String) -> [String: Any] { ["type": "BOOLEAN", "description": text] }
    private static let x: [String: Any] = ["type": "NUMBER"]
    private static let y = x

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        // BLOCKING: each step depends on seeing the result of the one before.
        var declaration: [String: Any] = ["name": name, "description": description, "behavior": "BLOCKING"]
        if !properties.isEmpty {
            var schema: [String: Any] = ["type": "OBJECT", "properties": properties]
            if !required.isEmpty { schema["required"] = required }
            declaration["parameters"] = schema
        }
        return declaration
    }

    /// Handled by the agent, which owns the connection.
    static let endCall = "end_call"

    /// Sent along with the prompt on every turn and tool step, hence the short wording.
    static let functions: [[String: Any]] = [
        tool("click", "Left click.", ["x": x, "y": y], required: ["x", "y"]),
        tool("double_click", "Double click. Use to open files in Finder or select a word.", ["x": x, "y": y], required: ["x", "y"]),
        tool("triple_click", "Triple click. Use to select a line or paragraph.", ["x": x, "y": y], required: ["x", "y"]),
        tool("right_click", "Right click. Use for context menus.", ["x": x, "y": y], required: ["x", "y"]),
        tool("middle_click", "Middle click. Use to open a link in a new tab.", ["x": x, "y": y], required: ["x", "y"]),
        tool("move", "Move the pointer. Use to reveal hover controls.", ["x": x, "y": y], required: ["x", "y"]),
        tool("mouse_down", "Press and hold the left button.", ["x": x, "y": y]),
        tool("mouse_up", "Release the left button.", ["x": x, "y": y]),
        tool("drag_and_drop", "Drag from x, y to the destination.", [
            "x": x, "y": y, "destination_x": x, "destination_y": y,
        ], required: ["x", "y", "destination_x", "destination_y"]),
        tool("scroll", "Scroll the area under x, y.", [
            "x": x, "y": y,
            "direction": ["type": "STRING", "enum": ["up", "down", "left", "right"]] as [String: Any],
            "amount": number("Points, default 500, about half a screen"),
        ], required: ["direction"]),
        tool("type", "Type text into the focused field. With x and y it clicks there first.", [
            "text": string("Exactly the text to type"), "x": x, "y": y,
            "clear_first": flag("Replace what the field contains"),
            "press_enter": flag("Press Return after. Submits forms and sends messages."),
        ], required: ["text"]),
        tool("press_key", "Press one key: enter, tab, escape, backspace, arrows, f5...", [
            "key": string("Key name"), "times": number("Default 1"),
        ], required: ["key"]),
        tool("hotkey", "Press a macOS shortcut.", ["keys": string("Like cmd+c or cmd+shift+t")], required: ["keys"]),
        tool("key_down", "Hold a key until key_up. Use for shift-clicking several items.", ["key": string("Key name")], required: ["key"]),
        tool("key_up", "Release a held key.", ["key": string("Key name")], required: ["key"]),
        tool("wait", "Wait. Use when the screen is still loading.", ["seconds": number("0.5 to 10")], required: ["seconds"]),
        tool("take_screenshot", "Look again without acting. Use when the screen may have changed by itself.", [
            "display": number("Number of the display to switch to, from 1"),
        ]),
        tool("open_app", "Open a Mac app or bring it to the front.", ["name": string("App name")], required: ["name"]),
        tool("navigate", "Open a web address in the default browser.", ["url": string("http or https address")], required: ["url"]),
        tool("go_back", "Back, in a browser or Finder."),
        tool("go_forward", "Forward, in a browser or Finder."),
        tool("highlight", "Draw a box on screen without clicking. Use when the user asks where something is or how to do it themselves.", [
            "x": number("Center"), "y": number("Center"), "width": x, "height": y, "label": string("A few words"),
        ], required: ["x", "y"]),
        tool(endCall, "Hang up this call. Use when the user says goodbye or asks you to disconnect or stop listening."),
    ]

    static let declarations: [[String: Any]] = [["googleSearch": [String: Any]()], ["functionDeclarations": functions]]

    // MARK: Execution

    /// Runs one call. Throws with a message meant for the model to read.
    func run(_ call: ToolCall) async throws -> [String: Any] {
        guard AXIsProcessTrusted() else {
            throw ActionError("Spacedive lacks the Accessibility permission. Ask the user to turn it on in System Settings > Privacy & Security > Accessibility.")
        }
        overlay.hideHighlight()
        let args = call.args
        switch call.name {
        case "click": try await computer.click(at: try point(args))
        case "double_click": try await computer.click(at: try point(args), count: 2)
        case "triple_click": try await computer.click(at: try point(args), count: 3)
        case "right_click": try await computer.click(at: try point(args), button: .right)
        case "middle_click": try await computer.click(at: try point(args), button: .center)
        case "move": try await computer.move(to: try point(args))
        case "mouse_down": try await computer.mouseDown(at: optionalPoint(args))
        case "mouse_up": try await computer.mouseUp(at: optionalPoint(args))
        case "drag_and_drop":
            try await computer.drag(from: try point(args), to: try point(args, "destination_x", "destination_y"))
        case "scroll": try await scroll(args)
        case "type": try await type(args)
        case "press_key": try await computer.press(try text(args, "key"), times: Int(clamped: number(args, "times") ?? 1))
        case "hotkey": try await computer.press(try text(args, "keys"))
        case "key_down": try computer.keyDown(try text(args, "key"))
        case "key_up": try computer.keyUp(try text(args, "key"))
        case "wait": try await computer.pause(min(max(number(args, "seconds") ?? 1, 0.5), 10))
        case "take_screenshot": return try switchDisplay(number(args, "display"))
        case "open_app": return ["result": try await computer.openApp(try text(args, "name"))]
        case "navigate": return ["result": try computer.openURL(try text(args, "url"))]
        case "go_back": try await computer.press("cmd+[")
        case "go_forward": try await computer.press("cmd+]")
        case "highlight": try highlight(args)
        default: throw ActionError("There is no tool called \(call.name)")
        }
        return ["result": "done"]
    }

    /// What the screen shows after a call, in words: the front app and window, the focused
    /// field, whether typed text landed there, and the controls with their exact positions.
    func screenFacts(after call: ToolCall, frame: Frame) async -> [String: Any] {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return [:] }
        let pid = app.processIdentifier
        // After Return the field has usually been cleared or left, so there is nothing to check.
        let typed = call.name == "type" && call.args["press_enter"] as? Bool != true ? call.args["text"] as? String : nil
        let (focus, elements) = await Task.detached {
            var elements = UIElements.read(pid: pid, in: frame.bounds)
            if elements.filter({ $0.role != "MenuBarItem" }).count < 8 { elements += frame.readText() }
            return (UIElements.focus(pid: pid, lookingFor: typed), elements)
        }.value
        var facts: [String: Any] = ["app": app.localizedName ?? "unknown", "focused": focus.field ?? "nothing",
                                    "elements": elements.map(\.line)]
        if let window = focus.window { facts["window"] = window }
        if let found = focus.containsText { facts["typed_text_is_in_focused_field"] = found }
        return facts
    }

    /// How long the screen usually needs before a screenshot shows the result.
    static func settleTime(after name: String) -> Double {
        switch name {
        case "open_app", "navigate": return 1.8
        case "go_back", "go_forward": return 1.2
        case "click", "double_click", "press_key", "hotkey", "type": return 0.7
        case "wait", "take_screenshot", "highlight": return 0
        default: return 0.35
        }
    }

    private func scroll(_ args: [String: Any]) async throws {
        let amount = Int(clamped: min(max(number(args, "amount") ?? 500, 20), 5000))
        let (dx, dy): (Int, Int)
        switch try text(args, "direction") {
        case "up": (dx, dy) = (0, -amount)
        case "down": (dx, dy) = (0, amount)
        case "left": (dx, dy) = (-amount, 0)
        case "right": (dx, dy) = (amount, 0)
        case let other: throw ActionError("Unknown direction \(other)")
        }
        try await computer.scroll(at: optionalPoint(args), dx: dx, dy: dy)
    }

    private func type(_ args: [String: Any]) async throws {
        let value = try text(args, "text")
        if let target = optionalPoint(args) {
            try await computer.click(at: target)
            try await computer.pause(0.2)
        }
        if args["clear_first"] as? Bool == true {
            try await computer.press("cmd+a")
            try await computer.press("backspace")
        }
        try await computer.type(value)
        if args["press_enter"] as? Bool == true {
            try await computer.pause(0.15)
            try await computer.press("enter")
        }
    }

    /// Screenshots follow the pointer, so switching display means moving it there.
    private func switchDisplay(_ number: Double?) throws -> [String: Any] {
        let displays = Screen.displays()
        if let number {
            let index = Int(clamped: number)
            guard displays.indices.contains(index - 1) else { throw ActionError("There are \(displays.count) displays, numbered from 1") }
            let area = CGDisplayBounds(displays[index - 1])
            CGWarpMouseCursorPosition(CGPoint(x: area.midX, y: area.midY))
        }
        let current = (displays.firstIndex(of: Screen.displayUnderPointer()) ?? 0) + 1
        return ["result": "done", "display": current, "display_count": displays.count]
    }

    private func highlight(_ args: [String: Any]) throws {
        let center = try point(args)
        let width = max(44, CGFloat(number(args, "width") ?? 0) / Screen.normalizedMax * bounds.width)
        let height = max(32, CGFloat(number(args, "height") ?? 0) / Screen.normalizedMax * bounds.height)
        overlay.highlight(CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height),
                          label: args["label"] as? String)
    }

    // MARK: Arguments

    private func number(_ args: [String: Any], _ name: String) -> Double? {
        let value = args[name] as? Double ?? (args[name] as? String).flatMap(Double.init)
        return value?.isFinite == true ? value : nil
    }

    private func text(_ args: [String: Any], _ name: String) throws -> String {
        guard let value = args[name] as? String, !value.isEmpty else { throw ActionError("Missing \(name)") }
        return value
    }

    private func optionalPoint(_ args: [String: Any]) -> CGPoint? { try? point(args) }

    private func point(_ args: [String: Any], _ xName: String = "x", _ yName: String = "y") throws -> CGPoint {
        guard let x = number(args, xName), let y = number(args, yName) else { throw ActionError("Missing \(xName) or \(yName)") }
        return Screen.toScreen(x: x, y: y, in: bounds)
    }
}

extension Int {
    /// Model-supplied numbers can be anything; a plain Int(_:) traps when out of range.
    init(clamped value: Double) { self = Int(Swift.min(Swift.max(value, -1_000_000), 1_000_000)) }
}
