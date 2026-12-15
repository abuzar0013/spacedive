import AppKit
import ApplicationServices

/// Something on screen with its exact center, on the model's 0-999 scale.
struct ScreenElement: Sendable, Equatable {
    let role: String
    let label: String
    let x: Int
    let y: Int

    /// Compact, because up to a hundred of these go out after every action.
    var line: String { "\(role) \"\(label)\" @\(x),\(y)" }
}

/// Reads the front app's controls through Accessibility, with exact positions. The model
/// can tell what a screenshot in a tool result shows, but not where things are in it.
enum UIElements {
    private static let maxElements = 100
    private static let timeBudget: TimeInterval = 1.5
    private static let interesting: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXComboBox", "AXMenuItem", "AXMenuBarItem", "AXTab", "AXSlider", "AXDisclosureTriangle", "AXSearchField",
        "AXRow", "AXCell", "AXImage", "AXStaticText",
    ]
    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXSelectedAttribute,
    ] as [String]

    /// Blocking; call off the main thread.
    static func read(pid: pid_t, in bounds: CGRect) -> [ScreenElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        // Electron apps only build their accessibility tree when asked.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var focusedRef: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focusedRef)
        let focused = focusedRef.map { $0 as! AXUIElement }

        let deadline = Date().addingTimeInterval(timeBudget)
        var queue = [app]
        var next = 0
        var found: [ScreenElement] = []
        while next < queue.count, found.count < maxElements, Date() < deadline {
            let element = queue[next]
            next += 1
            let node = Node(element)
            if node.role == "AXWindow", let focused, !CFEqual(element, focused) { continue }
            if interesting.contains(node.role), let label = node.label, let frame = node.frame,
               frame.width > 2, frame.height > 2, bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                let center = Screen.toNormalized(CGPoint(x: frame.midX, y: frame.midY), in: bounds)
                // A button's own caption is usually listed again as text inside it.
                if !found.contains(where: { $0.label == label && abs($0.x - center.x) < 12 && abs($0.y - center.y) < 12 }) {
                    found.append(ScreenElement(role: String(node.role.dropFirst(2)), label: label, x: center.x, y: center.y))
                }
            }
            // A closed menu still lists its items; only open ones are on screen.
            if node.role == "AXMenuBarItem", !node.selected { continue }
            queue += node.children
        }
        return found
    }

    /// What is in front and where the keyboard goes: facts the model can check itself against.
    struct Focus: Sendable {
        var window: String?
        var field: String?
        /// Whether the focused field contains the given text; nil when it can't be read.
        var containsText: Bool?
    }

    /// Blocking; call off the main thread.
    static func focus(pid: pid_t, lookingFor text: String? = nil) -> Focus {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var focus = Focus()
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success, let window = ref {
            focus.window = Node(window as! AXUIElement).label
        }
        ref = nil
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref) == .success, let element = ref {
            let node = Node(element as! AXUIElement)
            focus.field = [String(node.role.dropFirst(2)), node.label].compactMap { $0 }.joined(separator: ": ")
            if let text, !node.isSecure, let value = node.value {
                func plain(_ s: String) -> String { s.components(separatedBy: .whitespacesAndNewlines).joined().lowercased() }
                focus.containsText = plain(value).contains(plain(text))
            }
        }
        return focus
    }

    private struct Node {
        var role = ""
        var label: String?
        var frame: CGRect?
        var children: [AXUIElement] = []
        var selected = false
        var isSecure = false
        var value: String?

        init(_ element: AXUIElement) {
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(), &raw) == .success,
                  let values = raw as? [AnyObject], values.count == attributes.count else { return }
            role = values[0] as? String ?? ""
            selected = values[9] as? Bool ?? false
            isSecure = (values[1] as? String) == "AXSecureTextField"
            value = values[5] as? String
            children = (values[8] as? [AnyObject] ?? []).filter { CFGetTypeID($0) == AXUIElementGetTypeID() }.map { $0 as! AXUIElement }

            var texts = [values[2], values[3], values[4]].compactMap { $0 as? String }
            // Field contents can be private; only plain on-screen text is read back.
            if role == "AXStaticText", let text = value { texts.insert(text, at: 0) }
            if let text = texts.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
                label = String(text.prefix(60))
            } else if role.hasPrefix("AXText") || role == "AXComboBox" {
                label = isSecure ? "password field" : "unlabeled field"
            }

            var origin = CGPoint.zero, size = CGSize.zero
            if CFGetTypeID(values[6]) == AXValueGetTypeID(), CFGetTypeID(values[7]) == AXValueGetTypeID(),
               AXValueGetValue(values[6] as! AXValue, .cgPoint, &origin), AXValueGetValue(values[7] as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: origin, size: size)
            }
        }
    }
}
