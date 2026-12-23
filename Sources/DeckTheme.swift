import SwiftUI
import AVKit
import UIKit

enum DeckTheme {
    static let navyBg = Color(hex: 0x0F1422)
    static let navySurface = Color(hex: 0x182034)
    static let navyElevated = Color(hex: 0x222C46)
    static let cream = Color(hex: 0xF5EFE1)
    static let creamMuted = Color(hex: 0xABA597)
    static let crimson = Color(hex: 0xDF3B46)
    static let crimsonSoft = Color(hex: 0xF05B65)
    static let cardBorder = Color(hex: 0xF5EFE1).opacity(0.11)
    static let cardBorderStrong = Color(hex: 0xF5EFE1).opacity(0.24)
}

extension Color {
    init(hex: UInt, opacity: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }
}

func formatTrackTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    let mins = total / 60
    let secs = total % 60
    return String(format: "%d:%02d", mins, secs)
}

// MARK: - Playing-Card Fallback Art (In-App + Lock Screen)

struct DeckCardPlaceholder: View {
    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let isSmall = side < 90
            let inset = max(3, side * 0.08)

            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0x1A233A), Color(hex: 0x0F1422)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Warm cream playing-card double frame
                RoundedRectangle(cornerRadius: max(4, side * 0.09), style: .continuous)
                    .strokeBorder(DeckTheme.cream.opacity(0.26), lineWidth: max(1, side * 0.012))
                    .padding(inset)

                if !isSmall {
                    VStack {
                        HStack {
                            VStack(spacing: 1) {
                                Text("D")
                                    .font(.system(size: side * 0.075, weight: .bold, design: .serif))
                                Image(systemName: "music.note")
                                    .font(.system(size: side * 0.055, weight: .bold))
                            }
                            .foregroundStyle(DeckTheme.cream.opacity(0.8))
                            Spacer()
                        }
                        Spacer()
                        HStack {
                            Spacer()
                            VStack(spacing: 1) {
                                Image(systemName: "music.note")
                                    .font(.system(size: side * 0.055, weight: .bold))
                                Text("D")
                                    .font(.system(size: side * 0.075, weight: .bold, design: .serif))
                            }
                            .foregroundStyle(DeckTheme.cream.opacity(0.8))
                            .rotationEffect(.degrees(180))
                        }
                    }
                    .padding(inset * 2.1)
                }

                // Stylized crimson & cream center play glyph
                Image(systemName: "play.fill")
                    .font(.system(size: side * (isSmall ? 0.36 : 0.25), weight: .bold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [DeckTheme.crimsonSoft, DeckTheme.crimson],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .offset(x: side * 0.025)
            }
        }
    }
}

enum DeckCardPlaceholderRenderer {
    static func makeImage(size: CGFloat = 512) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)

        return renderer.image { ctx in
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            let cg = ctx.cgContext

            // Midnight navy background gradient
            let bgColors = [
                UIColor(red: 0x1A / 255, green: 0x23 / 255, blue: 0x3A / 255, alpha: 1).cgColor,
                UIColor(red: 0x0F / 255, green: 0x14 / 255, blue: 0x22 / 255, alpha: 1).cgColor
            ]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size, y: size), options: [])
            }

            // Warm cream tilted card
            cg.saveGState()
            cg.translateBy(x: size * 0.5, y: size * 0.5)
            cg.rotate(by: -0.06)

            let cardW = size * 0.60
            let cardH = size * 0.74
            let cardRect = CGRect(x: -cardW / 2, y: -cardH / 2, width: cardW, height: cardH)
            let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: size * 0.05)
            UIColor(red: 0xF5 / 255, green: 0xEF / 255, blue: 0xE1 / 255, alpha: 1).setFill()
            cardPath.fill()

            // Inner navy/cream card border
            let innerRect = cardRect.insetBy(dx: size * 0.028, dy: size * 0.028)
            let innerPath = UIBezierPath(roundedRect: innerRect, cornerRadius: size * 0.032)
            UIColor(red: 0xDF / 255, green: 0x3B / 255, blue: 0x46 / 255, alpha: 0.35).setStroke()
            innerPath.lineWidth = size * 0.008
            innerPath.stroke()

            // Center crimson play triangle
            let tri = UIBezierPath()
            let r = size * 0.14
            tri.move(to: CGPoint(x: -r * 0.68, y: -r * 0.85))
            tri.addLine(to: CGPoint(x: r * 0.95, y: 0))
            tri.addLine(to: CGPoint(x: -r * 0.68, y: r * 0.85))
            tri.close()
            UIColor(red: 0xDF / 255, green: 0x3B / 255, blue: 0x46 / 255, alpha: 1).setFill()
            tri.fill()

            cg.restoreGState()
            _ = rect
        }
    }
}

