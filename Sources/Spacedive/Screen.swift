import AppKit
import ScreenCaptureKit
import Vision

/// A screenshot plus the display area it covers, in global top-left points
/// (the space CGEvent and the Accessibility API use).
struct Frame {
    let jpeg: Data
    let bounds: CGRect
    let image: CGImage

    /// A tiny gray version, to tell whether the screen changed since another frame.
    var fingerprint: [UInt8] {
        let width = 48, height = 30
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            context?.interpolationQuality = .medium
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    /// True when any part of the picture moved noticeably. A blinking caret or clock doesn't count.
    static func changed(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        return zip(a, b).filter { abs(Int($0) - Int($1)) > 10 }.count >= 4
    }

    /// Text on screen with its position, read on this Mac. For apps that expose no controls.
    func readText() -> [ScreenElement] {
        let request = VNRecognizeTextRequest()
        request.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).prefix(80).compactMap { result in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            let box = result.boundingBox // 0...1, from the bottom left
            return ScreenElement(role: "Text", label: String(text.prefix(60)),
                                 x: Int(box.midX * Screen.normalizedMax), y: Int((1 - box.midY) * Screen.normalizedMax))
        }
    }
}

enum Screen {
    /// Coordinates exchanged with the model run 0...999 on both axes.
    static let normalizedMax: CGFloat = 999
    private static let maxSide: CGFloat = 1536

    static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    static func displays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    static func displayUnderPointer() -> CGDirectDisplayID {
        let point = pointer
        return displays().first { CGDisplayBounds($0).contains(point) } ?? CGMainDisplayID()
    }

    /// Captures the display the pointer is on, without Spacedive's own windows.
    static func capture() async throws -> Frame {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let id = displayUnderPointer()
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
            throw ActionError("No display to capture")
        }
        let own = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let bounds = CGDisplayBounds(display.displayID)
        let scale = min(CGFloat(filter.pointPixelScale), maxSide / max(bounds.width, bounds.height))

        let config = SCStreamConfiguration()
        config.width = Int(bounds.width * scale)
        config.height = Int(bounds.height * scale)
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else {
            throw ActionError("Couldn't encode the screenshot")
        }
        return Frame(jpeg: jpeg, bounds: bounds, image: image)
    }

    static func toScreen(x: Double, y: Double, in bounds: CGRect) -> CGPoint {
        let nx = min(max(CGFloat(x), 0), normalizedMax) / normalizedMax
        let ny = min(max(CGFloat(y), 0), normalizedMax) / normalizedMax
        return CGPoint(x: bounds.minX + (nx * (bounds.width - 1)).rounded(),
                       y: bounds.minY + (ny * (bounds.height - 1)).rounded())
    }

    static func toNormalized(_ point: CGPoint, in bounds: CGRect) -> (x: Int, y: Int) {
        (Int(((point.x - bounds.minX) / (bounds.width - 1) * normalizedMax).rounded()),
         Int(((point.y - bounds.minY) / (bounds.height - 1) * normalizedMax).rounded()))
    }

    /// Global top-left points to AppKit's bottom-left space.
    static func toAppKit(_ rect: CGRect) -> CGRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

struct ActionError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
