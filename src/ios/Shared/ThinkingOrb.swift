//
//  ThinkingOrb.swift
//  ThinkingOrbs
//
//  One Canvas inside one TimelineView, no view per dot. Every frame is a
//  z-sorted list of grayscale circle fills (plus a few line strokes for
//  `.connecting`), 9 to 566 of them.
//

import SwiftUI

/// A dotted, genuinely 3D loading indicator for AI and agent interfaces.
///
/// ```swift
/// ThinkingOrb(.searching)                       // 64 pt
/// ThinkingOrb(.working, size: .small)           // 20 pt, sits inline with text
/// ThinkingOrb(.solving, diameter: 56)           // the 64 pt design drawn at 56 pt
/// ```
///
/// Ink defaults to monochrome and follows the environment's color scheme:
/// dark dots on light backgrounds, light dots on dark ones. An optional tint
/// preserves semantic status colours in compact indicators.
///
/// Every orb uses one shared clock, at most 30 frames per second. It displays
/// a still frame when paused, inactive, disappeared, or Reduce Motion is on.
/// On iOS 15, disappearance follows SwiftUI's lifecycle, not exact viewport
/// intersection; a lazily retained row may remain alive beyond the viewport.
public struct ThinkingOrb: View {

    private let design: OrbDesign
    private let size: OrbSize
    private let diameter: CGFloat?
    private let speed: Double
    private let isPaused: Bool
    private let tint: Color?

    /// - Parameters:
    ///   - design: Which animation to show.
    ///   - size: The tuned size: `.regular` (64 pt) or `.small` (20 pt). Each is
    ///     its own design, with its own dot count, dot size and speed.
    ///   - diameter: Draws the chosen size's design at another size, in
    ///     points. Leave `nil` to draw it at its tuned size.
    ///   - speed: A multiplier on the design's tuned speed.
    ///   - isPaused: Shows a representative still frame without a timeline.
    ///   - tint: Optional semantic colour; nil retains the monochrome design.
    public init(
        _ design: OrbDesign = .working,
        size: OrbSize = .regular,
        diameter: CGFloat? = nil,
        speed: Double = 1,
        isPaused: Bool = false,
        tint: Color? = nil
    ) {
        self.design = design
        self.size = size
        // Do not pass invalid dimensions into SwiftUI layout. Zero remains hidden.
        self.diameter = diameter.flatMap { $0.isFinite && $0 >= 0 && $0 <= 4096 ? $0 : nil }
        self.speed = speed
        self.isPaused = isPaused
        self.tint = tint
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var isOnScreen = false

    private var isRunning: Bool {
        !isPaused && isOnScreen && scenePhase == .active && !reduceMotion && diameter != 0
    }

    public var body: some View {
        let resolved = OrbPresets.resolve(design, size)
        let dark = colorScheme == .dark
        let side = diameter ?? size.points

        Group {
            if isRunning {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    OrbCanvas(
                        resolved: resolved,
                        size: size,
                        t: OrbClock.seconds(at: timeline.date) * resolved.speed * speed,
                        dark: dark,
                        tint: tint
                    )
                }
            } else {
                // No scheduled frames while idle, inactive or Reduce Motion
                // is enabled. Keep a legible silhouette in either theme.
                OrbCanvas(resolved: resolved, size: size, t: 0.6, dark: dark, tint: tint)
            }
        }
        .frame(width: side, height: side)
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(design.accessibilityLabel))
        .accessibilityAddTraits(.isImage)
    }
}

// MARK: - Drawing

