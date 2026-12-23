import Combine
import Foundation

@MainActor final class ListeningSetup: ObservableObject {
    typealias Headset = ListeningSelection.Headset

    private struct Identity: Equatable {
        let input: String
        let output: String

        init(_ headset: Headset) {
            input = headset.input.uid
            output = headset.output.uid
        }

        init(input: String, output: String) {
            self.input = input
            self.output = output
        }
    }

    private struct State: Equatable {
        var firstIdentity: Identity?
        var secondIdentity: Identity?
        var firstMissingName: String?
        var secondMissingName: String?
        var feedback = ""
        var headsets: [Headset] = []
    }

    private let loadInventory: () throws -> [Endpoint]
    @Published private var state = State()
    private var firstIdentity: Identity? { state.firstIdentity }
    private var secondIdentity: Identity? { state.secondIdentity }
    private var feedback: String { state.feedback }
    var headsets: [Headset] { state.headsets }
    var onChange: (() -> Void)?

    init(loadInventory: @escaping () throws -> [Endpoint]) {
        self.loadInventory = loadInventory
        refresh()
    }

    private func choice(_ identity: Identity?) -> Headset? {
        guard let identity else { return nil }
        return headsets.first { Identity($0) == identity }
    }

    var firstChoice: Headset? { choice(firstIdentity) }
    var secondChoice: Headset? { choice(secondIdentity) }
    var canContinue: Bool { firstChoice != nil && secondChoice != nil && firstIdentity != secondIdentity }

    var reason: String {
        if !feedback.isEmpty { return feedback }
        if isMissing(1) && isMissing(2) {
            return "Reconnect both pairs or choose other headphones."
        }
        if isMissing(1) { return "Reconnect Listener 1’s headphones or pick another pair." }
        if isMissing(2) { return "Reconnect Listener 2’s headphones or pick another pair." }
        if headsets.isEmpty { return "Connect two pairs of Bluetooth headphones to your Mac." }
        if headsets.count == 1 && !canContinue {
            return "Connect a second pair of Bluetooth headphones."
        }
        if !canContinue { return "Use the menus above to pick two different pairs." }
        return ""
    }

    private func update(_ body: (inout State) -> Void) {
        var next = state
        body(&next)
        guard next != state else { return }
        // Keep the last visible name for a missing role, never as a selection or a saved preference.
        func missingName(_ identity: Identity?, old: Identity?, previous: String?) -> String? {
            guard let identity, identity == old,
                  !next.headsets.contains(where: { Identity($0) == identity }) else { return nil }
            return choice(identity).map(label) ?? previous
        }
        next.firstMissingName = missingName(next.firstIdentity, old: firstIdentity,
                                            previous: state.firstMissingName)
        next.secondMissingName = missingName(next.secondIdentity, old: secondIdentity,
                                             previous: state.secondMissingName)
        state = next
        onChange?()
    }

    private func apply(_ devices: [Endpoint], to state: inout State) {
        state.headsets = ListeningSelection.eligible(devices)
        state.feedback = ""
        // Never replace an assigned identity, even when it is temporarily absent.
        if state.headsets.count <= 2 {
            for headset in state.headsets {
                let identity = Identity(headset)
                guard identity != state.firstIdentity && identity != state.secondIdentity else { continue }
                if state.firstIdentity == nil {
                    state.firstIdentity = identity
                } else if state.secondIdentity == nil {
                    state.secondIdentity = identity
                }
            }
        }
    }

    func refresh() {
        do {
            let devices = try loadInventory()
            update { apply(devices, to: &$0) }
        } catch {
            update {
                $0.headsets = []
                $0.feedback = "Headphones could not be checked. Check Bluetooth and try again."
            }
        }
    }

    func select(_ headset: Headset, for listener: Int) {
        guard listener == 1 || listener == 2,
              headsets.contains(headset) else { return }
        let identity = Identity(headset)
        guard listener == 1 ? identity != secondIdentity : identity != firstIdentity else { return }
        update {
            if listener == 1 { $0.firstIdentity = identity } else { $0.secondIdentity = identity }
            $0.feedback = ""
        }
    }

    func missingName(for listener: Int) -> String? {
        listener == 1 ? state.firstMissingName : state.secondMissingName
    }

    func isMissing(_ listener: Int) -> Bool {
        switch listener {
        case 1: return firstIdentity != nil && firstChoice == nil
        case 2: return secondIdentity != nil && secondChoice == nil
        default: return false
        }
    }

    func swap() {
        guard firstChoice != nil, secondChoice != nil else { return }
        update {
            let first = $0.firstIdentity
            $0.firstIdentity = $0.secondIdentity
            $0.secondIdentity = first
            $0.feedback = ""
        }
    }

    func selection() -> Data? {
        guard canContinue, let firstIdentity, let secondIdentity else { return nil }
        do {
            let devices = try loadInventory()
            let available = ListeningSelection.eligible(devices)
            guard let first = available.first(where: { Identity($0) == firstIdentity }),
                  let second = available.first(where: { Identity($0) == secondIdentity }) else {
                update { apply(devices, to: &$0) }
                return nil
            }
            let data = try ListeningSelection.selection(first, second, devices: devices)
            return data
        } catch {
            update {
                $0.headsets = []
                $0.feedback = "Headphones could not be checked. Check Bluetooth and try again."
            }
            return nil
        }
    }

    func restore(_ data: Data?) {
        guard let data, let saved = try? JSONDecoder().decode(Selection.self, from: data),
              (try? AACPDiagnostic.validate(saved)) != nil else { return }
        update {
            $0.firstIdentity = Identity(input: saved.participantA.inputUID, output: saved.participantA.outputUID)
            $0.secondIdentity = Identity(input: saved.participantB.inputUID, output: saved.participantB.outputUID)
            $0.feedback = ""
        }
    }

    func monitor() async {
        while !Task.isCancelled {
            refresh()
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }
        }
    }

    func label(for headset: Headset) -> String { Self.label(for: headset, among: headsets) }

    nonisolated static func label(for headset: Headset, among headsets: [Headset]) -> String {
        let sameName = headsets.filter { $0.name.localizedCaseInsensitiveCompare(headset.name) == .orderedSame }
        guard sameName.count > 1 else { return headset.name }
        let hash = stableCode(headset.input.uid)
        let short = String(format: "%08llX", hash & 0xFFFF_FFFF)
        let collisions = sameName.filter { stableCode($0.input.uid) & 0xFFFF_FFFF == hash & 0xFFFF_FFFF }
        guard collisions.count > 1 else { return "\(headset.name) · \(short)" }
        let full = String(format: "%016llX", hash)
        let identical = collisions.filter { stableCode($0.input.uid) == hash }.sorted { $0.input.uid < $1.input.uid }
        guard identical.count > 1, let index = identical.firstIndex(of: headset) else {
            return "\(headset.name) · \(full)"
        }
        return "\(headset.name) · \(full)-\(index + 1)"
    }

    nonisolated private static func stableCode(_ value: String) -> UInt64 {
        value.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }
}
