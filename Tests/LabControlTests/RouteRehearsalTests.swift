import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t50RouteRehearsalHiddenIsBlockedWithoutCue() throws {
    let rehearsal = try RouteRehearsal.run(hidden: true)
    #expect(rehearsal.synthetic)
    #expect(rehearsal.scenario == "route-hidden")
    #expect(rehearsal.matchedExpectation)
    #expect(rehearsal.initialSnapshot.aInput.state == .hidden)
    #expect(rehearsal.initialSnapshot.aOutput.state == .hidden)
    #expect(rehearsal.initialSnapshot.bInput.state == .visible)
    #expect(rehearsal.initialSnapshot.bOutput.state == .visible)
    #expect(rehearsal.initialSnapshot.bProfile == .media)
    #expect(rehearsal.initialSnapshot.bIsDefaultOutput == true)
    #expect(rehearsal.report.reason == "hiddenA")
    #expect(!rehearsal.report.ready)
    #expect(rehearsal.report.snapshot.aInput.state == .hidden)
    #expect(rehearsal.report.snapshot.aOutput.state == .hidden)
    #expect(rehearsal.report.cueSeconds == nil)
    #expect(rehearsal.cueCount == 0)
}

@Test func t50RouteRehearsalWaitsForPhysicalBThenAcceptsDefaultChange() throws {
    let rehearsal = try RouteRehearsal.run(hidden: false)
    #expect(rehearsal.scenario == "route-staged")
    #expect(rehearsal.matchedExpectation)
    #expect(rehearsal.initialSnapshot.aInput.state == .absent)
    #expect(rehearsal.initialSnapshot.aOutput.state == .absent)
    #expect(rehearsal.initialSnapshot.bInput.state == .visible)
    #expect(rehearsal.initialSnapshot.bOutput.state == .visible)
    #expect(rehearsal.initialSnapshot.bProfile == .virtual)
    let cue = try #require(rehearsal.report.cueSeconds)
    #expect(cue >= 3.5)
    #expect(rehearsal.cueCount == 1)
    #expect(rehearsal.report.elapsedSeconds - cue >= 1.1 - 1e-9)
    #expect(rehearsal.report.reason == "ready")
    #expect(rehearsal.report.ready)
    #expect(rehearsal.report.snapshot.ready)
    #expect(rehearsal.report.snapshot.bIsDefaultOutput == false)
}

@Test func t50RouteRehearsalReportsOmitIdentifiers() throws {
    for hidden in [true, false] {
        let data = try JSONEncoder().encode(RouteRehearsal.run(hidden: hidden))
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("AA-BB-CC"))
        #expect(!text.contains(":input"))
        #expect(!text.contains(":output"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let report = try #require(json["report"] as? [String: Any])
        for snapshot in [json["initialSnapshot"], report["snapshot"]] {
            let roles = try #require(snapshot as? [String: Any])
            for role in ["aInput", "aOutput", "bInput", "bOutput"] {
                let endpoint = try #require(roles[role] as? [String: Any])
                #expect(endpoint["id"] == nil)
                #expect(endpoint["uid"] == nil)
                #expect(endpoint["name"] == nil)
            }
        }
        if hidden { #expect(report["cueSeconds"] == nil) }
    }
}
