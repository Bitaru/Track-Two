import Combine
import ConversationCore
import Foundation

@MainActor final class ListeningSetup: ObservableObject {
    typealias Headset = ListeningSelection.Headset

    private struct Identity: Codable, Equatable {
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

    private struct Assignments: Codable, Equatable {
        var firstIdentity: Identity?
        var secondIdentity: Identity?
        var firstName: String?
        var secondName: String?
    }

    private struct State: Equatable {
        var assignments = Assignments()
        var feedback = ""
        var headsets: [Headset] = []
    }

    private static let assignmentKey = "trackTwo.listenerAssignments"
    private let defaults: UserDefaults?
    private let loadInventory: () throws -> [Endpoint]
    @Published private var state = State()
    private var firstIdentity: Identity? { state.assignments.firstIdentity }
    private var secondIdentity: Identity? { state.assignments.secondIdentity }
    var headsets: [Headset] { state.headsets }
    var inventoryUnavailable: Bool { !state.feedback.isEmpty }
    var onChange: (() -> Void)?

    init(defaults: UserDefaults? = nil, loadInventory: @escaping () throws -> [Endpoint]) {
        self.defaults = defaults
        self.loadInventory = loadInventory
        if let data = defaults?.data(forKey: Self.assignmentKey),
           let saved = try? JSONDecoder().decode(Assignments.self, from: data) {
            state.assignments = saved
        } else {
            restore(defaults?.data(forKey: "listeningHeadsets"))
        }
        refresh()
    }

    private func choice(_ identity: Identity?) -> Headset? {
        guard let identity else { return nil }
        return headsets.first { Identity($0) == identity }
    }

    var firstChoice: Headset? { choice(firstIdentity) }
    var secondChoice: Headset? { choice(secondIdentity) }
    var canContinue: Bool { firstChoice != nil && secondChoice != nil && firstIdentity != secondIdentity }
    var supportsConversation: Bool {
        HeadsetFamily.supportsConversation(firstChoice?.output.headsetFamily, secondChoice?.output.headsetFamily)
    }

    var reason: String {
        if inventoryUnavailable { return state.feedback }
        if isMissing(1) && isMissing(2) {
            return "Reconnect both pairs or choose other headphones."
        }
        if isMissing(1) { return "Reconnect Listener 1’s headphones or pick another pair." }
        if isMissing(2) { return "Reconnect Listener 2’s headphones or pick another pair." }
        if headsets.isEmpty { return "Connect two pairs of Bluetooth headphones to this Mac." }
        if headsets.count == 1 && !canContinue {
            return "Connect another pair of headphones to listen together."
        }
        if !canContinue { return "Choose two different pairs from the headphone menus." }
        return ""
    }

    private func update(_ body: (inout State) -> Void) {
        var next = state
        body(&next)
        guard next != state else { return }
        // Labels are display metadata, never used to resolve a route. Don't keep an old role's
        // label after replacement, or drop a duplicate discriminator merely as its peer disappears.
        func label(_ identity: Identity?) -> String? {
            guard let identity else { return nil }
            let previous = identity == firstIdentity ? state.assignments.firstName
                : (identity == secondIdentity ? state.assignments.secondName : nil)
            guard let headset = next.headsets.first(where: { Identity($0) == identity }) else { return previous }
            let fresh = Self.label(for: headset, among: next.headsets)
            if fresh == headset.name, let previous, previous.hasPrefix(headset.name + " · ") { return previous }
            return fresh
        }
        next.assignments.firstName = label(next.assignments.firstIdentity)
        next.assignments.secondName = label(next.assignments.secondIdentity)
        if let defaults, next.assignments != state.assignments,
           let data = try? JSONEncoder().encode(next.assignments) {
            defaults.set(data, forKey: Self.assignmentKey)
        }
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
                guard identity != state.assignments.firstIdentity && identity != state.assignments.secondIdentity
                else { continue }
                if state.assignments.firstIdentity == nil {
                    state.assignments.firstIdentity = identity
                } else if state.assignments.secondIdentity == nil {
                    state.assignments.secondIdentity = identity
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
            if listener == 1 { $0.assignments.firstIdentity = identity } else { $0.assignments.secondIdentity = identity }
            $0.feedback = ""
        }
    }

    func missingName(for listener: Int) -> String? {
        guard isMissing(listener) else { return nil }
        return listener == 1 ? state.assignments.firstName : state.assignments.secondName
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
            let first = $0.assignments.firstIdentity
            $0.assignments.firstIdentity = $0.assignments.secondIdentity
            $0.assignments.secondIdentity = first
            $0.feedback = ""
        }
    }

    /// The persisted assignment is not an inventory or route check.
    func assignedSelection() -> Data? {
        guard let firstIdentity, let secondIdentity else { return nil }
        return try? ListeningSelection.encode(Selection(schemaVersion: 1,
            participantA: .init(inputUID: firstIdentity.input, outputUID: firstIdentity.output),
            participantB: .init(inputUID: secondIdentity.input, outputUID: secondIdentity.output)))
    }

    func selection() -> Data? {
        guard canContinue, let firstIdentity, let secondIdentity else { return nil }
        do {
            let devices = try loadInventory()
            update { apply(devices, to: &$0) }
            guard let first = choice(firstIdentity), let second = choice(secondIdentity) else { return nil }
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
            $0.assignments.firstIdentity = Identity(input: saved.participantA.inputUID, output: saved.participantA.outputUID)
            $0.assignments.secondIdentity = Identity(input: saved.participantB.inputUID, output: saved.participantB.outputUID)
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

    func label(for headset: Headset) -> String {
        switch Identity(headset) {
        case firstIdentity: return state.assignments.firstName ?? Self.label(for: headset, among: headsets)
        case secondIdentity: return state.assignments.secondName ?? Self.label(for: headset, among: headsets)
        default: return Self.label(for: headset, among: headsets)
        }
    }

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
