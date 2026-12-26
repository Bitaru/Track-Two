import ConversationCore
import Foundation
import Testing
@testable import LabControl

@MainActor private final class QuietNativeWorker {
    var requests: [TrackTwoApp.StartRequest] = []
    var store: RunStore?
    var channel: TrackTwoSessionChannel?
    private var completion: AsyncStream<RunResult>.Continuation?

    func launch(_ request: TrackTwoApp.StartRequest, admitted: @escaping @Sendable (TrackTwoSessionChannel) -> Void)
        async -> Result<RunResult, Error> {
        requests.append(request)
        do {
            let store = try RunStore.create(directory: request.directory, command: "listen", selectionJSON: request.pair,
                                            inventory: nil, build: Data(), durationSeconds: request.duration.rawValue,
                                            trackTwoStart: request.start)
            self.store = store
            try request.cancellation.arm(directory: request.directory)
            let channel = TrackTwoSessionChannel(store: store)
            self.channel = channel
            let (results, completion) = AsyncStream<RunResult>.makeStream()
            self.completion = completion
            admitted(channel)
            for await result in results { return .success(result) }
            return .failure(CancellationError())
        } catch { return .failure(error) }
    }

    func update(conversation: Bool = false, changing: Bool? = nil, acknowledged: UUID? = nil,
                permissionRequest: UUID? = nil, permission: PermissionSnapshot.Status? = nil,
                rejected: UUID? = nil) throws {
        try #require(channel).publishStatus(.init(started: true, conversation: conversation, changing: changing,
                                                  stopping: false, acknowledgedMode: acknowledged,
                                                  permissionRequest: permissionRequest, microphoneStatus: permission,
                                                  rejectedMode: rejected))
    }

    func finish(_ outcome: RunOutcome, reason: String, started: Bool, exit: TrackTwoSession.Exit? = nil) throws {
        let store = try #require(store)
        let receipt = TrackTwoReceipt(runID: store.request.runID, started: started, exit: exit)
        try JSONEncoder().encode(receipt).write(to: store.directory.appendingPathComponent(TrackTwoReceipt.filename))
        completion?.yield(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                     complete: true, outcome: outcome, limitations: [reason]))
        completion?.finish()
    }
}

@MainActor private final class QuietNativePermission {
    var status: PermissionSnapshot.Status = .notDetermined
    var asks = 0
    private var prompt: CheckedContinuation<PermissionSnapshot.Status, Never>?

    func read() -> PermissionSnapshot { .init(status: status, nextAction: "") }

    func ask() async -> PermissionSnapshot {
        asks += 1
        let response = await withCheckedContinuation { prompt = $0 }
        return .init(status: response, nextAction: "")
    }

    func respond(_ status: PermissionSnapshot.Status) {
        self.status = status
        prompt?.resume(returning: status)
        prompt = nil
    }
}

@MainActor private final class QuietNativeFixture {
    let suite = "quiet-native-\(UUID().uuidString)"
    let defaults: UserDefaults
    let worker = QuietNativeWorker()
    let permission = QuietNativePermission()
    var devices = t61Devices(["Alex’s AirPods Pro", "Sam’s AirPods"])
    lazy var app = TrackTwoApp(defaults: defaults, loadInventory: { [unowned self] in devices },
                               readPermission: permission.read, askPermission: permission.ask,
                               launch: worker.launch)

    init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }

    func cleanUp() {
        permission.respond(.unknown)
        worker.requests.forEach { try? FileManager.default.removeItem(at: $0.directory) }
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor private func awaitNativeState(_ condition: () -> Bool, source: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition(), sourceLocation: source)
}

