import ConversationCore
import Foundation
import Testing

@testable import LabControl

// Set INTERCOM_IDENTITY_PANEL_OUTPUT to an existing private directory to opt in.
@Test @MainActor func identityPanelRendersCuesAndStopCancels() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_IDENTITY_PANEL_OUTPUT"],
        !directory.isEmpty
    else { return }

    let output = URL(fileURLWithPath: directory, isDirectory: true)
    let panel = try IdentityPanel()
    defer { panel.close() }

    var renders: [String: Data] = [:]
    for cue in ["quiet", "a", "pause-b", "b", "pause-both", "both", "pause-b", "b", "pause-a", "a"] {
        try panel.show(name: "identityCue", detail: cue)
        let url = output.appendingPathComponent("identity-\(cue).png")
        try panel.render(to: url)
        renders[cue] = try Data(contentsOf: url)
        #expect(!panel.cancelled())
    }
    #expect(renders["pause-a"] == renders["quiet"])
    #expect(renders["pause-b"] != renders["pause-a"])
    #expect(renders["pause-both"] != renders["pause-b"])
    #expect(renders["pause-b"] != renders["b"])
    #expect(renders["pause-both"] != renders["both"])

    panel.pressStopForTesting()
    #expect(panel.cancelled())
    panel.close()

    let invalidPanel = try IdentityPanel()
    defer { invalidPanel.close() }
    do {
        try invalidPanel.show(name: "identityCue", detail: "invalid")
        Issue.record("Invalid cue was accepted")
    } catch IdentityPanel.Problem.invalidCue {
        #expect(invalidPanel.cancelled())
    }
    invalidPanel.close()

    let hiddenPanel = try IdentityPanel()
    hiddenPanel.close()
    do {
        try hiddenPanel.show(name: "identityCue", detail: "a")
        Issue.record("Hidden panel accepted a cue")
    } catch IdentityPanel.Problem.visibilityLost {
        #expect(hiddenPanel.cancelled())
    }

    try orderedPanelRendersPreparationProgressAndStop(output: output)
    try silentPanelsRenderStagesAndStop(output: output)
    try voicePanelsRenderAndRespond(output: output)
}

@MainActor private func silentPanelsRenderStagesAndStop(output: URL) throws {
    var referenceSolo: Data?
    var referenceJoint: Data?
    var referenceStop: Data?
    for order in [StagedOrder.ab, .ba] {
        let direction = order == .ab ? "ab" : "ba"
        let panel = try IdentityPanel(silentOrder: order)
        defer { panel.close() }
        let initialURL = output.appendingPathComponent("silent-\(direction)-initial.png")
        try panel.render(to: initialURL)
        let initial = try Data(contentsOf: initialURL)
        for stage in ["anchor", "baseline", "first", "both", "second", "recovery"] {
            try panel.show(name: "silentStage", detail: stage)
            let url = output.appendingPathComponent("silent-\(direction)-\(stage).png")
            try panel.render(to: url)
            let render = try Data(contentsOf: url)
            if stage == "anchor" {
                #expect(render == initial)
                if let referenceSolo {
                    #expect(render == referenceSolo)
                } else {
                    referenceSolo = render
                }
            } else if let referenceJoint {
                #expect(render == referenceJoint)
            } else {
                referenceJoint = render
            }
            #expect(!panel.cancelled())
        }
        #expect(referenceSolo != referenceJoint)
        panel.pressStopForTesting()
        #expect(panel.cancelled())
        let manualURL = output.appendingPathComponent("silent-\(direction)-manual-stop.png")
        try panel.render(to: manualURL)
        let manualStop = try Data(contentsOf: manualURL)
        try panel.show(name: "stopped", detail: "")
        let stoppedURL = output.appendingPathComponent("silent-\(direction)-stopped.png")
        try panel.render(to: stoppedURL)
        let stopped = try Data(contentsOf: stoppedURL)
        #expect(stopped == manualStop)
        #expect(stopped != referenceSolo)
        #expect(stopped != referenceJoint)
        if let referenceStop {
            #expect(stopped == referenceStop)
        } else {
            referenceStop = stopped
        }
        panel.close()
        try silentPanelFailsClosed(order: order)
    }
}

@MainActor private func silentPanelFailsClosed(order: StagedOrder) throws {
    let invalid = try IdentityPanel(silentOrder: order)
    defer { invalid.close() }
    do {
        try invalid.show(name: "silentStage", detail: "invalid")
        Issue.record("Invalid silent stage was accepted")
    } catch IdentityPanel.Problem.invalidCue {
        #expect(invalid.cancelled())
    }
    invalid.close()

    let hidden = try IdentityPanel(silentOrder: order)
    defer { hidden.close() }
    hidden.close()
    do {
        try hidden.show(name: "silentStage", detail: "anchor")
        Issue.record("Hidden silent panel accepted a stage")
    } catch IdentityPanel.Problem.visibilityLost {
        #expect(hidden.cancelled())
    }
}

@MainActor private func orderedPanelRendersPreparationProgressAndStop(output: URL) throws {
    var renders: [String: Data] = [:]
    for order in [StagedOrder.ab, .ba] {
        let panel = try IdentityPanel(order: order)
        defer { panel.close() }
        let direction = order == .ab ? "ab" : "ba"
        for (name, detail, suffix) in [
            ("anchor", "", "anchor"),
            ("join", "", "join"),
            ("stagedProgress", "0", "progress-0"),
            ("stagedProgress", "60", "progress-60"),
            ("stopped", "", "stopped")
        ] {
            try panel.show(name: name, detail: detail)
            let key = "\(direction)-\(suffix)"
            let url = output.appendingPathComponent("staged-\(key).png")
            try panel.render(to: url)
            renders[key] = try Data(contentsOf: url)
            #expect(!panel.cancelled())
        }
        panel.pressStopForTesting()
        #expect(panel.cancelled())
        panel.close()
    }

    for suffix in ["anchor", "join", "progress-0", "progress-60"] {
        #expect(renders["ab-\(suffix)"] != renders["ba-\(suffix)"])
    }
    #expect(renders["ab-progress-0"] != renders["ab-progress-60"])
    #expect(renders["ba-progress-0"] != renders["ba-progress-60"])

    for detail in ["", "-1", "61", "1.5", "01", " 1", "invalid"] {
        let panel = try IdentityPanel(order: .ab)
        do {
            try panel.show(name: "stagedProgress", detail: detail)
            Issue.record("Invalid progress was accepted: \(detail)")
        } catch IdentityPanel.Problem.invalidCue {
            #expect(panel.cancelled())
        }
        panel.close()
    }
}
