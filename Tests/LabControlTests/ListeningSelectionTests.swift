import AppKit
import Combine
import ConversationCore
import CoreAudio
import Foundation
import Testing

@testable import LabControl

private func headsetDevices(_ address: String, name: String, base: UInt32) -> [Endpoint] {
    [
        Endpoint(uid: address + ":input", deviceID: base, name: name,
                 transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 1, outputChannels: 0),
        Endpoint(uid: address + ":output", deviceID: base + 1, name: name,
                 transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 0, outputChannels: 2)
    ]
}

@Test func t62ConversationUsesBluetoothModelNotJustAppleVendor() {
    #expect(HeadsetFamily(modelUID: "200f 4c") == .airPods)
    #expect(HeadsetFamily(modelUID: "2027 004C") == .airPods)
    #expect(HeadsetFamily(modelUID: "200A 4C") == .airPods)
    #expect(HeadsetFamily(modelUID: "2003 4c") == .other)
    #expect(HeadsetFamily(modelUID: "200f 1234") == .other)
    for model in ["", "AirPods Pro", "200f", "200f 4c extra", "200f xyz"] {
        #expect(HeadsetFamily(modelUID: model) == nil)
    }
}

@Test @MainActor func t62WorkerDeclinesConversationForMixedPairBeforeOpeningAudio() throws {
    var devices = t61Devices(["AirPods", "MOMENTUM 4"])
    devices[3].headsetFamily = .other
    let setup = ListeningSetup(loadInventory: { devices })
    let selection = try #require(setup.selection())
    let directory = TrackTwoRunDirectory.newURL()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: devices, build: Data("build".utf8),
                                    durationSeconds: ListeningDuration.standalone.rawValue,
                                    trackTwoStart: .init(conversation: true, mix: ListeningMix()))
    let worker = ListeningOperation(store: store, permission: PermissionSnapshot.map(.authorized))
    var result: (RunOutcome, String)?
    _ = try worker.run(inventory: { devices }, timedOut: { false }, cancelled: { false },
                       event: { _, _ in Issue.record("Unexpected audio preparation") },
                       finish: { outcome, reason in result = (outcome, reason); return 0 })
    #expect(result?.0 == .pending)
    #expect(result?.1 == ListeningSelection.Feedback.conversationUnavailable)
}

@Test func t60HeadsetEligibilityAndDuplicates() {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    #expect(ListeningSelection.eligible(first + second).map(\.name) == ["Alex", "Sam"])
    #expect(ListeningSelection.eligible(first + second + [first[0]]).map(\.name) == ["Sam"])
    let duplicateName = headsetDevices("AA-BB-CC-00-00-03", name: "Alex", base: 30)
    let duplicateChoices = ListeningSelection.eligible(first + second + duplicateName)
    #expect(duplicateChoices.map(\.name) == ["Alex", "Alex", "Sam"])
    #expect(ListeningSelection.eligible([first[0]]).isEmpty)
}

@Test func t60HeadsetSelectionAndSavedRoutes() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    let devices = first + second
    let choices = ListeningSelection.eligible(devices)
    let data = try ListeningSelection.selection(choices[1], choices[0], devices: devices)
    let saved = try #require(ListeningSelection.savedIndices(data, headsets: choices, devices: devices))
    #expect(saved.0 == 1 && saved.1 == 0)
    #expect(throws: (any Error).self) {
        try ListeningSelection.selection(choices[0], choices[0], devices: devices)
    }
    #expect(ListeningSelection.savedIndices(data, headsets: choices, devices: first) == nil)
    let changed = headsetDevices("AA-BB-CC-00-00-03", name: "Sam", base: 20)
    #expect(ListeningSelection.savedIndices(data, headsets: ListeningSelection.eligible(first + changed),
                                            devices: first + changed) == nil)
    #expect(ListeningSelection.savedIndices(data, headsets: choices, devices: devices + [second[0]]) == nil)
    let reordered = Array(choices.reversed())
    let restored = try #require(ListeningSelection.savedIndices(data, headsets: reordered, devices: devices))
    #expect(restored.0 == 0 && restored.1 == 1)
    #expect(ListeningSelection.savedIndices(data, headsets: [choices[0]], devices: devices) == nil)
}