struct TrackArtworkView: View {
    let image: UIImage?
    let cornerRadius: CGFloat
    var showBorder: Bool = true

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    DeckCardPlaceholder()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                if showBorder {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(DeckTheme.cardBorderStrong, lineWidth: 0.8)
                }
            }
    }
}

// MARK: - Cover-Extracted Blended Color Backdrop (Strictly Screen-Clamped)

private struct DeckAmbientPalette: Equatable {
    let top: Color
    let mid: Color
    let accent: Color
    let bottom: Color

    static let defaultDeck = DeckAmbientPalette(
        top: Color(hex: 0x3E1E30),
        mid: Color(hex: 0x1D2542),
        accent: DeckTheme.crimson.opacity(0.62),
        bottom: Color(hex: 0x111728)
    )

    static func extract(from image: UIImage?) -> DeckAmbientPalette {
        guard let image, let cgImage = image.cgImage else { return .defaultDeck }

        let size = 24
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        let rendered = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: size,
                      height: size,
                      bitsPerComponent: 8,
                      bytesPerRow: size * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }

        guard rendered else { return .defaultDeck }

        var topR = 0.0, topG = 0.0, topB = 0.0, topCount = 0.0
        var botR = 0.0, botG = 0.0, botB = 0.0, botCount = 0.0
        var allR = 0.0, allG = 0.0, allB = 0.0, allCount = 0.0
        var vibR = 0.0, vibG = 0.0, vibB = 0.0, vibWeight = 0.0

        for y in 0..<size {
            for x in 0..<size {
                let idx = (y * size + x) * 4
                let a = Double(pixels[idx + 3]) / 255.0
                guard a >= 0.5 else { continue }

                let r = min(max(Double(pixels[idx]) / 255.0 / a, 0), 1)
                let g = min(max(Double(pixels[idx + 1]) / 255.0 / a, 0), 1)
                let b = min(max(Double(pixels[idx + 2]) / 255.0 / a, 0), 1)

                allR += r; allG += g; allB += b; allCount += 1.0

                if y < size / 3 {
                    topR += r; topG += g; topB += b; topCount += 1.0
                } else if y >= (size * 2) / 3 {
                    botR += r; botG += g; botB += b; botCount += 1.0
                }

                var h: CGFloat = 0
                var s: CGFloat = 0
                var v: CGFloat = 0
                UIColor(red: r, green: g, blue: b, alpha: 1.0).getHue(&h, saturation: &s, brightness: &v, alpha: nil)

                if v >= 0.14 && v <= 0.92 {
                    let w = Double(s * s) + 0.04
                    vibR += r * w; vibG += g * w; vibB += b * w; vibWeight += w
                }
            }
        }

        guard allCount > 0 else { return .defaultDeck }

        let avgAll = (allR / allCount, allG / allCount, allB / allCount)
        let avgTop = topCount > 0 ? (topR / topCount, topG / topCount, topB / topCount) : avgAll
        let avgBot = botCount > 0 ? (botR / botCount, botG / botCount, botB / botCount) : avgAll
        let avgVib = vibWeight > 0 ? (vibR / vibWeight, vibG / vibWeight, vibB / vibWeight) : avgAll

