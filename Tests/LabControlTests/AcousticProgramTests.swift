import ConversationCore
import Testing

@Test func t50AcousticCanonicalPrograms() throws {
    for (direction, expectedDirection) in [("ab", VoiceDirection.aToB), ("ba", .bToA)] {
        for (series, normalCount, duration) in [("pilot", 4, 36.0), ("measure", 36, 132.0)] {
            let command = "bridge-acoustic-\(direction)-\(series)"
            let program = try #require(AcousticProgram(direction: direction, series: series))
            #expect(AcousticProgram(command: command) == program)
            #expect(program.command == command)
            #expect(program.direction == expectedDirection)
            #expect(program.series.rawValue == series)
            #expect(program.duration == duration)
            #expect(program.total == normalCount + 8)
            #expect(program.count(.muted) == 4)
            #expect(program.count(.normal) == normalCount)
            #expect(program.count(.shifted) == 4)
            #expect(program.seconds(.muted) == 12)
            #expect(program.seconds(.normal) == Double(normalCount) * 3)
            #expect(program.seconds(.shifted) == 12)
            #expect(program.block(at: -1) == nil)
            #expect(program.block(at: program.total) == nil)
            #expect(
                (0..<program.total).map { program.block(at: $0) } == Array(repeating: .muted, count: 4)
                    + Array(repeating: .normal, count: normalCount) + Array(repeating: .shifted, count: 4))
        }
    }
    #expect(AcousticProgram.Block.allCases == [.muted, .normal, .shifted])
    #expect(AcousticProgram.interval == 3)
    #expect(AcousticProgram.shiftMilliseconds == 100)
}

@Test func t50AcousticRejectsNoncanonicalCommands() {
    for command in [
        "", "bridge", "bridge-acoustic-ab", "bridge-acoustic-ab-pilot-extra",
        "bridge-acoustic-AB-pilot", " bridge-acoustic-ab-pilot", "bridge-acoustic-ab-pilot\n"
    ] {
        #expect(AcousticProgram(command: command) == nil)
    }
    for direction in ["", "AB", "both", " ab", "ab\n"] {
        #expect(AcousticProgram(direction: direction, series: "pilot") == nil)
    }
    for series in ["", "Pilot", "measure ", "other"] {
        #expect(AcousticProgram(direction: "ab", series: series) == nil)
    }
}