@Test(arguments: [[1], [3], [1, 3]])
@MainActor func t62PlaybackOnlyPairsNeverRequestAMicrophone(otherOutputs: [Int]) async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    // Even headphones named "AirPods" may not be AirPods.
    for index in otherOutputs { fixture.devices[index].headsetFamily = .other }
    let app = fixture.app
    let model = try #require(app.model)
    #expect(model.canStart && !model.supportsConversation && model.microphoneInstruction == nil)
    app.requestConversation(true)
    #expect(!model.requestingMicrophone && !model.conversation)
    app.startSharing()
    try await awaitNativeState { fixture.worker.channel != nil }
    #expect(fixture.worker.requests.first?.start.conversation == false)
    try fixture.worker.update()
    try await awaitNativeState { model.phase == .listening }
    app.requestConversation(true)
    #expect(model.approved?.conversation == false && model.changingConversation == nil)
    #expect(fixture.worker.channel?.readCommand()?.mode == nil && fixture.permission.asks == 0)
    try fixture.worker.finish(.cancelled, reason: "Cancelled", started: true)
    try await awaitNativeState { model.canStart }
}

@Test @MainActor func t62ConversationRevalidatesOnlySelectedModelsAtStart() throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    fixture.permission.status = .authorized
    fixture.devices = t61Devices(["First", "Second", "Other"])
    fixture.devices[5].headsetFamily = .other
    let app = fixture.app
    let choices = app.setup.headsets
    app.setup.select(try #require(choices.first { $0.name == "First" }), for: 1)
    app.setup.select(try #require(choices.first { $0.name == "Second" }), for: 2)
    app.requestConversation(true)
    #expect(app.model?.conversation == true)
    fixture.devices[3].headsetFamily = nil
    app.startSharing()
    #expect(fixture.worker.requests.isEmpty)
    let playback = try #require(app.model)
    #expect(playback.canStart && !playback.microphoneAllowed && !playback.conversation)
    fixture.devices[3].headsetFamily = .airPods
    app.setup.refresh()
    #expect(app.model?.microphoneAllowed == true && app.model?.conversation == false)
}

@Test @MainActor func t62QuietNativeReadyStartAndConfirmedStop() async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    fixture.permission.status = .authorized
    let app = fixture.app
    let model = try #require(app.model)
    let pair = try #require(app.setup.assignedSelection())
    model.setMovieA(0.35)
    model.setPartnerA(0.8)
    model.setMovieB(0.7)
    model.setPartnerB(0.5)
    let gains = model.mix
    // Idle has no deadline to advance. Inventory/visibility refreshes still have no launch side effect.
    for _ in 0..<120 { app.refresh() }
    #expect(app.model === model && model.canStart && fixture.worker.requests.isEmpty)

    model.changeConversation?(true)
    model.startSharing?()
    model.startSharing?()
    #expect(model.phase == .preparing)
    try await awaitNativeState { fixture.worker.channel != nil }
    #expect(fixture.worker.requests.count == 1)
    #expect(fixture.worker.requests.first?.pair == pair && fixture.worker.requests.first?.start.mix == gains)
    #expect(fixture.worker.requests.first?.start.conversation == true)
    #expect(fixture.worker.requests.first?.duration == .standalone)
    try fixture.worker.update(conversation: true)
    try await awaitNativeState { model.phase == .listening }
    model.setMuted(true)
    try await awaitNativeState { fixture.worker.channel?.readCommand()?.mix.muted == true }
    #expect(model.approved?.conversation == true)

    model.stop()
    app.startSharing()
    #expect(model.stopped && !model.canStart && model.phase == .listening)
    #expect(fixture.worker.requests.count == 1)
    try fixture.worker.finish(.cancelled, reason: "Listening cancelled.", started: true, exit: .stop)
    try await awaitNativeState { model.canStart }
    #expect(app.mode == .idle && app.model === model && !model.conversation)
    #expect(app.setup.assignedSelection() == pair && model.mix == gains)
    app.refresh()
    #expect(fixture.worker.requests.count == 1)
}

@Test @MainActor func t62QuietNativeCancelDuringPreparationDoesNotAdmitAnotherStart() async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    let model = try #require(app.model)
    app.startSharing()
    model.stop()
    app.startSharing()
    #expect(model.phase == .preparing && model.stopped && !model.canStart)
    try await awaitNativeState { model.canStart }
    let request = try #require(fixture.worker.requests.first)
    #expect(fixture.worker.requests.count == 1 && fixture.worker.channel == nil)
    #expect(!FileManager.default.fileExists(atPath: request.directory.path))
    #expect(app.mode == .idle && app.model === model)
}

