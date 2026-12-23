import Testing

@testable import LabControl

@Test(arguments: ["acceptedSplitAlerts", "acceptedAlertFallback"])
func t40WakeAlertEvidenceSeparatesGenerations(policy: String) {
    var state = VoiceRunState()
    for (name, detail) in [
        ("recoveryStage", "initialWarmup"), ("routeProfileB", "media"), ("routeProfileB", "voice"),
        ("incident", "cleanup"), ("cleanupRouteFailure", "alerts=read selector=42 status=-7"),
        ("recoveryRead", "phase=cleanup role=aInput selector=23 status=-4"),
        ("recoveryDefaults", policy), ("recoveryStage", "verificationWarmup"),
        ("incident", "route"), ("routeFailure", "microphone=missing playback=changed alerts=missing"),
        ("cleanupRouteFailure", "alerts=identity"),
        ("recoveryRead", "phase=cleanup role=bInput selector=24 status=-5")
    ] {
        #expect(state.admitRecoveryEvent(name: name, detail: detail) == detail)
    }
    let detail = state.recoveryDetail("Stopped.")
    #expect(detail.contains("Original incident: cleanup."))
    #expect(detail.contains("Original B profile: media to voice."))
    #expect(!detail.contains("Fresh B profile:"))
    #expect(detail.contains("Fresh incident: route."))
    #expect(detail.contains("Fresh route failure: microphone=missing playback=changed alerts=missing."))
    #expect(detail.contains("Original cleanup route failure: alerts=read selector=42 status=-7."))
    #expect(detail.contains("Fresh cleanup route failure: alerts=identity."))
    #expect(detail.contains("Original recovery read: phase=cleanup role=aInput selector=23 status=-4."))
    #expect(detail.contains("Fresh recovery read: phase=cleanup role=bInput selector=24 status=-5."))
}

@Test func t40WakeAlertEvidenceRejectsForgedDetails() {
    for name in ["routeFailure", "cleanupRouteFailure"] {
        for detail in ["alerts=identity", "alerts=unverified", "alerts=ineligible",
                       "microphone=changed playback=missing", "alerts=read selector=42 status=-7"] {
            #expect(VoiceRunState.sanitizedRecoveryEvent(name: name, detail: detail) == detail)
        }
        for detail in ["alerts=identity uid=secret", "alerts=identity\nsecret", "microphone=changed ",
                       "playback=changed microphone=missing", "alerts=read selector=042 status=-7",
                       "alerts=read selector=42 status=-0", "alerts=missing alerts=changed"] {
            #expect(VoiceRunState.sanitizedRecoveryEvent(name: name, detail: detail) == nil)
        }
        #expect(VoiceRunState.sanitizedRecoveryEvent(name: name, detail: "unavailable") == "unavailable")
    }
}

@Test func t40WakeAlertEvidenceKeepsLegacyWording() {
    var state = VoiceRunState()
    _ = state.admitRecoveryEvent(name: "recoveryStage", detail: "initialWarmup")
    _ = state.admitRecoveryEvent(name: "routeProfileB", detail: "media")
    _ = state.admitRecoveryEvent(name: "routeProfileB", detail: "voice")
    _ = state.admitRecoveryEvent(name: "incident", detail: "cleanup")
    _ = state.admitRecoveryEvent(name: "recoveryStage", detail: "verificationWarmup")
    let detail = state.recoveryDetail("Stopped.")
    #expect(detail.contains("First incident: cleanup."))
    #expect(detail.contains("B profile: media to voice."))
    #expect(!detail.contains("Original B profile:"))
    #expect(state.wakeAlertAlignmentDetail == nil)
}

@Test func t40WakeAlertEvidenceAlignmentIsLimitedToFreshWarmup() {
    var state = VoiceRunState()
    _ = state.admitRecoveryEvent(name: "startupDefaults", detail: "builtInAligned")
    _ = state.admitRecoveryEvent(name: "recoveryDefaults", detail: "acceptedSplitAlerts")
    #expect(state.wakeAlertAlignmentDetail == nil)
    _ = state.admitRecoveryEvent(name: "recoveryStage", detail: "verificationWarmup")
    _ = state.admitRecoveryEvent(name: "startupDefaults", detail: "builtInAligned")
    #expect(state.wakeAlertAlignmentDetail == "Fresh startup defaults: builtInAligned.")
}
