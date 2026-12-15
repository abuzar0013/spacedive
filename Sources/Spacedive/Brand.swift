import AppKit
import SwiftUI

/// The pieces that make Spacedive look like one product: its cursor, its colors, its glass.
enum Brand {
    static let violet = Color(red: 0.49, green: 0.36, blue: 1.0)
    static let blue = Color(red: 0.24, green: 0.56, blue: 1.0)
    static let cyan = Color(red: 0.30, green: 0.84, blue: 1.0)
    static let gradient = LinearGradient(colors: [cyan, blue, violet], startPoint: .topLeading, endPoint: .bottomTrailing)
}

/// The Spacedive pointer. Same shape on screen, in the menu bar and in the app icon.
struct PointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        // tip, right wing, notch, bottom wing
        let points = [p(0, 0), p(1, 0.37), p(0.53, 0.53), p(0.37, 1)]
        let radii: [CGFloat] = [0.10, 0.09, 0.07, 0.09].map { $0 * min(rect.width, rect.height) }
        var path = Path()
        path.move(to: CGPoint(x: (points[3].x + points[0].x) / 2, y: (points[3].y + points[0].y) / 2))
        for i in 0..<4 { path.addArc(tangent1End: points[i], tangent2End: points[(i + 1) % 4], radius: radii[i]) }
        path.closeSubpath()
        return path
    }
}
