import Foundation

func wakeIdentityMatches(
    _ initial: RecoveryBinding, _ fresh: RecoveryBinding,
    before: RecoveryDefaultRoles, after: RecoveryDefaultRoles
) -> [RecoveryRoleMatch]? {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    guard let freshDefaults = fresh.defaults else { return nil }
    var matches: [RecoveryRoleMatch] = []
    var uids = Set<String>()
    for (index, role) in roles.enumerated() {
        guard let original = initial.endpoints[role], let current = fresh.endpoints[role],
            !original.uid.isEmpty, original.uid == current.uid, uids.insert(original.uid).inserted,
            original.transport == current.transport, original.isBluetooth, current.isBluetooth,
            original.deviceID > 1, current.deviceID > 1,
            index < 2 ? original.inputChannels == 1 && current.inputChannels == 1
                : original.outputChannels > 0 && current.outputChannels > 0
        else { return nil }
        matches.append(.init(beforeID: original.deviceID, afterID: current.deviceID))
    }
    guard Set(matches.map(\.beforeID)).count == roles.count,
        Set(matches.map(\.afterID)).count == roles.count
    else { return nil }
    let pair = before.microphone == .pairA ? 0 : 1
    guard freshDefaults.input == matches[pair].afterID,
        freshDefaults.output == matches[pair + 2].afterID,
        freshDefaults.systemOutput > 1,
        !matches.contains(where: { $0.afterID == freshDefaults.systemOutput }),
        before.allowsAlertFallback(to: after)
    else { return nil }
    return matches
}