@Test @MainActor func t62QuietNativeRetryRevalidatesAndUnknownReleaseBlocksStart() async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    app.startSharing()
    try await awaitNativeState { fixture.worker.channel != nil }
    try fixture.worker.update()
    try await awaitNativeState { app.model?.phase == .listening }
    let pair = fixture.devices
    fixture.devices = Array(pair.prefix(2))
    try fixture.worker.finish(.failed, reason: ListeningSelection.Feedback.reconnect, started: true)
    try await awaitNativeState { app.mode == .interrupted && !app.setup.canContinue }
    app.startSharing()
    #expect(fixture.worker.requests.count == 1)

    fixture.devices = pair
    app.refresh()
    #expect(app.setup.canContinue && app.mode == .interrupted && fixture.worker.requests.count == 1)
    app.startSharing()
    try await awaitNativeState { fixture.worker.requests.count == 2 }
    #expect(fixture.worker.requests.last?.start.conversation == false)
    try fixture.worker.finish(.error, reason: Controller.listenReleaseFailure, started: true)
    try await awaitNativeState { app.mode == .uncertain }
    app.refresh()
    app.startSharing()
    #expect(app.mode == .uncertain && fixture.worker.requests.count == 2)
}

@Test @MainActor func t62QuietNativeReplacementAfterInterruptionReturnsToSetupWithoutRetry() async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    app.startSharing()
    try await awaitNativeState { fixture.worker.channel != nil }
    try fixture.worker.update()
    try await awaitNativeState { app.model?.phase == .listening }
    fixture.devices = t61Devices(["Alex’s AirPods Pro", "Sam’s AirPods", "New AirPods"])
    fixture.devices.removeSubrange(2..<4)
    try fixture.worker.finish(.failed, reason: ListeningSelection.Feedback.reconnect, started: true)
    try await awaitNativeState { app.mode == .interrupted && !app.setup.canContinue }
    let replacement = try #require(app.setup.headsets.first { $0.name == "New AirPods" })
    app.setup.select(replacement, for: 2)
    #expect(app.mode == .idle && app.model?.canStart == true && fixture.worker.requests.count == 1)
    #expect(app.setup.secondChoice?.name == "New AirPods")
}

@Test @MainActor func t62QuietNativePermissionGrantContinuesOnlyOriginatingAction() async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    let model = try #require(app.model)
    app.requestConversation(true)
    app.requestConversation(true)
    try await awaitNativeState { fixture.permission.asks == 1 }
    #expect(model.requestingMicrophone && model.phase == .ready)
    fixture.permission.respond(.authorized)
    try await awaitNativeState { model.conversation }
    #expect(model.approved == nil && fixture.worker.requests.isEmpty)

    app.requestConversation(false)
    fixture.permission.status = .notDetermined
    app.startSharing()
    try await awaitNativeState { fixture.worker.channel != nil }
    try fixture.worker.update()
    try await awaitNativeState { model.phase == .listening }
    app.requestConversation(true)
    try await awaitNativeState { fixture.worker.channel?.readCommand()?.mode?.enabled == true }
    let requested = try #require(fixture.worker.channel?.readCommand()?.mode)
    #expect(model.approved?.conversation == false && model.changingConversation == true)
    #expect(fixture.permission.asks == 1) // The launcher didn't prompt for the active worker.
    try fixture.worker.update(permissionRequest: requested.id, permission: .notDetermined)
    try await awaitNativeState { model.requestingMicrophone }
    #expect(model.approved?.conversation == false && model.changingConversation == nil)
    try fixture.worker.update(conversation: true, acknowledged: requested.id, permission: .authorized)
    try await awaitNativeState { model.approved?.conversation == true }
    #expect(model.changingConversation == nil && fixture.worker.requests.count == 1)

    app.requestConversation(false)
    try await awaitNativeState { fixture.worker.channel?.readCommand()?.mode?.enabled == false }
    let off = try #require(fixture.worker.channel?.readCommand()?.mode)
    #expect(model.approved?.conversation == true && model.changingConversation == false)
    try fixture.worker.update(conversation: true, changing: false, acknowledged: off.id)
    model.stop()
    try fixture.worker.update(conversation: false, acknowledged: off.id)
    try fixture.worker.finish(.cancelled, reason: "Listening cancelled.", started: true, exit: .stop)
    try await awaitNativeState { model.canStart }
    #expect(!model.conversation && !model.mix.muted)
}

