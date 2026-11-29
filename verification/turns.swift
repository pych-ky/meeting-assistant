import Foundation

private struct TurnFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let old = "最初の質問ですか？"
private let new = "別の話題について伺えますか？"
private let oldReply = "最初の質問への返事です。"
private let newReply = "別の話題についてお話しします。"
private let waitingText = "確認しながら作業を進めています。"
private let slowQuestion = "遅い応答の試験ですか？"

private actor MockReply {
    var requested: [String] = []
    var returned: [String] = []

    func reply(_ data: Data, purpose: String) async throws -> Data {
        guard purpose == "reply",
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let question = body["question"] as? String else {
            throw TurnFailure("Unexpected model request")
        }
        requested.append(question)
        if question == slowQuestion { try await Task.sleep(for: .seconds(8)) }
        let delay: Duration = question == old ? .milliseconds(150) : .milliseconds(25)
        await Task.detached {
            try? await Task.sleep(for: delay)
        }.value
        returned.append(question)
        return try JSONSerialization.data(withJSONObject: [
            "action": question == waitingText ? "wait" : "reply", "mode": "conversation",
            "text": question == old ? oldReply : newReply,
            "sourceIDs": [String](), "supportingQuote": "",
        ])
    }
}

@MainActor
private final class TurnScenario {
    let model = MockReply()
    let turn: Turn
    let displayLog: URL
    let initialDisplays: Int
    var revision = SpeechRevision()
    var finals: [SpeechPiece] = []
    var finalRequests: [Int64] = []
    let anchor = ContinuousClock.now
    var position: Int64 = 0

    private static let voiced = [Int16](repeating: 1000, count: CaptureFrame.block)
    private static let quiet = [Int16](repeating: 0, count: CaptureFrame.block)

    init(terminal: Terminal, displayLog: URL) {
        self.displayLog = displayLog
        initialDisplays = Self.displays(displayLog).count
        let mock = model
        let engine = ModelEngine(testEndpoint: URL(string: "http://127.0.0.1/unused")!, localMock: {
            try await mock.reply($0, purpose: $1)
        })
        turn = Turn(engine: engine, choice: .local, snapshot: nil, terminal: terminal)
        turn.requestFinal = { [weak self] frame in self?.finalRequests.append(frame) }
    }

    func emit(_ milliseconds: Int, microphone: Bool = false, zoom: Bool = false, echoOnly: Bool = false) async throws {
        for _ in 0..<(milliseconds / 20) {
            let block = CaptureFrame(
                start: position, microphone: microphone ? Self.voiced : Self.quiet,
                zoom: zoom ? Self.voiced : Self.quiet, echoOnly: echoOnly
            )
            position += Int64(CaptureFrame.block)
            try await Task.sleep(until: anchor + .milliseconds(position / 48), clock: .continuous)
            turn.audio(block, anchor: anchor)
            turn.tick()
        }
    }

    func recognize(_ text: String?, start: Int64 = 0, end: Int64? = nil, through: Int64 = 0) {
        let piece = text.map { SpeechPiece(start: start, end: end ?? position, text: $0) }
        let final = revision.ingest(piece, through: through)
        finals.append(contentsOf: final)
        turn.recognition(final, revision.pending, through: revision.watermark)
        turn.tick()
    }

    func checkDisplays(_ expected: [String]) throws {
        let actual = Array(Self.displays(displayLog).dropFirst(initialDisplays))
        guard actual == expected else {
            throw TurnFailure("Expected displays \(expected), got \(actual)")
        }
    }

    private static func displays(_ url: URL) -> [String] {
        guard let data = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return data.split(separator: "\n").compactMap { line in
            let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            return event?["text"] as? String
        }
    }
}

@main
struct TurnVerification {
    @MainActor
    static func main() async throws {
        guard let path = ProcessInfo.processInfo.environment["MEETING_TEST_DISPLAYS"] else {
            throw TurnFailure("MEETING_TEST_DISPLAYS is required")
        }
        let log = URL(fileURLWithPath: path)
        let terminal = try Terminal()
        defer {
            terminal.restore()
            TimingTrace.flush()
        }

        try await lateCorrection(terminal: terminal, log: log)
        try await restart(terminal: terminal, log: log)
        try await overlappingVoices(terminal: terminal, log: log)
        try await promotedPartial(terminal: terminal, log: log)
        try await finalizationWaitsForTrailingAudio(terminal: terminal, log: log)
        try await earlyFinalizationRequiresCompleteCoverage(terminal: terminal, log: log)
        try await oldFinalizationAfterRestart(terminal: terminal, log: log)
        try await modelWaitAndDeadline(terminal: terminal, log: log)
        print("PASS 9 turn scenarios")
    }

    @MainActor
    private static func lateCorrection(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize(old, end: end - 960)
        try await caseRun.emit(780)
        guard await caseRun.model.returned == [old], caseRun.finalRequests.isEmpty else {
            throw TurnFailure("The old model result must finish before the delayed correction")
        }
        try caseRun.checkDisplays([])
        caseRun.recognize(new, end: end, through: end)
        try await caseRun.emit(460)
        try caseRun.checkDisplays([newReply])
        print("PASS correction at 780 ms; old result completed and was never displayed")
    }

