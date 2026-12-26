import ConversationCore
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
            .frame(width: 24, height: 24).accessibilityHidden(true)
    }
}

struct TrackTwoHeader: View {
    enum State { case idle, working, live, attention }
    let status: String
    let state: State
    let settings: (() -> Void)?
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                TrackTwoIcon()
                Text("Track Two").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let settings {
                    Button(action: settings) {
                        Image(systemName: "gearshape").font(.system(size: 16))
                            .frame(width: 26, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Open Settings").help("Settings")
                }
            }
            HStack(alignment: .top, spacing: 8) {
                if state != .idle {
                    indicator.frame(width: 18, height: 21).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(status).font(.system(size: 17, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var indicator: some View {
        switch state {
        case .idle: EmptyView()
        case .live: Circle().fill(.green).frame(width: 10, height: 10)
        case .working: ProgressView().controlSize(.small)
        case .attention: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

private struct TrackTwoPanelHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var trackTwoPanelHeight: CGFloat? {
        get { self[TrackTwoPanelHeightKey.self] }
        set { self[TrackTwoPanelHeightKey.self] = newValue }
    }
}

struct TrackTwoSurface: ViewModifier {
    @Environment(\.trackTwoPanelHeight) private var maximumHeight
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let panel = content.padding(18).frame(width: 390, alignment: .leading)
        Group {
            if let maximumHeight {
                ViewThatFits(in: .vertical) {
                    panel.fixedSize(horizontal: false, vertical: true)
                    ScrollView { panel }
                }
                .frame(maxHeight: maximumHeight, alignment: .top)
            } else {
                panel
            }
        }
        .background {
            if opaque || contrast == .increased { Color(nsColor: .windowBackgroundColor) }
        }
    }
}

struct TrackTwoStartHelp: View {
    let duration: ListeningDuration
    var alreadyWarned = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            let time = duration == .trial ? "Up to 30 seconds" : "Up to 3 hours"
            Text("Includes calls and alerts · \(time).")
            Text(alreadyWarned ? "Resume your player when sharing starts."
                : "Pause your player before starting. Resume it when sharing starts.")
        }
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct TrackTwoAction: View {
    let title: String
    var prominent = true
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 20)
        }.controlSize(.large)
        if prominent {
            button.buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}
