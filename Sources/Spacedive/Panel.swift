import AppKit
import SwiftUI

/// Liquid Glass on macOS 26, the classic blurred material before that.
/// Looked up by name because the app still builds with older SDKs.
struct Glass: NSViewRepresentable {
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSView {
        if let type = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            let glass = type.init(frame: .zero)
            glass.setValue(cornerRadius, forKey: "cornerRadius")
            return glass
        }
        let blur = NSVisualEffectView()
        blur.material = .popover
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = cornerRadius
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        return blur
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// The panel that drops down from the menu bar icon.
@MainActor
final class MenuPanel {
    private final class Window: NSPanel {
        var onClose: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { onClose?() }
    }

    /// Room around the panel for its shadow.
    private static let margin: CGFloat = 24

    private var window: Window?
    private var outsideClicks: Any?
    var isOpen: Bool { window != nil }

    func open<V: View>(_ view: V, below button: NSStatusBarButton) {
        close()
        guard let anchor = button.window?.frame, let screen = button.window?.screen ?? NSScreen.main else { return }
        // Taller than the content and see-through below it, so the content can grow and
        // shrink without moving the window. Clicks on the empty part go to what is behind.
        let host = NSHostingView(rootView: view.fixedSize().padding(Self.margin).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        // Measure before switching sizing off; after that the fitting size is zero.
        let width = host.fittingSize.width, visible = screen.visibleFrame
        host.sizingOptions = []
        let x = min(max(anchor.midX - width / 2, visible.minX + 8 - Self.margin), visible.maxX - width - 8 + Self.margin)
        // With a hidden menu bar, as in full screen, the icon reports a place off screen.
        let top = anchor.minY > visible.midY ? min(anchor.minY, screen.frame.maxY) : visible.maxY
        let height = min(640, top - visible.minY)
        let window = Window(contentRect: CGRect(x: x, y: top - height - 6 + Self.margin, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false // would outline the whole window; the panel draws its own
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.onClose = { [weak self] in self?.close() }
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        window.animator().alphaValue = 1
        self.window = window
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func close() {
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        window?.orderOut(nil)
        window = nil
    }
}

/// The system switch turns gray whenever another app is in front, which for a menu bar
/// panel is always.
private struct PanelSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? AnyShapeStyle(Brand.blue) : AnyShapeStyle(.primary.opacity(0.18)))
                .frame(width: 38, height: 22)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).shadow(color: .black.opacity(0.25), radius: 1.5, y: 1).padding(2)
                }
                .animation(.spring(duration: 0.22), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

struct PanelView: View {
    private static let drawerTime = 0.22
    private static let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)

    @ObservedObject var agent: Agent
    let changeKey: () -> Void
    let fixPermissions: () -> Void
    let connect: () -> Void
    let type: () -> Void

    @State private var speaks = Settings.voiceOutput
    @State private var voice = Settings.voice
    @State private var showsVoices = false
    @State private var wakeWord = Settings.wakeWord
    private let wakeDenied = WakeListener.isDenied
    private let missingPermissions = Permissions.missingCount
    private let hasKey = Settings.apiKey != nil

    var body: some View {
        VStack(spacing: 10) {
            header
            card {
                row("bubble.left.fill", "Replies", nil, tint: Brand.blue, on: true) { replyPicker }
                if speaks { voiceDrawer }
                divider
                row("waveform", "“Hey \(WakeListener.name)”", wakeDetail, tint: .green, on: wakeWord && !wakeDenied) {
                    Toggle("Wake word", isOn: $wakeWord)
                }
                .geometryGroup() // moves as one piece while the drawer opens
            }
            card {
                link("key.fill", "Gemini API key", hasKey ? "Change" : "Add", tint: Brand.violet, warn: !hasKey, action: changeKey)
                if missingPermissions > 0 {
                    divider
                    link("lock.shield.fill", "Permissions", "\(missingPermissions) missing", tint: .red, warn: true, action: fixPermissions)
                }
            }
            footer
        }
        .toggleStyle(PanelSwitch())
        .controlSize(.small)
        .labelsHidden()
        .padding(12)
        .frame(width: 304)
        .background(Glass(cornerRadius: 24))
        .background {
            // Only the part outside the panel, or it would show through the glass.
            Self.shape.fill(.black)
                .shadow(color: .black.opacity(0.28), radius: 11, y: 5)
                .mask(Rectangle().padding(-40).overlay(Self.shape.blendMode(.destinationOut)).compositingGroup())
        }
        .onChange(of: speaks) { Settings.voiceOutput = speaks; agent.voiceOutputChanged() }
        .onChange(of: voice) { Settings.voice = voice; agent.voiceChanged() }
        .onChange(of: wakeWord) {
            Settings.wakeWord = wakeWord
            if wakeWord, wakeDenied { Permissions.openSettings("Privacy_SpeechRecognition") }
            agent.wakeWordChanged()
        }
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text("Spacedive").font(.system(size: 15, weight: .semibold))
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Circle().fill(status.color).frame(width: 7, height: 7)
                    Text(status.text).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            callButton
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var status: (text: String, color: Color) {
        if !hasKey { return ("Add your Gemini key", .orange) }
        switch agent.phase {
        case .off: return (missingPermissions > 0 ? "Needs permissions" : "Disconnected", .orange)
        case .disconnected: return (wakeWord && !wakeDenied ? "Say “Hey \(WakeListener.name)”" : "Disconnected", .gray)
        case .connecting: return ("Connecting…", .orange)
        case .ready: return (agent.quiet ? "Connected, mic off" : "Connected", .green)
        case .failed(let message): return (message, .red)
        }
    }

    private var callButton: some View {
        let onCall = agent.phase == .ready || agent.phase == .connecting
        return Button { onCall ? agent.hangUp() : connect() } label: {
            Text(onCall ? "Disconnect" : "Connect")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(onCall ? Color.red : .white)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Capsule().fill(onCall ? AnyShapeStyle(.primary.opacity(0.08)) : AnyShapeStyle(Brand.blue)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var wakeDetail: String {
        wakeWord && wakeDenied ? "Allow Speech Recognition" : "Keeps the mic on"
    }

    // MARK: Replies

    /// Both choices are named, so nobody has to guess what "off" means.
    private var replyPicker: some View {
        HStack(spacing: 0) {
            segment("Voice", value: true)
            segment("Text", value: false)
        }
        .padding(2)
        .background(Capsule().fill(.primary.opacity(0.09)))
    }

    private func segment(_ title: String, value: Bool) -> some View {
        let selected = speaks == value
        return Button { withAnimation(.easeOut(duration: Self.drawerTime)) { speaks = value } } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? .white : .secondary)
                .frame(width: 50, height: 22)
                .background(Capsule().fill(selected ? AnyShapeStyle(Brand.blue) : AnyShapeStyle(.clear)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var voiceDrawer: some View {
        VStack(spacing: 0) {
            DrawerRow { withAnimation(.easeOut(duration: Self.drawerTime)) { showsVoices.toggle() } } label: {
                Text("Voice")
                Spacer()
                Text(voice.title).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(showsVoices ? 90 : 0))
            }
            VStack(spacing: 0) {
                ForEach(Voice.allCases, id: \.self) { option in
                    DrawerRow { voice = option } label: {
                        Text(option.title)
                        Text(option.character).font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        if option == voice {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.blue)
                        }
                    }
                    .accessibilityAddTraits(option == voice ? .isSelected : [])
                }
            }
            .frame(height: showsVoices ? nil : 0, alignment: .top)
            .clipped()
            .opacity(showsVoices ? 1 : 0)
            .allowsHitTesting(showsVoices)
            .accessibilityHidden(!showsVoices)
        }
        .padding(.bottom, 6)
    }

    private var footer: some View {
        HStack(spacing: 5) {
            keyCap("esc")
            Text("stops").font(.system(size: 11)).padding(.trailing, 6)
            Button(action: type) {
                HStack(spacing: 5) {
                    keyCap(HotKey.label)
                    Text("types").font(.system(size: 11))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Type to \(WakeListener.name) instead of talking")
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).font(.system(size: 12, weight: .medium)).keyboardShortcut("q")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.bottom, 1)
    }

    private func keyCap(_ key: String) -> some View {
        Text(key).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.09)))
    }

    // MARK: Pieces

    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }
    private var divider: some View { Divider().opacity(0.6).padding(.leading, 49) }

    private func card<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        VStack(spacing: 0, content: content).background(cardShape.fill(.primary.opacity(0.055)))
    }

    private func row<V: View>(_ icon: String, _ title: String, _ detail: String?, tint: Color, on: Bool, @ViewBuilder _ control: () -> V) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? .white : .secondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(on ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(.primary.opacity(0.1))))
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            control()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
    }

    private func link(_ icon: String, _ title: String, _ value: String, tint: Color, warn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            row(icon, title, nil, tint: tint, on: true) {
                HStack(spacing: 4) {
                    Text(value).font(.system(size: 12)).foregroundStyle(warn ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A line inside a card, level with the row titles, that lights up under the pointer.
private struct DrawerRow<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) { label }
                .font(.system(size: 13))
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(hovered ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 42)
        .padding(.trailing, 4)
        .onHover { hovered = $0 }
    }
}