    @MainActor
    private static func restart(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(180, zoom: true)
        caseRun.recognize(old)
        try await caseRun.emit(360)
        guard await caseRun.model.requested == [old] else {
            throw TurnFailure("The old model request must start before speech restarts")
        }
        try await caseRun.emit(240, zoom: true)
        let end = caseRun.position
        caseRun.recognize(new, end: end, through: end)
        try await caseRun.emit(740)
        guard await caseRun.model.returned.contains(old) else {
            throw TurnFailure("The cancelled model mock must still return the old result")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS speech restart during a request; only the new reply displayed")
    }

    @MainActor
    private static func overlappingVoices(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(180, zoom: true)
        caseRun.recognize(old)
        try await caseRun.emit(340)
        try await caseRun.emit(240, microphone: true, zoom: true)
        caseRun.recognize(old, through: caseRun.position)
        try await caseRun.emit(800)
        try caseRun.checkDisplays([])
        let start = caseRun.position
        try await caseRun.emit(300, microphone: true, zoom: true, echoOnly: true)
        caseRun.recognize(new, start: start, through: caseRun.position)
        try await caseRun.emit(740)
        try caseRun.checkDisplays([newReply])
        print("PASS microphone overlap suppressed a reply; echo alone allowed the following reply")
    }

    @MainActor
    private static func promotedPartial(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize(new)
        try await caseRun.emit(660)
        try caseRun.checkDisplays([])
        caseRun.recognize(nil, through: end)
        try await caseRun.emit(260)
        caseRun.recognize(nil, through: end + 960)
        caseRun.recognize(new, end: end, through: end + 960)
        try await caseRun.emit(180)
        guard caseRun.finals.map(\.text) == [new] else {
            throw TurnFailure("A partial promoted by the watermark must be emitted exactly once")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS watermark promoted one partial without a final-text event or duplicate")
    }

    @MainActor
    private static func finalizationWaitsForTrailingAudio(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize(new, end: end - 960)
        try await caseRun.emit(2_980)
        guard caseRun.finalRequests.isEmpty else {
            throw TurnFailure("Forced finalization must leave room for natural finalization")
        }
        try caseRun.checkDisplays([])
        try await caseRun.emit(40)
        guard caseRun.finalRequests == [end + 144_000 - 960] else {
            throw TurnFailure("Forced finalization must include trailing analyzed audio")
        }
        caseRun.recognize(nil, through: end)
        try await caseRun.emit(260)
        try caseRun.checkDisplays([newReply])
        print("PASS natural finalization window before one forced request")
    }

    @MainActor
    private static func earlyFinalizationRequiresCompleteCoverage(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize("別の話題について", end: end)
        try await caseRun.emit(620)
        guard caseRun.finalRequests.isEmpty else { throw TurnFailure("An incomplete phrase was finalized early") }
        caseRun.recognize(old, end: end - 960)
        try await caseRun.emit(340)
        guard caseRun.finalRequests.isEmpty else { throw TurnFailure("A result before the voice tail was finalized early") }
        caseRun.recognize(new, end: end)
        try await caseRun.emit(280)
        guard caseRun.finalRequests.isEmpty else { throw TurnFailure("A fresh revision was finalized early") }
        try await caseRun.emit(40)
        guard caseRun.finalRequests.count == 1, caseRun.finalRequests[0] >= end else {
            throw TurnFailure("A stable complete result covering the voice tail was not finalized")
        }
        try caseRun.checkDisplays([])
        caseRun.recognize(nil, through: end)
        try await caseRun.emit(260)
        try caseRun.checkDisplays([newReply])
        print("PASS early finalization waits for complete stable text through the voice tail")
    }

    @MainActor
    private static func oldFinalizationAfterRestart(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let oldEnd = caseRun.position
        caseRun.recognize(old)
        try await caseRun.emit(660)
        guard caseRun.finalRequests.count == 1 else {
            throw TurnFailure("The previous turn must have requested early finalization")
        }
        let start = caseRun.position
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize(nil, through: oldEnd)
        try caseRun.checkDisplays([])
        caseRun.recognize(new, start: start, end: end, through: end)
        try await caseRun.emit(760)
        try caseRun.checkDisplays([newReply])
        print("PASS old finalization arriving after speech restarts cannot display the old reply")
    }

    @MainActor
    private static func modelWaitAndDeadline(terminal: Terminal, log: URL) async throws {
        do {
            let caseRun = TurnScenario(terminal: terminal, displayLog: log)
            defer { caseRun.turn.stop() }
            try await caseRun.emit(200, zoom: true)
            caseRun.recognize(waitingText, through: caseRun.position)
            try await caseRun.emit(780)
            guard await caseRun.model.returned == [waitingText] else { throw TurnFailure("Model wait request missing") }
            try caseRun.checkDisplays([])
            print("PASS explicit model wait leaves no suggestion")
        }
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        caseRun.recognize(slowQuestion, through: caseRun.position)
        try await caseRun.emit(6_260)
        guard await caseRun.model.requested == [slowQuestion], await caseRun.model.returned.isEmpty else {
            throw TurnFailure("Slow mock must hit the reply deadline")
        }
        try caseRun.checkDisplays([])
        print("PASS model timeout leaves no suggestion")
    }
}
