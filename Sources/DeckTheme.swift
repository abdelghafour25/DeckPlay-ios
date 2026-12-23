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
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                DeckCardPlaceholder()
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            if showBorder {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(DeckTheme.cardBorderStrong, lineWidth: 0.8)
            }
        }
    }
}

// MARK: - Apple Music-Style Blurred Cover Backdrop

struct DeckAmbientBackdrop: View {
    let image: UIImage?

    var body: some View {
        ZStack {
            DeckTheme.navyBg

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .saturation(1.35)
                    .blur(radius: 72)
                    .opacity(0.62)
                    .scaleEffect(1.25)
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            } else {
                RadialGradient(
                    colors: [
                        DeckTheme.crimson.opacity(0.28),
                        DeckTheme.navySurface.opacity(0.45),
                        DeckTheme.navyBg
                    ],
                    center: .top,
                    startRadius: 30,
                    endRadius: 520
                )
            }

            // Soft vignette + readable midnight navy fade toward bottom controls
            LinearGradient(
                stops: [
                    .init(color: DeckTheme.navyBg.opacity(0.28), location: 0.0),
                    .init(color: DeckTheme.navyBg.opacity(0.55), location: 0.52),
                    .init(color: DeckTheme.navyBg.opacity(0.92), location: 0.82),
                    .init(color: DeckTheme.navyBg, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .animation(.easeInOut(duration: 0.55), value: image != nil)
        .ignoresSafeArea()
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