        return DeckAmbientPalette(
            top: tunedColor(r: avgTop.0, g: avgTop.1, b: avgTop.2, minBright: 0.24, maxBright: 0.66, satBoost: 1.28),
            mid: tunedColor(r: avgAll.0, g: avgAll.1, b: avgAll.2, minBright: 0.18, maxBright: 0.48, satBoost: 1.22),
            accent: tunedColor(r: avgVib.0, g: avgVib.1, b: avgVib.2, minBright: 0.24, maxBright: 0.64, satBoost: 1.40),
            bottom: tunedColor(r: avgBot.0, g: avgBot.1, b: avgBot.2, minBright: 0.10, maxBright: 0.34, satBoost: 1.18)
        )
    }

    private static func tunedColor(
        r: Double,
        g: Double,
        b: Double,
        minBright: Double,
        maxBright: Double,
        satBoost: Double
    ) -> Color {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var v: CGFloat = 0
        UIColor(red: r, green: g, blue: b, alpha: 1.0).getHue(&h, saturation: &s, brightness: &v, alpha: nil)

        let newS = s > 0.08 ? min(max(Double(s) * satBoost, 0), 0.90) : Double(s)
        let newV = min(max(Double(v), minBright), maxBright)
        return Color(hue: Double(h), saturation: newS, brightness: newV)
    }
}

struct DeckAmbientBackdrop: View {
    let image: UIImage?

    @State private var palette: DeckAmbientPalette = .defaultDeck

    private var imageKey: ObjectIdentifier? {
        image.map(ObjectIdentifier.init)
    }

    var body: some View {
        GeometryReader { proxy in
            let w = max(proxy.size.width, 1)
            let h = max(proxy.size.height, 1)

            ZStack {
                DeckTheme.navyBg

                // Full-bleed gradient driven by the cover's extracted top, mid, and bottom colors
                LinearGradient(
                    stops: [
                        .init(color: palette.top, location: 0.0),
                        .init(color: palette.mid, location: 0.48),
                        .init(color: palette.bottom, location: 0.86),
                        .init(color: DeckTheme.navyBg, location: 1.0)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Softly blurred cover wash locked inside the screen dimensions
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: w * 1.18, height: h * 1.18)
                        .saturation(1.55)
                        .blur(radius: 58)
                        .opacity(0.46)
                        .clipped()
                        .id(ObjectIdentifier(image))
                        .transition(.opacity)
                }

                // Blended color pools inspired by Apple Music
                RadialGradient(
                    colors: [palette.top.opacity(0.58), .clear],
                    center: .topLeading,
                    startRadius: 12,
                    endRadius: max(w, h) * 0.72
                )

                RadialGradient(
                    colors: [palette.accent.opacity(0.44), .clear],
                    center: UnitPoint(x: 0.82, y: 0.34),
                    startRadius: 12,
                    endRadius: max(w, h) * 0.65
                )

                RadialGradient(
                    colors: [palette.bottom.opacity(0.52), .clear],
                    center: .bottom,
                    startRadius: 12,
                    endRadius: max(w, h) * 0.68
                )

                // Subtle readability scrim that preserves the blended cover hues
                LinearGradient(
                    stops: [
                        .init(color: Color.black.opacity(0.14), location: 0.0),
                        .init(color: Color.black.opacity(0.24), location: 0.48),
                        .init(color: DeckTheme.navyBg.opacity(0.56), location: 0.78),
                        .init(color: DeckTheme.navyBg.opacity(0.84), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: w, height: h)
            .clipped()
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
        .onAppear {
            palette = DeckAmbientPalette.extract(from: image)
        }
        .onChange(of: imageKey) { _, _ in
            withAnimation(.easeInOut(duration: 0.6)) {
                palette = DeckAmbientPalette.extract(from: image)
            }
        }
    }
}

// MARK: - Custom Slim Interactive Progress Scrubber

struct DeckProgressBar: View {
    let currentTime: Double
    let duration: Double
    let onSeekStart: () -> Void
    let onSeekCommit: (Double) -> Void

    @State private var isDragging = false
    @State private var dragProgress: Double = 0

    private var safeDuration: Double { max(duration, 1) }

    private var progress: Double {
        if isDragging { return dragProgress }
        return min(max(currentTime / safeDuration, 0), 1)
    }

    private var displayedElapsed: Double {
        isDragging ? dragProgress * duration : currentTime
    }

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let trackHeight: CGFloat = isDragging ? 9 : 6
                let filledWidth = max(0, min(width * progress, width))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(DeckTheme.cream.opacity(0.20))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [DeckTheme.crimson, DeckTheme.cream.opacity(0.95)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: filledWidth, height: trackHeight)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.14), value: isDragging)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard duration > 0 else { return }
                            if !isDragging {
                                isDragging = true
                                onSeekStart()
                            }
                            dragProgress = min(max(value.location.x / width, 0), 1)
                        }
                        .onEnded { value in
                            guard duration > 0 else { return }
                            let finalRatio = min(max(value.location.x / width, 0), 1)
                            isDragging = false
                            onSeekCommit(finalRatio * duration)
                        }
                )
            }
            .frame(height: 22)

            HStack {
                Text(formatTrackTime(displayedElapsed))
                Spacer()
                Text(duration > 0 ? "-\(formatTrackTime(max(duration - displayedElapsed, 0)))" : "--:--")
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(isDragging ? DeckTheme.cream : DeckTheme.creamMuted)
        }
    }
}