/// One instant of an orb at geometry time `t` (seconds × tuned speed).
struct OrbCanvas: View {
    let resolved: OrbResolved
    let size: OrbSize
    let t: Double
    let dark: Bool
    var tint: Color? = nil

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, box in
            guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return }
            let unit = size.points
            let side = min(box.width, box.height)
            let scale = side / unit
            guard scale.isFinite, scale > 0 else { return }
            // A finite but extreme speed can overflow the engine's phase/hash
            // multipliers before it converts signal indices to integers.
            let time = t.isFinite && abs(t) <= Double.greatestFiniteMagnitude.squareRoot() ? t : 0
            let frame = resolved.frame(size: size.length, t: time)
            context.translateBy(x: (box.width - side) / 2, y: (box.height - side) / 2)
            if #available(iOS 16.0, *) {
                context.scaleBy(x: scale, y: scale)
                Self.paint(frame, dark: dark, tint: tint, in: &context)
            } else {
                // Keep paths out of the iOS 15 SwiftUI display list. Submit one
                // image even for .connecting, preserving the original draw order.
                guard let bitmap = Self.rasterize(frame, size: size, pixels: side * displayScale,
                                                  dark: dark, tinted: tint != nil) else { return }
                let image = Image(decorative: bitmap, scale: displayScale, orientation: .up)
                var sprite = context.resolve(image.renderingMode(tint == nil ? .original : .template))
                if let tint = tint { sprite.shading = .color(tint) }
                context.draw(sprite, in: CGRect(x: 0, y: 0, width: side, height: side))
            }
        }
    }

    // A frame-local RGBA buffer, never a cache of animation frames. The largest
    // tuned orb is 64pt @3x; cap custom sizes before converting to Int (256 KiB).
    static func rasterize(_ frame: OrbFrame, size: OrbSize, pixels: CGFloat,
                          dark: Bool, tinted: Bool) -> CGImage? {
        guard pixels.isFinite, pixels > 0 else { return nil }
        let edge = Int(min(pixels.rounded(.up), 256))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8,
                                     bytesPerRow: edge * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let length = CGFloat(edge)
        bitmap.clear(CGRect(x: 0, y: 0, width: length, height: length))
        // Bitmap contexts are y-up; the frame is in SwiftUI's y-down coordinates.
        let scale = length / size.points
        bitmap.translateBy(x: 0, y: length)
        bitmap.scaleBy(x: scale, y: -scale)
        drawMarks(frame, dark: dark, tinted: tinted, stroke: { line, level, opacity in
            let v = CGFloat(level) / 255
            bitmap.setStrokeColor(red: v, green: v, blue: v, alpha: opacity)
            bitmap.setLineWidth(line.w)
            bitmap.move(to: CGPoint(x: line.x1, y: line.y1))
            bitmap.addLine(to: CGPoint(x: line.x2, y: line.y2))
            bitmap.strokePath()
        }, fill: { rect, level, opacity in
            let v = CGFloat(level) / 255
            bitmap.setFillColor(red: v, green: v, blue: v, alpha: opacity)
            bitmap.fillEllipse(in: rect)
        })
        return bitmap.makeImage()
    }

    static func paint(_ frame: OrbFrame, dark: Bool, tint: Color? = nil, in context: inout GraphicsContext) {
        drawMarks(frame, dark: dark, tinted: tint != nil, stroke: { line, level, opacity in
            var path = Path()
            path.move(to: CGPoint(x: line.x1, y: line.y1))
            path.addLine(to: CGPoint(x: line.x2, y: line.y2))
            context.opacity = opacity
            context.stroke(path, with: .color(tint ?? inks[level]), lineWidth: line.w)
        }, fill: { rect, level, opacity in
            context.opacity = opacity
            context.fill(Path(ellipseIn: rect), with: .color(tint ?? inks[level]))
        })
    }

    /// Both renderers consume the same validated marks. Allow generous overscan
    /// beyond the 20/64 pt design boxes, but reject overflowing finite values too.
    private static func drawMarks(_ frame: OrbFrame, dark: Bool, tinted: Bool,
                                  stroke: (OrbLine, Int, Double) -> Void,
                                  fill: (CGRect, Int, Double) -> Void) {
        func valid(_ n: Double) -> Bool { n.isFinite && abs(n) <= 2 * OrbSize.regular.length }
        func ink(_ white: Double, _ alpha: Double) -> (level: Int, opacity: Double)? {
            guard white.isFinite, alpha.isFinite, alpha > 0 else { return nil }
            let opacity = min(1, alpha)
            if tinted { return (255, opacity * tintDepth(white)) }
            let w = min(1, max(0, white))
            return (Int(((dark ? 1 - w : w) * 255 + 0.5).rounded(.down)), opacity)
        }

        // Edges underneath, then the original far-to-near dot order.
        for line in frame.lines {
            guard valid(line.x1), valid(line.y1), valid(line.x2), valid(line.y2),
                  valid(line.w), line.w > 0, let style = ink(line.white, line.a) else { continue }
            stroke(line, style.level, style.opacity)
        }
        for dot in frame.dots {
            guard valid(dot.x), valid(dot.y), dot.z.isFinite, valid(dot.r), dot.r > 0,
                  let style = ink(dot.white, dot.a) else { continue }
            let rect = CGRect(x: dot.x - dot.r, y: dot.y - dot.r, width: dot.r * 2, height: dot.r * 2)
            fill(rect, style.level, style.opacity)
        }
    }

    // Unlike colourMultiply on black ink, semantic tint remains visible on
    // light backgrounds. Depth is carried by opacity in both appearances.
    private static func tintDepth(_ white: Double) -> Double {
        0.55 + 0.45 * (1 - min(1, max(0, white)))
    }

    private static let inks: [Color] = (0...255).map { Color(.sRGB, white: Double($0) / 255, opacity: 1) }
}

// MARK: - Clock and visibility

/// One shared clock, so every orb on screen runs in phase with every other,
/// whenever it appeared.
enum OrbClock {
    static let origin = Date()

    static func seconds(at date: Date) -> Double {
        // a timeline date can predate the origin, which is set on first use
        max(0, date.timeIntervalSince(origin))
    }
}

// The upstream package exposes a clock override and viewport visibility hook
// on iOS 17. Minis targets iOS 15, so the vendored renderer keeps only the
// Canvas + TimelineView core and relies on scenePhase/Reduce Motion instead.