@Test(arguments: ["withdraw", "replace pair", "sleep", "quit", "stop", "session ends", "cancel live prompt"])
@MainActor func t62QuietNativeRejectsStalePermissionAfterInvalidation(event: String) async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    let model = try #require(app.model)
    let active = ["stop", "session ends", "cancel live prompt"].contains(event)
    if active {
        app.startSharing()
        try await awaitNativeState { fixture.worker.channel != nil }
        try fixture.worker.update()
        try await awaitNativeState { model.phase == .listening }
    }
    app.requestConversation(true)
    if active {
        try await awaitNativeState { fixture.worker.channel?.readCommand()?.mode != nil }
        let request = try #require(fixture.worker.channel?.readCommand()?.mode)
        try fixture.worker.update(permissionRequest: request.id, permission: .notDetermined)
        try await awaitNativeState { model.requestingMicrophone }
    } else {
        try await awaitNativeState { fixture.permission.asks == 1 }
    }
    switch event {
    case "withdraw": app.requestConversation(false)
    case "replace pair": app.setup.swap()
    case "sleep": app.stop(.sleep)
    case "quit": app.stop(.quit)
    case "stop": model.stop()
    case "cancel live prompt": model.cancelMicrophoneRequest?()
    default: try fixture.worker.finish(.cancelled, reason: "Cancelled", started: true)
    }
    try await awaitNativeState { !model.requestingMicrophone }
    fixture.permission.respond(.authorized)
    app.refresh()
    await Task.yield()
    #expect(app.model?.conversation == false && app.model?.changingConversation == nil)
    #expect(fixture.worker.requests.count == (active ? 1 : 0))
    if event == "stop" || event == "cancel live prompt" {
        if event == "cancel live prompt" {
            #expect(fixture.worker.channel?.readCommand()?.mode == nil)
            #expect(model.phase == .listening && !model.stopped)
        }
        try fixture.worker.finish(.cancelled, reason: "Cancelled", started: true)
        try await awaitNativeState { model.canStart }
    }
}

@Test(arguments: [PermissionSnapshot.Status.denied, .restricted, .unknown])
@MainActor func t62QuietNativeUnavailableMicrophoneLeavesPlaybackAvailable(status: PermissionSnapshot.Status) async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    let model = try #require(app.model)
    app.requestConversation(true)
    try await awaitNativeState { fixture.permission.asks == 1 }
    fixture.permission.respond(status)
    try await awaitNativeState { model.microphoneStatus == status }
    #expect(model.canStart && !model.conversation && model.microphoneInstruction != nil)
    app.startSharing()
    try await awaitNativeState { fixture.worker.channel != nil }
    #expect(fixture.worker.requests.first?.start.conversation == false)
    try fixture.worker.finish(.cancelled, reason: "Cancelled", started: false)
    try await awaitNativeState { model.canStart }
}

