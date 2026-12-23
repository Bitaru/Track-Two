import SwiftUI

private struct TrackTwoIconURLKey: EnvironmentKey {
    static let defaultValue: URL? = nil
}

extension EnvironmentValues {
    var trackTwoIconURL: URL? {
        get { self[TrackTwoIconURLKey.self] }
        set { self[TrackTwoIconURLKey.self] = newValue }
    }
}

@MainActor struct TrackTwoIcon: View {
    @Environment(\.trackTwoIconURL) private var iconURL
    private static let bundled = Bundle.main.url(forResource: "Intercom", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) }

    // The app icon’s two tracks, optically adjusted for a monochrome menu bar.
    static let menuBar: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            let tracks = NSBezierPath()
            tracks.lineCapStyle = .round
            tracks.lineWidth = 2.3
            tracks.move(to: NSPoint(x: 5, y: 5.5))
            tracks.line(to: NSPoint(x: 15.5, y: 5.5))
            tracks.curve(to: NSPoint(x: 18, y: 8), controlPoint1: NSPoint(x: 17, y: 5.5),
                         controlPoint2: NSPoint(x: 18, y: 6.5))
            tracks.move(to: NSPoint(x: 15, y: 12.5))
            tracks.line(to: NSPoint(x: 4.5, y: 12.5))
            tracks.curve(to: NSPoint(x: 2, y: 10), controlPoint1: NSPoint(x: 3, y: 12.5),
                         controlPoint2: NSPoint(x: 2, y: 11.5))
            NSColor.black.setStroke()
            tracks.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()

    var body: some View {
        Image(nsImage: Self.bundled ?? iconURL.flatMap { NSImage(contentsOf: $0) } ?? Self.menuBar)
            .resizable().interpolation(.high).scaledToFit()
            .frame(width: 32, height: 32).accessibilityHidden(true)
    }
}

struct TrackTwoHeader: View {
    enum State { case idle, working, live, attention }
    let status: String
    let state: State
    let settings: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TrackTwoIcon()
                Text("Track Two").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let settings {
                    Button(action: settings) {
                        Image(systemName: "gearshape").font(.system(size: 17))
                            .frame(width: 30, height: 30).contentShape(Rectangle())
                            .background(.primary.opacity(hovering ? 0.08 : 0), in: Circle())
                    }
                    .buttonStyle(.plain).onHover { hovering = $0 }
                    .accessibilityLabel("Settings").help("Settings")
                }
            }
            HStack(spacing: 10) {
                indicator.frame(width: 32).accessibilityHidden(true)
                Text(status).font(.system(size: 15, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var indicator: some View {
        switch state {
        case .idle: Circle().fill(.secondary.opacity(0.7)).frame(width: 12, height: 12)
        case .live: Circle().fill(.green).frame(width: 13, height: 13)
        case .working: Image(systemName: "hourglass")
        case .attention: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15))
        }
    }
}

struct TrackTwoSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.padding(18).frame(width: 390, alignment: .leading)
            .background {
                if opaque || contrast == .increased {
                    Color(nsColor: .windowBackgroundColor)
                } else {
                    // Keep the popover’s own material visible beneath a cool, low-contrast wash.
                    LinearGradient(colors: [scheme == .dark ? .white.opacity(0.08) : .indigo.opacity(0.055),
                                            .blue.opacity(scheme == .dark ? 0.045 : 0.09)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
    }
}

struct TrackTwoAction: View {
    let title: String
    var prominent = true
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            Text(title).font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 30)
        }.controlSize(.large)
        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}