// MARK: - Animated Equalizer Bars (Active Row Indicator)

struct EqualizerBarsView: View {
    let isPlaying: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: isPlaying ? 0.14 : 60.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2.5) {
                bar(height: isPlaying ? 5 + abs(sin(t * 7.2)) * 11 : 4)
                bar(height: isPlaying ? 6 + abs(sin(t * 5.8 + 1.1)) * 12 : 7)
                bar(height: isPlaying ? 4 + abs(sin(t * 8.4 + 2.4)) * 10 : 5)
            }
            .frame(width: 14, height: 18, alignment: .bottom)
        }
    }

    private func bar(height: CGFloat) -> some View {
        Capsule()
            .fill(DeckTheme.crimsonSoft)
            .frame(width: 3, height: height)
            .animation(.easeInOut(duration: 0.14), value: height)
    }
}

// MARK: - AirPods / AirPlay Route Picker

struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = UIColor(DeckTheme.cream)
        picker.activeTintColor = UIColor(DeckTheme.crimson)
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - Floating Frosted-Glass Mini-Player

struct MiniPlayerBar: View {
    @EnvironmentObject private var player: AudioPlayerManager
    let onTapOpenPlayer: () -> Void

    private var progressFraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(player.currentTime / player.duration, 0), 1)
    }

    var body: some View {
        if let track = player.currentTrack {
            ZStack(alignment: .bottom) {
                HStack(spacing: 12) {
                    TrackArtworkView(
                        image: player.artworkMap[track.id],
                        cornerRadius: 10
                    )
                    .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DeckTheme.cream)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(DeckTheme.creamMuted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(DeckTheme.cream)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        player.nextTrack()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(DeckTheme.cream.opacity(0.9))
                            .frame(width: 34, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                // Slim bottom progress hairline inside the floating pill
                GeometryReader { geo in
                    Rectangle()
                        .fill(DeckTheme.crimson)
                        .frame(width: geo.size.width * progressFraction, height: 2.2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 2.2)
            }
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(DeckTheme.navySurface.opacity(0.62))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [DeckTheme.cream.opacity(0.28), DeckTheme.cream.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.9
                    )
            }
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onTapGesture {
                onTapOpenPlayer()
            }
        }
    }
}