@Test func t60MissingListenResultFailsClosedAfterStop() throws {
    let devices = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
        + headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    let choices = ListeningSelection.eligible(devices)
    let selection = try ListeningSelection.selection(choices[0], choices[1], devices: devices)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: devices, build: Data("build".utf8), durationSeconds: 30)
    defer { try? FileManager.default.removeItem(at: directory) }
    for outcome in [RunOutcome.cancelled, .timedOut, .error] {
        let result = Controller.missingResult(store: store, outcome: outcome)
        #expect(result.outcome == .error)
        #expect(ListeningSelection.Feedback.message(for: result.limitations) == Controller.listenReleaseFailure)
    }
}

@Test @MainActor func t60SetupRefreshPreservesIdentityAndRejectsReplacement() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    var devices = first + second
    let setup = ListeningSetup(loadInventory: { devices })
    setup.swap()
    let original = try #require(setup.selection())
    devices = second + first
    setup.refresh()
    #expect(setup.selection() == original)
    devices = first
    #expect(setup.selection() == nil)
    setup.refresh()
    #expect(setup.selection() == nil)
    devices = first + headsetDevices("AA-BB-CC-00-00-03", name: "Sam", base: 30)
    setup.refresh()
    #expect(setup.selection() == nil)
    devices = first + second
    setup.refresh()
    #expect(setup.selection() == original)
    let duplicate = try #require(setup.secondChoice)
    setup.select(duplicate, for: 1)
    #expect(setup.selection() == original)
}

@Test @MainActor func t60SetupDuplicateNamesAndMissingSavedRole() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Alex", base: 20)
    var devices = first + second
    let setup = ListeningSetup(loadInventory: { devices })
    let labels = setup.headsets.map { setup.label(for: $0) }
    #expect(labels.count == 2 && labels[0] != labels[1])
    #expect(labels.allSatisfy { !$0.contains("AA-BB") })
    let saved = try #require(setup.selection())
    devices = second + first
    setup.refresh()
    #expect(setup.headsets.map { setup.label(for: $0) } == labels)
    #expect(setup.selection() == saved)
    devices = first
    let restored = ListeningSetup(loadInventory: { devices })
    restored.restore(saved)
    #expect(restored.firstChoice != nil)
    #expect(restored.secondChoice == nil)
    #expect(restored.reason.contains("Listener 2"))
    #expect(!restored.canContinue)
    devices = first + headsetDevices("AA-BB-CC-00-00-03", name: "Alex", base: 30)
    restored.refresh()
    #expect(restored.secondChoice == nil)
    #expect(restored.selection() == nil)
}

