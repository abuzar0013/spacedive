// Draws the app icon. Run through scripts/make-icon.sh.
import AppKit
import SwiftUI

struct Icon: View {
    private let tile = RoundedRectangle(cornerRadius: 186, style: .continuous)

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.20, green: 0.17, blue: 0.52), Color(red: 0.08, green: 0.07, blue: 0.25), Color(red: 0.02, green: 0.02, blue: 0.09)],
                           startPoint: .top, endPoint: .bottom)
            stars
            // The planet below, lit along its edge.
            Circle().fill(Brand.violet).frame(width: 1300, height: 1300).blur(radius: 80).offset(y: 800).opacity(0.95)
            Circle().fill(Brand.cyan).frame(width: 1240, height: 1240).blur(radius: 26).offset(y: 812).opacity(0.75)
            Circle()
                .fill(RadialGradient(colors: [Color(red: 0.02, green: 0.03, blue: 0.12), Color(red: 0.03, green: 0.06, blue: 0.24)],
                                     center: .center, startRadius: 480, endRadius: 620))
                .overlay(Circle().strokeBorder(LinearGradient(colors: [.white, Brand.cyan.opacity(0.3)], startPoint: .top, endPoint: .center), lineWidth: 5))
                .frame(width: 1240, height: 1240).offset(y: 826)
            // The dive: a streak of light behind the pointer.
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(0), Brand.cyan.opacity(0.75)], startPoint: .bottom, endPoint: .top))
                .frame(width: 120, height: 520).blur(radius: 34).rotationEffect(.degrees(-45)).offset(x: 128, y: 62)
            PointerShape()
                .fill(LinearGradient(colors: [.white, Color(red: 0.80, green: 0.88, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 380, height: 380)
                .shadow(color: Brand.blue.opacity(0.9), radius: 60)
                .shadow(color: .black.opacity(0.45), radius: 22, y: 16)
                .offset(x: 0, y: -70)
        }
        .frame(width: 824, height: 824)
        .clipShape(tile)
        .overlay(tile.strokeBorder(LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom), lineWidth: 3))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 12)
        .frame(width: 1024, height: 1024)
    }

    private var stars: some View {
        let spots: [(x: CGFloat, y: CGFloat, size: CGFloat, glow: Double)] = [
            (120, 150, 11, 0.9), (250, 90, 8, 0.6), (690, 130, 12, 0.9), (590, 70, 8, 0.5), (740, 300, 9, 0.7),
            (90, 360, 9, 0.6), (640, 230, 7, 0.5), (180, 250, 7, 0.5), (440, 110, 7, 0.5), (760, 440, 8, 0.5), (70, 500, 7, 0.4),
        ]
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(spots.indices, id: \.self) { i in
                Circle().fill(.white.opacity(spots[i].glow)).frame(width: spots[i].size, height: spots[i].size)
                    .offset(x: spots[i].x, y: spots[i].y)
            }
        }
        .frame(width: 824, height: 824)
    }
}

@main struct MakeIcon {
    @MainActor static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let renderer = ImageRenderer(content: Icon())
                renderer.scale = CGFloat(points * scale) / 1024
                let image = NSBitmapImageRep(cgImage: renderer.cgImage!)
                let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
                try image.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
            }
        }
    }
}
