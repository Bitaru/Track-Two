import SwiftUI

private struct ListenerIdentity<Title: View>: View {
    enum Status { case missing, none }
    let listener: Int
    let status: Status
    var detail: String?
    @ViewBuilder let title: () -> Title

    var body: some View {
        HStack(spacing: 10) {
            Text("\(listener)").font(.system(size: 12, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(.secondary.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title().font(.system(size: 14, weight: .semibold))
                Text(detail ?? "Listener \(listener)")
                    .font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if status != .none {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.secondary)
                    Text("Unavailable")
                }
                .font(.system(size: 12)).imageScale(.large).fixedSize()
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 3)
    }
}

struct HeadphoneIdentityRow: View {
    @ObservedObject var setup: ListeningSetup
    let listener: Int
    var editable = true
    var compact = false

    private var choice: ListeningSelection.Headset? {
        listener == 1 ? setup.firstChoice : setup.secondChoice
    }
    private var other: ListeningSelection.Headset? {
        listener == 1 ? setup.secondChoice : setup.firstChoice
    }

    var body: some View {
        let selected = choice
        let partner = other
        let swap = selected != nil && partner != nil
        let options = swap || setup.headsets.contains { $0 != partner && $0 != selected }
        let missing = setup.isMissing(listener)
        let name = selected.map(setup.label) ?? setup.missingName(for: listener)
        let title = name ?? (missing ? "Saved headphones — Listener \(listener)"
                             : (options && editable ? "Choose headphones" : (listener == 1 ? "First pair" : "Second pair")))
        let detail = compact && !missing
            ? "Listener \(listener) · \(selected == nil ? "Not connected" : "Assigned")" : nil
        ListenerIdentity(listener: listener, status: missing ? .missing : .none, detail: detail) {
            if editable && options {
                Menu {
                    ForEach(setup.headsets, id: \.input.uid) { headset in
                        Button {
                            setup.select(headset, for: listener)
                        } label: {
                            if headset == selected {
                                Label(setup.label(for: headset), systemImage: "checkmark")
                            } else {
                                Text(setup.label(for: headset))
                            }
                        }
                        .disabled(headset == partner)
                    }
                    if swap {
                        Divider()
                        Button("Swap headphones") { setup.swap() }
                    }
                } label: {
                    HStack(spacing: 5) {
                        DeviceName(title: title)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("Headphones for Listener \(listener), \(title)")
                .accessibilityHint("Choose or swap headphones").help(title)
            } else {
                DeviceName(title: title).help(title)
                    .foregroundStyle(selected == nil ? .secondary : .primary)
                    .accessibilityLabel("Listener \(listener), \(title)")
            }
        }
        .padding(.horizontal, compact ? 7 : 0)
        .padding(.vertical, compact ? 9 : 0)
        .background(.secondary.opacity(compact ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct DeviceName: View {
    let title: String

    var body: some View {
        if let separator = title.range(of: " · ", options: .backwards) {
            HStack(spacing: 0) {
                Text(String(title[..<separator.lowerBound])).lineLimit(1).truncationMode(.middle)
                Text(String(title[separator.lowerBound...])).fixedSize()
            }
        } else {
            Text(title).lineLimit(1).truncationMode(.middle)
        }
    }
}

struct ListeningRecipient: View {
    let number: Int
    let name: String
    let otherName: String
    let source: String
    let showVoice: Bool
    var setup: ListeningSetup?
    var showLevels = true
    @Binding var media: Float
    @Binding var voice: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let setup {
                HeadphoneIdentityRow(setup: setup, listener: number, compact: !showLevels)
            } else {
                ListenerIdentity(listener: number, status: .none) {
                    DeviceName(title: name).help(name)
                        .accessibilityLabel("Listener \(number), \(name)")
                }
            }
            if showLevels {
                VStack(spacing: 6) {
                    level(source, value: $media)
                    if showVoice { level("Partner’s voice", value: $voice, voice: true) }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func level(_ title: String, value: Binding<Float>, voice: Bool = false) -> some View {
        let percent = Int((value.wrappedValue * 100).rounded())
        let slider = HStack(spacing: 8) {
            Slider(value: value, in: 0...1)
                .frame(minWidth: 100)
                .accessibilityLabel(voice
                    ? "Listener \(number), incoming voice from Listener \(3 - number)"
                    : "Listener \(number), \(title) volume")
                .accessibilityHint(voice ? "Changes incoming speech from \(otherName)" : "Only affects \(name)")
                .accessibilityValue("\(percent) percent")
            Text("\(percent)%").monospacedDigit().frame(minWidth: 40, alignment: .trailing)
                .accessibilityHidden(true)
        }
        let label = Text(title).fixedSize().accessibilityHidden(true)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                label.frame(minWidth: showVoice ? 94 : 70, alignment: .leading)
                slider
            }
            VStack(alignment: .leading, spacing: 2) {
                label
                slider
            }
        }
        .font(.body)
    }
}