@Test @MainActor func t61AutomaticChoicesAndExplicitSelection() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    let third = headsetDevices("AA-BB-CC-00-00-03", name: "Taylor", base: 30)
    var devices: [Endpoint] = []
    let setup = ListeningSetup(loadInventory: { devices })
    #expect(setup.firstChoice == nil && setup.secondChoice == nil)
    devices = first
    setup.refresh()
    #expect(setup.firstChoice?.name == "Alex" && setup.secondChoice == nil)
    devices += second
    setup.refresh()
    #expect(setup.canContinue)
    #expect(setup.secondChoice?.name == "Sam")

    devices = first + second + third
    let explicit = ListeningSetup(loadInventory: { devices })
    #expect(explicit.firstChoice == nil && explicit.secondChoice == nil)
    explicit.select(try #require(explicit.headsets.first { $0.name == "Taylor" }), for: 1)
    explicit.select(try #require(explicit.headsets.first { $0.name == "Alex" }), for: 2)
    #expect(explicit.canContinue)
    explicit.swap()
    #expect(explicit.firstChoice?.name == "Alex" && explicit.secondChoice?.name == "Taylor")
}

@Test @MainActor func t61MissingReplacementAndStaleChoice() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    let third = headsetDevices("AA-BB-CC-00-00-03", name: "Taylor", base: 30)
    var devices = first + second
    let setup = ListeningSetup(loadInventory: { devices })
    let stale = try #require(setup.secondChoice)
    devices = first + third
    setup.refresh()
    #expect(setup.isMissing(2))
    #expect(setup.missingName(for: 2) == "Sam")
    setup.select(stale, for: 2)
    #expect(setup.isMissing(2))
    setup.select(try #require(setup.firstChoice), for: 2)
    #expect(setup.isMissing(2))
    setup.select(try #require(setup.headsets.first { $0.name == "Taylor" }), for: 2)
    #expect(setup.firstChoice?.name == "Alex" && setup.secondChoice?.name == "Taylor")
    #expect(setup.missingName(for: 2) == nil)
    devices = first + second + third
    setup.refresh()
    #expect(setup.secondChoice?.name == "Taylor")
}

@Test @MainActor func t61SavedAbsentAndAmbiguousReturn() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    let available = ListeningSelection.eligible(first + second)
    let saved = try ListeningSelection.selection(available[1], available[0], devices: first + second)
    var devices: [Endpoint] = []
    let setup = ListeningSetup(loadInventory: { devices })
    setup.restore(saved)
    #expect(setup.isMissing(1) && setup.isMissing(2))
    devices = first + second + [second[0]]
    setup.refresh()
    #expect(setup.isMissing(1) && setup.secondChoice?.name == "Alex")
    devices = first + second
    setup.refresh()
    #expect(setup.firstChoice?.name == "Sam" && setup.secondChoice?.name == "Alex")
    #expect(setup.selection() == saved)
}

@Test @MainActor func t61CommitRevalidatesAndSuppressesUnchangedNotifications() throws {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    let second = headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    var devices = first + second
    let setup = ListeningSetup(loadInventory: { devices })
    var notifications = 0
    setup.onChange = {
        notifications += 1
        _ = setup.selection()
    }
    setup.refresh()
    #expect(notifications == 0)
    devices = first
    #expect(setup.selection() == nil)
    #expect(notifications == 1)
    #expect(setup.isMissing(2))
    setup.refresh()
    #expect(notifications == 1)
    devices = first + second
    setup.refresh()
    #expect(notifications == 2 && setup.canContinue)
}

@Test @MainActor func t61MonitorRefreshesImmediatelyAndCancels() async {
    let first = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
    var devices: [Endpoint] = []
    var reads = 0
    var refreshed: CheckedContinuation<Void, Never>?
    let setup = ListeningSetup(loadInventory: {
        reads += 1
        if let continuation = refreshed {
            refreshed = nil
            continuation.resume()
        }
        return devices
    })
    var notifications = 0
    let subscription = setup.objectWillChange.sink { notifications += 1 }
    devices = first
    var monitor: Task<Void, Never>?
    await withCheckedContinuation { continuation in
        refreshed = continuation
        monitor = Task { await setup.monitor() }
    }
    monitor?.cancel()
    await monitor?.value
    #expect(reads == 2)
    #expect(setup.firstChoice?.name == "Alex")
    #expect(notifications == 1)
    withExtendedLifetime(subscription) {}
}

@Test @MainActor func t61InventoryFailureRecovers() {
    enum Failure: Error { case unavailable }
    let devices = headsetDevices("AA-BB-CC-00-00-01", name: "Alex", base: 10)
        + headsetDevices("AA-BB-CC-00-00-02", name: "Sam", base: 20)
    var failing = false
    let setup = ListeningSetup(loadInventory: {
        if failing { throw Failure.unavailable }
        return devices
    })
    failing = true
    setup.refresh()
    #expect(!setup.canContinue && !setup.reason.contains("Refresh"))
    failing = false
    setup.refresh()
    #expect(setup.canContinue && setup.reason.isEmpty)
}

@Test func t60FeedbackRejectsUntrustedMessages() {
    let feedback = ListeningSelection.Feedback.self
    #expect(feedback.message(for: [feedback.invalidInput]) == feedback.invalidInput)
    #expect(feedback.message(for: [feedback.invalidClock]) == feedback.invalidClock)
    #expect(feedback.invalidInput != feedback.invalidClock)
    #expect(feedback.message(for: ["private device name " + feedback.releaseWarning]) == feedback.releaseRecovery)
    #expect(feedback.message(for: [feedback.busy, "private " + feedback.releaseWarning]) == feedback.releaseRecovery)
    #expect(feedback.message(for: [feedback.startTimeout]) == feedback.startTimeoutRecovery)
    #expect(feedback.message(for: [Controller.listenReleaseFailure]) == Controller.listenReleaseFailure)
    let forged = feedback.busy + " private device name"
    #expect(feedback.message(for: [forged]) != forged)
    let suffixForgery = feedback.releaseWarning + " private device name"
    #expect(feedback.message(for: [suffixForgery]) != suffixForgery)
    #expect(feedback.message(for: ["private device name"]) != "private device name")
}
