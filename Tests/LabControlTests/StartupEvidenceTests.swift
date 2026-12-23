import ConversationCore
import Testing

@testable import LabControl

@Test func t40StartupEvidenceKeepsFirstFailureAndIncident() {
    var state = VoiceRunState()
    state.observe(name: "voiceStage", detail: "inputB")
    state.observe(name: "incident", detail: "route:private")
    state.observe(name: "routeProfileB", detail: "virtual")
    state.observe(name: "startupDefaults", detail: "changing")
    state.observe(name: "routeFailure", detail: "busy")
    state.observe(name: "routeFailure", detail: "identity")
    state.observe(name: "routeProfileB", detail: "voice")
    state.observe(name: "startupDefaults", detail: "builtInAligned")
    state.observe(name: "incident", detail: "cleanup")
    state.observe(name: "cleanupRouteFailure", detail: "read")
    state.observe(name: "cleanupRouteFailure", detail: "format")
    state.observe(name: "recoveryStage", detail: "waitingForIdle")
    state.observe(name: "recoveryDefaults", detail: "changed")
    for result in [state.detail("Bridge failed."), state.recoveryDetail("Recovery failed.")] {
        #expect(result.contains("First incident: route."))
        #expect(result.contains("B profile: virtual to voice."))
        #expect(result.contains("Startup defaults: builtInAligned."))
        #expect(result.contains("Route failure: busy."))
        #expect(result.contains("Cleanup route failure: read."))
        #expect(!result.contains("private"))
        #expect(!result.contains("identity"))
        #expect(!result.contains("format"))
    }
    #expect(state.recoveryDetail("Recovery failed.").contains("Recovery defaults: changed."))
}

@Test func t40StartupEvidenceRejectsUntrustedDetails() {
    var state = VoiceRunState()
    for name in ["routeProfileB", "startupDefaults", "routeFailure", "cleanupRouteFailure"] {
        #expect(state.admitRecoveryEvent(name: name, detail: "voice patient 12345") == nil)
        #expect(state.admitRecoveryEvent(name: name, detail: "12345") == nil)
    }
    #expect(state.admitBridgeDefaults("builtInAligned") == "builtInAligned")
    #expect(state.admitBridgeDefaults("builtInAligned patient 12345") == nil)
    let result = state.recoveryDetail("Stopped.")
    #expect(!result.contains("patient"))
    #expect(!result.contains("12345"))
}

@Test func t40StartupEvidenceAcceptsFiniteValues() {
    let values = [
        "routeProfileB": ["virtual", "voice", "media", "unknown"],
        "startupDefaults": ["changing", "restored", "aligned", "builtInAligned", "unsettled"],
        "routeFailure": ["input", "media", "system", "multiple", "unavailable", "unsettled",
                         "disconnected", "identity", "busy", "format", "quiescing", "read"],
        "cleanupRouteFailure": ["input", "media", "system", "multiple", "unavailable", "unsettled",
                                "disconnected", "identity", "busy", "format", "quiescing", "read"]
    ]
    for (name, choices) in values {
        for choice in choices {
            #expect(VoiceRunState.sanitizedRecoveryEvent(name: name, detail: choice) == choice)
        }
    }
    var state = VoiceRunState()
    state.observe(name: "routeProfileB", detail: "unknown")
    state.observe(name: "routeProfileB", detail: "media")
    #expect(state.detail("Stopped.").contains("B profile: unknown to media."))
}

@Test func t40StartupProbeUsesSharedProfileMapping() {
    #expect(RouteProbe.profileValue(0) == .unknown)
    let probe = StartupRouteProbe(isBuiltIn: { $0 == 42 }, profile: { _ in .unknown })
    #expect(probe.isBuiltIn(42))
    #expect(!probe.isBuiltIn(43))
    #expect(probe.profile(42) == .unknown)
}
