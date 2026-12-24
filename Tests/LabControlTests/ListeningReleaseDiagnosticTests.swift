import Testing

@testable import LabControl

@Test func t62MovedReleaseRejectsMultipleStableExternalOwners() throws {
    let fixture = ReleaseFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.routes()
    try fixture.matchedMove(routes)
    fixture.busy = [13]
    fixture.processes = [
        fixture.process(1, false, []), fixture.process(2, true, [13]), fixture.process(3, true, [13])
    ]
    #expect(throws: SilentRoutes.Blocked.busy) {
        try fixture.continuingWait(fixture.injected, routes: routes)
    }
    #expect(fixture.events.contains { $0.contains("reason=multipleOwners") })
}

@Test func t62ReleaseDiagnosticAttributesObservedFailures() throws {
    for variant in 0..<5 {
        let fixture = ReleaseFixture()
        let routes = try fixture.routes()
        fixture.busy = [12]
        fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [12])]
        switch variant {
        case 0: fixture.processes = []
        case 1: fixture.processes = [fixture.process(1, true, [12]), fixture.process(2, true, [12])]
        case 2: fixture.busy = [10, 12, 13]
        case 3: fixture.rates[12] = 44100
        default: fixture.readDelay = 0.1
        }
        #expect(throws: SilentRoutes.Blocked.busy) { try fixture.continuingWait(fixture.injected, routes: routes) }
        let diagnostic = try #require(fixture.events.last { $0.hasPrefix("releaseDiagnostic:") })
        #expect(diagnostic.contains("samples="))
        #expect(diagnostic.contains("maxGap="))
        #expect(diagnostic.contains("maxRead="))
        checkReleaseDiagnostic(diagnostic, variant: variant)
    }
}

@Test func t62ReleaseDiagnosticDistinguishesInputFormatAndOldOutput() throws {
    for oldOutput in [false, true] {
        let fixture = ReleaseFixture()
        fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
        let routes = try fixture.routes()
        try fixture.matchedMove(routes)
        fixture.busy = [oldOutput ? 12 : 13]
        fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [13])]
        if !oldOutput { fixture.rates[10] = 44100 }
        #expect(throws: SilentRoutes.Blocked.busy) {
            try fixture.continuingWait(fixture.injected, routes: routes)
        }
        let diagnostic = try #require(fixture.events.last { $0.hasPrefix("releaseDiagnostic:") })
        #expect(diagnostic.contains("currentDefault=bOutput"))
        if oldOutput {
            #expect(diagnostic.contains("reason=oldOutputAfterMatchedMove"))
            #expect(diagnostic.contains("format=none "))
        } else {
            #expect(diagnostic.contains("format=aInput "))
        }
    }
}

private func checkReleaseDiagnostic(_ diagnostic: String, variant: Int) {
    switch variant {
    case 0: #expect(diagnostic.contains("unknown=true"))
    case 1: #expect(diagnostic.contains("worker=true"))
    case 2:
        #expect(diagnostic.contains("busy=aInput,aOutput,bOutput"))
    case 3: #expect(diagnostic.contains("format=aOutput "))
    default: #expect(diagnostic.contains("maxRead=0."))
    }
}