@Test(arguments: [PermissionSnapshot.Status.denied, .authorized])
@MainActor func t62QuietNativeWorkerRejectionDoesNotLookLikeAnIgnoredToggle(
    permission: PermissionSnapshot.Status
) async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    fixture.permission.status = .authorized
    let app = fixture.app
    let model = try #require(app.model)
    app.startSharing()
    try await awaitNativeState { fixture.worker.channel != nil }
    try fixture.worker.update()
    try await awaitNativeState { model.phase == .listening }
    app.requestConversation(true)
    let request = try #require(fixture.worker.channel?.readCommand()?.mode)
    try fixture.worker.update(acknowledged: request.id, permission: permission, rejected: request.id)
    try await awaitNativeState { model.changingConversation == nil }
    app.refresh()
    #expect(model.phase == .listening && model.approved?.conversation == false)
    #expect(model.conversationChangeRejected == (permission == .authorized))
    #expect(model.microphoneStatus == permission)
    #expect(fixture.worker.channel?.readCommand()?.mode == nil)
    try fixture.worker.finish(.cancelled, reason: "Cancelled", started: true)
    try await awaitNativeState { model.canStart }
}

@Test(arguments: ["grant", "deny", "cancel before worker polls", "stop", "playback only"])
@MainActor func t62QuietNativeLivePermissionUsesTheCapturingWorker(outcome: String) async throws {
    let directory = TrackTwoRunDirectory.newURL()
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = try #require(t61Setup(["First", "Second"]).selection())
    let start = TrackTwoStart(conversation: false, mix: ListeningMix())
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: nil, build: Data(), durationSeconds: ListeningDuration.standalone.rawValue,
                                    trackTwoStart: start)
    let channel = TrackTwoSessionChannel(store: store)
    let permission = QuietNativePermission()
    let worker = try ListeningPanel.State(nameA: "First", nameB: "Second", microphoneStatus: .notDetermined,
                                          maximumDuration: .standalone, pairKey: store.request.configHash,
                                          supportsConversation: outcome != "playback only",
                                          start: start, channel: channel,
                                          actions: TrackTwoActions(read: permission.read, ask: permission.ask))
    defer { worker.close(); permission.respond(.unknown) }
    worker.model.phase = .listening
    worker.actions.began()
    var changes: [Bool] = []
    worker.requestMode = { enabled, current in changes.append(enabled); return !current }
    let mode = TrackTwoSessionChannel.ModeRequest(id: UUID(), enabled: true)
    try channel.publishCommand(.init(mix: start.mix, mode: mode))
    worker.pump()
    if outcome == "playback only" {
        #expect(channel.readStatus()?.rejectedMode == mode.id)
        #expect(permission.asks == 0 && !worker.model.requestingMicrophone && changes.isEmpty)
        return
    }
    try await awaitNativeState { permission.asks == 1 }
    #expect(changes.isEmpty && channel.readStatus()?.permissionRequest == mode.id)

    if outcome == "cancel before worker polls" {
        try channel.publishCommand(.init(mix: start.mix, mode: nil))
    } else if outcome == "stop" {
        worker.actions.stop(.stop)
    }
    permission.respond(outcome == "deny" ? .denied : .authorized)
    let admitted = outcome == "grant"
    try await awaitNativeState { !worker.model.requestingMicrophone }
    #expect(changes == (admitted ? [true] : []))
    #expect((worker.model.changingConversation == true) == admitted)
    if outcome == "deny" {
        let status = try #require(channel.readStatus())
        #expect(status.acknowledgedMode == mode.id && status.rejectedMode == mode.id)
        #expect(status.microphoneStatus == .denied && !status.conversation)
    }
}

@Test @MainActor func t62QuietNativeRestoresMissingNamesAndRejectsLateReplacement() async throws {
    let fixture = try QuietNativeFixture()
    defer { fixture.cleanUp() }
    let app = fixture.app
    let pair = try #require(app.setup.assignedSelection())
    let saved = try #require(app.setup.secondChoice).name
    fixture.devices = Array(fixture.devices.prefix(2))
    app.startSharing() // Cached names were valid; commit-time inventory is not.
    #expect(fixture.worker.requests.isEmpty && app.model == nil)
    let other = ListeningSetup(defaults: fixture.defaults, loadInventory: { fixture.devices })
    #expect(other.assignedSelection() == pair && other.isMissing(2) && other.missingName(for: 2) == saved)
}
