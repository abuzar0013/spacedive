import AppKit

/// Mouse, keyboard and app control. All points are global top-left points.
@MainActor
final class Computer {
    /// Stamped on every event we post, so the Esc-to-stop monitor can tell the
    /// model pressing Esc from the user pressing it.
    nonisolated static let eventTag: Int64 = 0x5D1E

    private let source = CGEventSource(stateID: .privateState)
    private var heldButton: CGMouseButton?
    private var heldKeys: [String] = []

    private var heldFlags: CGEventFlags {
        heldKeys.reduce(into: CGEventFlags()) { flags, name in
            if let modifier = Keys.modifiers[name] { flags.insert(modifier.flag) }
        }
    }

    // MARK: Mouse

    func move(to target: CGPoint) async throws {
        let start = Screen.pointer
        let distance = hypot(target.x - start.x, target.y - start.y)
        let steps = max(1, min(30, Int(distance / 25)))
        for step in 1...steps {
            try Task.checkCancellation()
            let t = CGFloat(step) / CGFloat(steps)
            let eased = t * t * (3 - 2 * t)
            let point = CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased)
            postMouse(heldButton.map(Self.dragType) ?? .mouseMoved, at: point, button: heldButton ?? .left)
            try await pause(0.012)
        }
    }

    func click(at point: CGPoint?, button: CGMouseButton = .left, count: Int = 1) async throws {
        if let point {
            try await move(to: point)
            try await pause(0.06)
        }
        let position = point ?? Screen.pointer
        for n in 1...count {
            try Task.checkCancellation()
            postMouse(Self.downType(button), at: position, button: button, clicks: n)
            // No cancellation point between down and up: never leave a button stuck.
            usleep(25_000)
            postMouse(Self.upType(button), at: position, button: button, clicks: n)
            try await pause(0.06)
        }
    }

    func mouseDown(at point: CGPoint?) async throws {
        if let point { try await move(to: point) }
        postMouse(.leftMouseDown, at: point ?? Screen.pointer, button: .left)
        heldButton = .left
    }

    func mouseUp(at point: CGPoint?) async throws {
        if let point { try await move(to: point) }
        heldButton = nil
        postMouse(.leftMouseUp, at: point ?? Screen.pointer, button: .left)
    }

    func drag(from start: CGPoint, to end: CGPoint) async throws {
        try await mouseDown(at: start)
        do {
            try await pause(0.15)
            try await move(to: end)
            try await pause(0.15)
        } catch {
            releaseAll()
            throw error
        }
        try await mouseUp(at: nil)
    }

    func scroll(at point: CGPoint?, dx: Int, dy: Int) async throws {
        if let point { try await move(to: point) }
        let steps = max(1, max(abs(dx), abs(dy)) / 60)
        var sent = (x: 0, y: 0)
        for step in 1...steps {
            try Task.checkCancellation()
            let x = dx * step / steps, y = dy * step / steps
            // Positive wheel values move the content down/right, hence the minus.
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                wheel1: Int32(-(y - sent.y)), wheel2: Int32(-(x - sent.x)), wheel3: 0)
            post(event, flags: heldFlags)
            sent = (x, y)
            try await pause(0.012)
        }
    }

    private static func downType(_ b: CGMouseButton) -> CGEventType { b == .left ? .leftMouseDown : b == .right ? .rightMouseDown : .otherMouseDown }
    private static func upType(_ b: CGMouseButton) -> CGEventType { b == .left ? .leftMouseUp : b == .right ? .rightMouseUp : .otherMouseUp }
    private static func dragType(_ b: CGMouseButton) -> CGEventType { b == .left ? .leftMouseDragged : b == .right ? .rightMouseDragged : .otherMouseDragged }

    private func postMouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clicks: Int = 1) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        if type != .mouseMoved { event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        post(event, flags: heldFlags)
    }

    // MARK: Keyboard

    func press(_ text: String, times: Int = 1) async throws {
        let combo = try Keys.parse(text)
        for _ in 0..<max(1, min(times, 50)) {
            try Task.checkCancellation()
            tap(combo)
            try await pause(0.04)
        }
    }

    private func tap(_ combo: Keys.Combo) {
        var flags = heldFlags
        for name in combo.modifiers {
            flags.insert(Keys.modifiers[name]!.flag)
            postKey(Keys.modifiers[name]!.code, down: true, flags: flags)
        }
        if let key = combo.key {
            postKey(Keys.codes[key]!, down: true, flags: flags)
            usleep(15_000)
            postKey(Keys.codes[key]!, down: false, flags: flags)
        }
        for name in combo.modifiers.reversed() {
            flags.remove(Keys.modifiers[name]!.flag)
            postKey(Keys.modifiers[name]!.code, down: false, flags: flags.union(heldFlags))
        }
    }

    func keyDown(_ text: String) throws {
        let combo = try Keys.parse(text)
        for name in combo.modifiers + [combo.key].compactMap({ $0 }) where !heldKeys.contains(name) {
            heldKeys.append(name)
            postKey(Self.code(name), down: true, flags: heldFlags)
        }
    }

    func keyUp(_ text: String) throws {
        let combo = try Keys.parse(text)
        for name in combo.modifiers + [combo.key].compactMap({ $0 }) {
            heldKeys.removeAll { $0 == name }
            postKey(Self.code(name), down: false, flags: heldFlags)
        }
    }

    private static func code(_ name: String) -> CGKeyCode { Keys.modifiers[name]?.code ?? Keys.codes[name]! }

    func type(_ text: String) async throws {
        // Typed line breaks would submit chat boxes and search fields halfway
        // through, so multi-line text goes in as one paste.
        if text.contains(where: \.isNewline) { return try await paste(text) }
        for character in text {
            try Task.checkCancellation()
            // One real key press per character: apps that read keys rather than text,
            // like Calculator, only see the first character of anything longer.
            let stroke = Keys.stroke(for: character)
            let units = Array(String(character).utf16)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: stroke?.code ?? 0, keyDown: down)
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(event, flags: stroke?.shift == true ? .maskShift : [])
            }
            try await pause(0.012)
        }
    }

    private func paste(_ text: String) async throws {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Asks clipboard managers not to record it.
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.writeObjects([item])
        let ours = board.changeCount
        tap(Keys.Combo(modifiers: ["cmd"], key: "v"))

        // Give the app time to read it, then put the user's clipboard back,
        // even if this action is cancelled meanwhile.
        try? await pause(0.6)
        guard board.changeCount == ours else { return }
        board.clearContents()
        board.writeObjects(saved.map { entries in
            let restored = NSPasteboardItem()
            for (type, data) in entries { restored.setData(data, forType: type) }
            return restored
        })
        try Task.checkCancellation()
    }

    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        post(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down), flags: flags)
    }

    private func post(_ event: CGEvent?, flags: CGEventFlags) {
        event?.flags = flags
        event?.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event?.post(tap: .cghidEventTap)
    }

    /// Lets go of anything still held, so a stopped task can't leave Cmd or the mouse stuck.
    func releaseAll() {
        if let button = heldButton {
            heldButton = nil
            postMouse(Self.upType(button), at: Screen.pointer, button: button)
        }
        while let name = heldKeys.popLast() { postKey(Self.code(name), down: false, flags: heldFlags) }
    }

    // MARK: Apps and links

    func openURL(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false
        else { throw ActionError("Only http and https links can be opened") }
        guard NSWorkspace.shared.open(url) else { throw ActionError("Couldn't open \(full)") }
        return "Opened \(full) in the default browser"
    }

    func openApp(_ name: String) async throws -> String {
        guard let url = Self.findApp(name) else { throw ActionError("No app called \"\(name)\" is installed") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        return "Opened \(url.deletingPathExtension().lastPathComponent)"
    }

    /// Exact name first, then the shortest installed name containing it ("chrome" finds Google Chrome).
    static func findApp(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                       "/System/Library/CoreServices", "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
                       NSHomeDirectory() + "/Applications"]
        let apps = folders.flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.pathExtension == "app" }
        func title(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        return apps.first { title($0) == wanted }
            ?? apps.filter { title($0).contains(wanted) }.min { title($0).count < title($1).count }
    }

    func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
