// Verify the reply and display lifecycle with simulated speech and model results.

import Foundation

private struct TurnFailure: Error, CustomStringConvertible {
    let description: String
    // Preserve the description of a failed turn check.
    init(_ description: String) { self.description = description }
}

private let old = "最初の質問ですか？"
private let new = "別の話題について伺えますか？"
private let equivalentQuestion = "最初の質問は何ですか？"
private let questionIntonation = "会議の開始は3時ですね？"
private let statementIntonation = "会議の開始は3時ですね。"
private let oldReply = "最初の質問への返事です。"
private let newReply = "別の話題についてお話しします。"
private let waitingText = "確認しながら作業を進めています。"
private let slowQuestion = "遅い応答の試験ですか？"

private actor MockReply {
    var requested: [String] = []
    var returned: [String] = []
    var histories: [[[String: String]]] = []

    // Deliver a controlled result and record which model inputs were used.
    func reply(_ data: Data, purpose: String) async throws -> Data {
        guard purpose == "reply",
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let question = body["question"] as? String else {
            throw TurnFailure("Unexpected model request")
        }
        requested.append(question)
        histories.append(body["history"] as? [[String: String]] ?? [])
        if question == slowQuestion { try await Task.sleep(for: .seconds(8)) }
        let earlier = [old, equivalentQuestion, questionIntonation].contains(question)
        let delay: Duration = earlier ? .milliseconds(150) : .milliseconds(25)
        await Task.detached {
            try? await Task.sleep(for: delay)
        }.value
        returned.append(question)
        return try JSONSerialization.data(withJSONObject: [
            "action": question == waitingText ? "wait" : "reply", "mode": "conversation",
            "text": earlier ? oldReply : newReply,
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
    var microphoneFinalRequests: [Int64] = []
    let anchor = ContinuousClock.now
    var position: Int64 = 0

    private static let voiced = [Int16](repeating: 1000, count: CaptureFrame.block)
    private static let quiet = [Int16](repeating: 0, count: CaptureFrame.block)

    // Prepare a turn with a mock model and track recognition finalization requests.
    init(terminal: Terminal, displayLog: URL, microphoneRecognition: Bool = false) {
        self.displayLog = displayLog
        initialDisplays = Self.displays(displayLog).count
        let mock = model
        let engine = ModelEngine(testEndpoint: URL(string: "http://127.0.0.1/unused")!, localMock: {
            try await mock.reply($0, purpose: $1)
        })
        turn = Turn(engine: engine, choice: .local, snapshot: nil, terminal: terminal)
        turn.microphoneRecognitionAvailable = microphoneRecognition
        turn.requestFinal = { [weak self] source, frame in
            if source == .zoom { self?.finalRequests.append(frame) }
            else { self?.microphoneFinalRequests.append(frame) }
        }
    }

    // Deliver a controlled turn event.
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

    // Simulate recognition for a test turn.
    func recognize(_ text: String?, start: Int64 = 0, end: Int64? = nil, through: Int64 = 0) {
        let piece = text.map { SpeechPiece(start: start, end: end ?? position, text: $0) }
        let final = revision.ingest(piece, through: through)
        finals.append(contentsOf: final)
        turn.recognition(final, revision.pending, through: revision.watermark)
        turn.tick()
    }

    // Compare recorded display updates with the expected replies.
    func checkDisplays(_ expected: [String]) throws {
        let actual = Array(Self.displays(displayLog).dropFirst(initialDisplays))
        guard actual == expected else {
            throw TurnFailure("Expected displays \(expected), got \(actual)")
        }
    }

    // Read the display events from the fixture log.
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
    // Run the turn scenarios and restore the terminal afterward.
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
        try await reuseEquivalentText(terminal: terminal, log: log)
        try await earlyGenerationRequiresCompleteCoverage(terminal: terminal, log: log)
        try await punctuationChangingIntention(terminal: terminal, log: log)
        try await speakerHandoff(terminal: terminal, log: log, overlaps: false)
        try await speakerHandoff(terminal: terminal, log: log, overlaps: true)
        try await shortSpeakerExchange(terminal: terminal, log: log)
        try await pendingMicrophone(terminal: terminal, log: log)
        try await unavailableMicrophone(terminal: terminal, log: log)
        try await trailingCue(terminal: terminal, log: log, cue: "えっと")
        try await trailingCue(terminal: terminal, log: log, cue: "あ、違います")
        try await trailingCue(terminal: terminal, log: log, cue: "はい。")
        try await trailingCue(terminal: terminal, log: log, cue: "ええ。")
        try await untranscribedRestart(terminal: terminal, log: log)
        try await breathingAndSpeakerHandoff(terminal: terminal, log: log, separator: "？")
        try await breathingAndSpeakerHandoff(terminal: terminal, log: log, separator: "。")
        try await breathingAndSpeakerHandoff(terminal: terminal, log: log, separator: "")
        try await singleTurnWithPremise(terminal: terminal, log: log)
        print("PASS 26 turn scenarios")
    }

    // Count terminal clears in the turn trace.
    @MainActor
    private static func clearEvents() throws -> Int {
        guard let path = ProcessInfo.processInfo.environment["MEETING_TEST_TRACE"] else {
            throw TurnFailure("MEETING_TEST_TRACE is required")
        }
        TimingTrace.flush()
        let entries = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        return entries.filter { entry in
            let event = (try? JSONSerialization.jsonObject(with: Data(entry.utf8))) as? [String: Any]
            return event?["event"] as? String == "terminal_clear"
        }.count
    }

    // Keep a visible reply through breathing pauses and recover the next question.
    @MainActor
    private static func breathingAndSpeakerHandoff(terminal: Terminal, log: URL, separator: String) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        caseRun.recognize(old, through: caseRun.position)
        try await caseRun.emit(740)
        try caseRun.checkDisplays([oldReply])
        let startingClears = try clearEvents()
        try await caseRun.emit(220, microphone: true)
        try await caseRun.emit(380)
        guard try clearEvents() == startingClears else {
            throw TurnFailure("A 380 ms breath cleared the reply while it was being read")
        }
        try await caseRun.emit(240, microphone: true)
        let interruption = caseRun.position
        try await caseRun.emit(180, microphone: true, zoom: true)
        try await caseRun.emit(400, microphone: true)
        try await caseRun.emit(100)
        guard try clearEvents() == startingClears else {
            throw TurnFailure("An overlap prematurely cleared a reply already being read")
        }
        try await caseRun.emit(200, zoom: true)
        let combined = "受付は混みますか" + separator + new
        caseRun.recognize(combined, start: interruption, through: caseRun.position)
        try await caseRun.emit(260)
        if !separator.isEmpty {
            guard await caseRun.model.requested == [old, new], try clearEvents() == startingClears else {
                throw TurnFailure("Holding the displayed reply delayed the next speaker's request")
            }
        }
        try await caseRun.emit(280)
        try caseRun.checkDisplays([oldReply])
        try await caseRun.emit(200)
        if separator.isEmpty {
            guard await caseRun.model.requested == [old] else {
                throw TurnFailure("A mixed transcription reached the model without a clear boundary")
            }
            try caseRun.checkDisplays([oldReply])
        } else {
            guard await caseRun.model.requested == [old, new] else {
                throw TurnFailure("The earlier overlapping question reached the next model request")
            }
            try caseRun.checkDisplays([oldReply, newReply])
        }
        guard try clearEvents() == startingClears + 1 else {
            throw TurnFailure("The previous reply remained after the user had finished")
        }
        print(separator.isEmpty ? "PASS a mixed turn without a clear boundary was suppressed" :
            "PASS 380 ms breath and an overlap retained the old reply, then only the new question was used")
    }

    // Keep the premise that belongs to a single question.
    @MainActor
    private static func singleTurnWithPremise(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let question = "紙は机の上です。" + new
        caseRun.recognize(question, through: caseRun.position)
        try await caseRun.emit(740)
        guard await caseRun.model.requested == [question] else {
            throw TurnFailure("The premise was lost from an ordinary single-turn question")
        }
        print("PASS the premise remained in an ordinary single-turn question")
    }

    // Distinguish a completed handoff from overlapping speech.
    @MainActor
    private static func speakerHandoff(terminal: Terminal, log: URL, overlaps: Bool) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log, microphoneRecognition: true)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(160, microphone: true)
        caseRun.turn.microphoneRecognition(through: caseRun.position, pending: [])
        try await caseRun.emit(100)
        let start = caseRun.position
        try await caseRun.emit(20, zoom: true)
        try await caseRun.emit(60, microphone: overlaps, zoom: true)
        try await caseRun.emit(120, zoom: true)
        caseRun.recognize(new, start: start, through: caseRun.position)
        try await caseRun.emit(800)
        try caseRun.checkDisplays(overlaps ? [] : [newReply])
        if overlaps {
            guard await caseRun.model.requested.isEmpty else { throw TurnFailure("Overlapping speech reached the reply model") }
        }
        print("PASS microphone handoff, overlap=\(overlaps)")
    }

    // Keep a short denial replyable after the microphone speaker finishes.
    @MainActor
    private static func shortSpeakerExchange(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log, microphoneRecognition: true)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        caseRun.recognize(old, through: caseRun.position)
        try await caseRun.emit(60)
        let micStart = caseRun.position
        try await caseRun.emit(140, microphone: true)
        let micEnd = caseRun.position
        caseRun.turn.microphoneRecognition(through: micEnd, pending: [])
        try await caseRun.emit(100)
        let start = caseRun.position
        try await caseRun.emit(200, zoom: true)
        caseRun.turn.setHistory([Utterance(source: .mic, segment: 1, startFrame: micStart, endFrame: micEnd,
                                          text: "明日ですか。")], base: 0)
        caseRun.recognize("違います。", start: start, through: caseRun.position)
        try await caseRun.emit(740)
        guard await caseRun.model.requested == ["違います。"] else {
            throw TurnFailure("A finished denial after a microphone handoff was treated as hesitation")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS a completed denial survives a speaker change within 600 ms")
    }

    // Hold a reply until the preceding microphone context is confirmed.
    @MainActor
    private static func pendingMicrophone(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log, microphoneRecognition: true)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(160, microphone: true)
        let micEnd = caseRun.position
        try await caseRun.emit(400)
        let start = caseRun.position
        try await caseRun.emit(200, zoom: true)
        caseRun.recognize(new, start: start, through: caseRun.position)
        try await caseRun.emit(740)
        try caseRun.checkDisplays([])
        let unfinished = SpeechPiece(start: 0, end: micEnd, text: "午後には")
        caseRun.turn.microphoneRecognition(through: micEnd, pending: [unfinished])
        try await caseRun.emit(1_640)
        guard await caseRun.model.requested.isEmpty, caseRun.microphoneFinalRequests.isEmpty else {
            throw TurnFailure("The reply or forced finalization used unconfirmed microphone speech")
        }
        try await caseRun.emit(100)
        guard caseRun.microphoneFinalRequests.count == 1 else {
            throw TurnFailure("The preceding microphone utterance never requested finalization")
        }
        let confirmed = "午後なら少し時間があります。"
        caseRun.turn.setHistory([Utterance(source: .mic, segment: 1, startFrame: 0, endFrame: micEnd, text: confirmed)], base: 0)
        caseRun.turn.microphoneRecognition(through: micEnd, pending: [])
        try await caseRun.emit(200)
        let inputs = await caseRun.model.histories
        guard inputs == [[["speaker": "自分", "text": confirmed]]] else {
            throw TurnFailure("The reply did not use the newly confirmed microphone sentence")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS pending microphone held the answer and supplied the finalized words")
    }

    // Avoid using old self statements while newer speech is untranscribed.
    @MainActor
    private static func unavailableMicrophone(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(160, microphone: true)
        try await caseRun.emit(400)
        let start = caseRun.position
        try await caseRun.emit(200, zoom: true)
        let remote = "資料の説明を続けます。"
        caseRun.turn.setHistory([
            Utterance(source: .mic, segment: 1, startFrame: 0, endFrame: 960, text: "以前の希望は午前です。"),
            Utterance(source: .zoom, segment: 1, startFrame: 960, endFrame: 1_920, text: remote),
        ], base: 0)
        caseRun.recognize(new, start: start, through: caseRun.position)
        try await caseRun.emit(740)
        guard await caseRun.model.histories == [[["speaker": "相手側", "text": remote]]] else {
            throw TurnFailure("An untranscribed turn left an older microphone statement in use")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS unavailable microphone recognizer omitted stale self history")
    }

    // Wait while the speaker signals an unfinished turn.
    @MainActor
    private static func trailingCue(terminal: Terminal, log: URL, cue: String) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize(old, end: end, through: end)
        try await caseRun.emit(180)
        let cueStart = caseRun.position
        try await caseRun.emit(160, zoom: true)
        caseRun.recognize(cue, start: cueStart, end: caseRun.position, through: caseRun.position)
        try await caseRun.emit(780)
        try caseRun.checkDisplays([])
        guard await caseRun.model.requested.isEmpty else {
            throw TurnFailure("A standalone continuation reached the model: \(cue)")
        }
        let followUpStart = caseRun.position
        try await caseRun.emit(180, zoom: true)
        caseRun.recognize(new, start: followUpStart, through: caseRun.position)
        try await caseRun.emit(740)
        try caseRun.checkDisplays([newReply])
        print("PASS standalone continuation '\(cue)' waited until new words")
    }

    // Keep an older question out of a resumed turn with no new words yet.
    @MainActor
    private static func untranscribedRestart(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let stop = caseRun.position
        caseRun.recognize(old, end: stop, through: stop)
        try await caseRun.emit(180)
        try await caseRun.emit(120, zoom: true)
        caseRun.recognize(nil, through: caseRun.position)
        try await caseRun.emit(780)
        try caseRun.checkDisplays([])
        guard await caseRun.model.requested.isEmpty else {
            throw TurnFailure("The previous question was resubmitted without words from the resumed speech")
        }
        print("PASS resumed acoustics without text never re-used an old reply")
    }

    // Prevent a completed draft from showing after a spoken correction.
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

    // Reject output from a model call that finished after cancellation.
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
        try await caseRun.emit(440, zoom: true)
        guard await caseRun.model.requested == [old] else {
            throw TurnFailure("Speech resumed but the previous transcript was submitted again")
        }
        let end = caseRun.position
        caseRun.recognize(new, end: end, through: end)
        try await caseRun.emit(740)
        guard await caseRun.model.returned.contains(old) else {
            throw TurnFailure("The cancelled model mock must still return the old result")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS speech restart during a request; only the new reply displayed")
    }

    // Check turn handling when the speakers overlap.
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

    // Check promotion of a partial recognition result.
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

    // Check that finalization waits for the end of the audio.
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

    // Check the coverage required to finalize a turn early.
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

    // Check that a prior session cannot finalize a restarted turn.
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

    // Preserve a pending result when recognition adds equivalent punctuation.
    @MainActor
    private static func reuseEquivalentText(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        let unmarked = String(equivalentQuestion.dropLast())
        caseRun.recognize(unmarked, end: end)
        try await caseRun.emit(240)
        caseRun.recognize(unmarked + " ?", end: end)
        try await caseRun.emit(440)
        guard await caseRun.model.returned == [equivalentQuestion] else {
            throw TurnFailure("Adding the same question punctuation must preserve the prefetched answer")
        }
        try caseRun.checkDisplays([])
        caseRun.recognize(equivalentQuestion, end: end, through: end)
        try await caseRun.emit(80)
        guard await caseRun.model.requested == [equivalentQuestion] else {
            throw TurnFailure("Equivalent punctuation produced a duplicate request")
        }
        try caseRun.checkDisplays([oldReply])
        print("PASS equivalent punctuation reused one reply and still waited for finalization")
    }

    // Start generation early when recognition covers a complete phrase.
    @MainActor
    private static func earlyGenerationRequiresCompleteCoverage(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        try await caseRun.emit(400)
        caseRun.recognize("別の話題について", end: end)
        try await caseRun.emit(40)
        caseRun.recognize(new, end: end - 960)
        try await caseRun.emit(40)
        guard await caseRun.model.requested.isEmpty else {
            throw TurnFailure("Early generation used incomplete words or an uncovered voice tail")
        }
        caseRun.recognize(new, end: end)
        try await caseRun.emit(80)
        guard await caseRun.model.returned == [new] else {
            throw TurnFailure("The complete transcript did not start generation before the stability interval")
        }
        caseRun.recognize(nil, through: end)
        try caseRun.checkDisplays([])
        try await caseRun.emit(80)
        try caseRun.checkDisplays([newReply])
        print("PASS complete voice tail started generation early; the display still waited 600 ms")
    }

    // Regenerate when punctuation changes the intent of an utterance.
    @MainActor
    private static func punctuationChangingIntention(terminal: Terminal, log: URL) async throws {
        let caseRun = TurnScenario(terminal: terminal, displayLog: log)
        defer { caseRun.turn.stop() }
        try await caseRun.emit(200, zoom: true)
        let end = caseRun.position
        caseRun.recognize(questionIntonation, end: end)
        try await caseRun.emit(660)
        guard await caseRun.model.returned == [questionIntonation] else {
            throw TurnFailure("The speculative response must be ready before the intonation changes")
        }
        try caseRun.checkDisplays([])
        caseRun.recognize(statementIntonation, end: end, through: end)
        try await caseRun.emit(120)
        guard await caseRun.model.requested == [questionIntonation, statementIntonation] else {
            throw TurnFailure("A question changing into a statement must replace the speculative response")
        }
        try caseRun.checkDisplays([newReply])
        print("PASS a question changing into a statement discarded the old reply")
    }

    // Exercise reply waiting and deadline handling.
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
