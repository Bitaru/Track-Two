import Foundation
import Testing
@testable import LabControl

@Test func permissionMappingNeverSilentlyGrants() throws {
    let cases: [(PermissionSnapshot.AuthorizationState, PermissionSnapshot.Status)] = [
        (.notDetermined, .notDetermined),
        (.denied, .denied),
        (.restricted, .restricted),
        (.authorized, .authorized),
        (.unknown, .unknown)
    ]
    for (state, expected) in cases {
        let snapshot = PermissionSnapshot.map(state)
        #expect(snapshot.status == expected)
        #expect(!snapshot.nextAction.isEmpty)
        let decoded = try JSONDecoder().decode(PermissionSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded == snapshot)
    }
}

@Test func onlyAuthorizeRequestsPermission() throws {
    let snapshot = PermissionSnapshot.map(.authorized)
    for command in ["doctor", "permission", "authorize"] {
        var statuses = 0
        var requests = 0
        let result = try Worker.selectPermission(command: command, status: {
            statuses += 1
            return snapshot
        }, request: {
            requests += 1
            return snapshot
        })
        #expect(result == snapshot)
        #expect(statuses == (command == "authorize" ? 0 : 1))
        #expect(requests == (command == "authorize" ? 1 : 0))
    }
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.selectPermission(command: "other", status: { snapshot }, request: { snapshot })
    }
}

@Test func permissionCommandsPersistStatusAndMapExitCodes() throws {
    let cases: [(PermissionSnapshot.AuthorizationState, Int32)] = [
        (.authorized, 0), (.notDetermined, 3), (.denied, 3), (.restricted, 3), (.unknown, 3)
    ]
    for command in ["doctor", "permission", "authorize"] {
        for (state, expectedCode) in cases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try RunStore.create(directory: directory, command: command, selectionJSON: nil,
                                            inventory: nil, build: Data("build".utf8), durationSeconds: 1)
            var clock: TimeInterval = 0
            let snapshot = PermissionSnapshot.map(state)
            let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock },
                                          sleep: { clock += $0 }, acquire: { {} }, collect: {
                #expect(command == "doctor")
                return Data("{}".utf8)
            }, collectPermission: { selectedCommand, _, _ in
                #expect(selectedCommand == command)
                return snapshot
            })
            #expect(code == (command == "doctor" ? 0 : expectedCode))
            let persisted = try JSONDecoder().decode(PermissionSnapshot.self,
                from: Data(contentsOf: directory.appendingPathComponent("permission.json")))
            #expect(persisted == snapshot)
        }
    }
}

@Test func unbundledPermissionStatusRejectsDirectInvocation() throws {
    #expect(throws: RunContractError.invalidIdentity) {
        try PermissionSnapshot.status()
    }
}

@Test func unbundledPermissionRequestRejectsDirectInvocation() async throws {
    await #expect(throws: RunContractError.invalidIdentity) {
        try await PermissionSnapshot.request()
    }
}
