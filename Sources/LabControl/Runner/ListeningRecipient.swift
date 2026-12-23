import SwiftUI

private struct ListenerIdentity<Title: View>: View {
    enum Status { case selected, connected, missing, none }
    let listener: Int
    let name: String?
    let status: Status
    var mixing = false
    @ViewBuilder let title: () -> Title

    // Display hint only. Selection and routing always use the device identities.
    private var symbol: String {
        guard let name, name.localizedCaseInsensitiveContains("AirPods") else { return "headphones" }
        if name.localizedCaseInsensitiveContains("Max") { return "airpodsmax" }
        if name.localizedCaseInsensitiveContains("Pro") { return "airpodspro" }
        return "airpods"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 24, weight: .regular))
                .foregroundStyle(name == nil ? .secondary : .primary)
                .frame(width: 32, height: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title().font(.system(size: 15, weight: .semibold))
                Text(mixing ? "What Listener \(listener) hears" : "Listener \(listener)")
                    .font(.system(size: 12)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if status != .none {
                HStack(spacing: 6) {
                    if status == .missing {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.secondary)
                        Text("Missing")
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(status == .connected ? "Connected" : "Selected")
                    }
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
    var mixing = false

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
        let title = name ?? (options && editable ? "Choose headphones" : "No headphones")
        ListenerIdentity(listener: listener, name: name,
                         status: missing ? .missing : (selected == nil ? .none : .selected), mixing: mixing) {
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
                        Text(title).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("Listener \(listener), \(title)")
                .accessibilityHint("Choose or swap headphones").help(title)
            } else {
                Text(title).lineLimit(1).truncationMode(.middle).help(title)
                    .foregroundStyle(selected == nil ? .secondary : .primary)
                    .accessibilityLabel("Listener \(listener), \(title)")
            }
        }
    }
}

struct ListeningRecipient: View {
    let number: Int
    let name: String
    let otherName: String
    let source: String
    let showVoice: Bool
    let listening: Bool
    var setup: ListeningSetup?
    var showLevels = true
    @Binding var media: Float
    @Binding var voice: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let setup {
                HeadphoneIdentityRow(setup: setup, listener: number, mixing: showVoice && showLevels)
            } else {
                ListenerIdentity(listener: number, name: name, status: listening ? .connected : .none,
                                 mixing: showVoice) {
                    Text(name).lineLimit(1).truncationMode(.middle).help(name)
                        .accessibilityLabel("Listener \(number), \(name)")
                }
            }
            if showLevels {
                VStack(spacing: 9) {
                    level(source, value: $media)
                    if showVoice { level("Listener \(3 - number)’s voice", value: $voice, voice: true) }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func level(_ title: String, value: Binding<Float>, voice: Bool = false) -> some View {
        let percent = Int((value.wrappedValue * 100).rounded())
        return HStack(spacing: 10) {
            Text(title).frame(width: showVoice ? 108 : 76, alignment: .leading)
                .accessibilityHidden(true)
            Slider(value: value, in: 0...1)
                .accessibilityLabel("\(title) volume for Listener \(number), \(name)")
                .accessibilityHint(voice ? "Changes incoming speech from \(otherName)" : "Only affects \(name)")
                .accessibilityValue("\(percent) percent")
            Text("\(percent)%").monospacedDigit().frame(width: 42, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .font(.system(size: 13))
    }
}
