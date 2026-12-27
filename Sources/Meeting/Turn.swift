// Track the current Zoom turn and keep its displayed reply in sync.

import Foundation

@MainActor
final class Turn {
    private let engine: ModelEngine
    var choice: ModelChoice
    private let snapshot: KnowledgeSnapshot?
    private let terminal: any MeetingDisplay
    private var startFrame: Int64?
    private var voiceStart: Int64 = -1
    private var lastVoice: Int64 = -1
    private var lastMic: Int64 = -48_000
    private var precedingMic: Int64 = -1
    private var finalizedMic: Int64 = 0
    private var pendingMicStart: Int64?
    private var askedMicFinal: Int64 = -1
    private var completedMicFinalization: Int64 = -1
    var microphoneRecognitionAvailable = false
    private var position: Int64 = 0
    private var lastZoomVoiced = false
    private var micSpeaking = false
    private var spokenOver = false
    private var visible = false
    private var readingSuggestion = false
    private var previousSuppressedSpeech: (end: Int64, text: String)?
    private var finalized: Int64 = 0
    private var finalPieces: [SpeechPiece] = []
    private var partials: [SpeechPiece] = []
    private var text = ""
    private var question = ""
    private var textThrough: Int64 = -1
    private static let continuations = ["それでですね", "ええと", "えっと", "えーと", "あの", "はい", "ええ", "うん",
                                       "なるほど", "そうですね", "言い直します", "訂正します"]
    private static let corrections = ["違う", "違います", "あ、違う", "あ、違います", "あ違う", "あ違います"]
    private static let questionEndings = ["ですか", "ますか", "ましたか", "ませんか", "でしたか", "でしょうか"]
    // Endings that recognition can add to words that already ask for a reply.
    private static let politeEndings = ["くださいますか", "くださいませんか", "もらえますか", "もらえませんか", "もらってもいいですか",
                                        "いただけますか", "いただけませんか", "くれますか", "くれませんか", "ほしいです",
                                        "でしょうか", "か", "ね"]
    private var awaitingContinuation = false
    private var history: [ConversationLine] = []
    private var historyBoundary: Int64 = -1
    private var historyCount = -1
    private var historyOmitsMic = false
    private var changedAt = ContinuousClock.now
    private var questionChangedAt = ContinuousClock.now
    private var generation: Task<Void, Never>?
    var preparingReply: Bool {
        generation != nil && !lastZoomVoiced && !visible && (deadline.map { .now < $0 } ?? false)
    }
    private var previousGeneration: Task<Void, Never>?
    private var display: Task<Void, Never>?
    private var version = 0
    private var finishing: [Int: (question: HeardQuestion?, task: Task<Void, Never>)] = [:]
    // Requests for questions that other words follow count down, apart from the versions of the current turn.
    private var revisions = 0
    private var kept: (question: String, frame: Int64, start: Int64?)?
    private var repeatsEarlierSpeech = false
    // Questions counted when the speaker went on, while one from before the pause may still be recognized.
    private var unheard: (questions: Int, deadline: ContinuousClock.Instant)?
    private var asked: HeardQuestion?
    private var heardQuestions: [HeardQuestion] = []
    private var droppedQuestions = 0
    private var questionsHeard: Int { droppedQuestions + heardQuestions.count }

    // A recognized question, numbered from the start of the recording because recognition can revise its words.
    private struct HeardQuestion {
        let number: Int
        let words: String
        // The question with the recent sentences before it.
        let text: String
        let followed: Bool
        let corrected: Bool
    }

    private var displayedTurn: Int64?
    private var requested = false
    private var lastFailure = ""
    private var candidate: ReplyCandidate?
    private var askedFinal: Int64 = -1
    private var active = true
    private var deadline: ContinuousClock.Instant?
    var requestFinal: ((AudioSource, Int64) -> Void)?
    #if MEETING_TESTING
    private let traceStream = TimingTrace.enabled ? UUID().uuidString : ""
    private var traceState: [String: Int64] = [:]

    private var traceContext: TimingTrace.Context? {
        guard TimingTrace.enabled, let startFrame else { return nil }
        return TimingTrace.Context(stream: traceStream, turnFrame: startFrame, revision: version)
    }

    // Record a timing event for the active turn.
    private func trace(_ event: String, detail: String? = nil, fields: [String: Int64] = [:]) {
        TimingTrace.point(event, context: traceContext, detail: detail, fields: fields)
    }

    // Record why the current turn is or is not ready for display.
    private func traceAvailability() {
        guard TimingTrace.enabled, startFrame != nil else { return }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let states: [String: Int64] = [
            "active": active ? 1 : 0,
            "speech_quiet": position - lastVoice >= 28_800 ? 1 : 0,
            "asr_ready": recognitionReady ? 1 : 0,
            "has_text": words.isEmpty ? 0 : 1,
            "acknowledgement": awaitingContinuation ? 1 : 0,
            "mic_context_ready": microphoneContextReady ? 1 : 0,
            "stable_text": changedAt.duration(to: .now) >= .milliseconds(300) ? 1 : 0,
            "speaker_overlap": (spokenOver || micSpeaking) ? 1 : 0,
            "past_deadline": deadline.map { .now >= $0 } == true ? 1 : 0,
            "has_candidate": candidate == nil ? 0 : 1,
            "queued": requested ? 1 : 0,
            "visible": visible ? 1 : 0,
        ]
        guard states != traceState else { return }
        traceState = states
        trace("availability", fields: states.merging(["positionFrame": position, "lastVoiceFrame": lastVoice,
                                                      "watermarkFrame": finalized, "textThroughFrame": textThrough]) { current, _ in current })
    }
    #endif

    // Connect reply generation to the selected model, references and display.
    init(engine: ModelEngine, choice: ModelChoice, snapshot: KnowledgeSnapshot?, terminal: any MeetingDisplay) {
        self.engine = engine
        self.choice = choice
        self.snapshot = snapshot
        self.terminal = terminal
    }

    // Cancel a reply attempt after its audio, text, or context changes.
    private func invalidate(clear: Bool = true) {
        version += 1
        if let generation { generation.cancel(); previousGeneration = generation }
        display?.cancel()
        generation = nil
        display = nil
        candidate = nil
        requested = false
        asked = nil
        if clear && !readingSuggestion { clearSuggestion() }
    }

    // Answer with another model, withdrawing requests that still wait to reach the earlier one.
    func use(_ choice: ModelChoice) {
        withdrawKeptReplies()
        if !visible { invalidate(clear: false) }
        self.choice = choice
    }

    // Cancel the replies kept from earlier in the conversation.
    private func withdrawKeptReplies() {
        finishing.values.forEach { $0.task.cancel() }
        finishing.removeAll()
        unheard = nil
    }

    // Let a reply to a question or a completed statement finish after the conversation moves on.
    private func keepPendingReply(endsTurn: Bool = false) {
        guard terminal.keepsReplies,
              asks(question) || (endsTurn && choice.judgesReplies && completesSentence) else { return }
        if !visible {
            if let candidate {
                Task { [question] in
                    if await engine.validate(candidate, knowledge: snapshot), active { show(candidate, to: question) }
                }
            } else if let generation {
                finishing[version] = (asked, generation)
                previousGeneration = generation
                self.generation = nil
            } else { return }
        }
        kept = (lastSentence(question), position, startFrame)
    }

    // Ask again when recognition revises a question being answered, unless it turns out not to be a question.
    private func reviseKeptQuestions(from earlier: [HeardQuestion]) {
        for (stamp, reply) in finishing {
            guard let question = reply.question, question.number > droppedQuestions,
                  !heardQuestions.contains(where: { $0.words == question.words && !$0.corrected }) else { continue }
            reply.task.cancel()
            finishing[stamp] = nil
            // When a question disappears, the next one takes its number.
            if let revised = heardQuestions.first(where: { $0.number == question.number }), !revised.corrected,
               !earlier.contains(where: { $0.words == revised.words }) {
                requestKept(revised, reason: "question_revised")
            } else { kept = nil }
        }
    }

    // Ask questions that were recognized only after the speaker went on, once other words or speech follow them.
    private func askUnheardQuestions(speechResumed: Bool = false) {
        guard let unheard, ContinuousClock.now < unheard.deadline else { return }
        // Recognition can turn a counted question into other words, and the next question takes its number.
        let counted = min(unheard.questions, questionsHeard)
        self.unheard?.questions = counted
        for question in heardQuestions where question.number > counted && !question.corrected && (question.followed || speechResumed) {
            self.unheard?.questions = question.number
            requestKept(question, reason: "question_followed")
        }
    }

    // Draft a reply to a question that other words already follow.
    private func requestKept(_ question: HeardQuestion, reason: String) {
        guard let deadline else { return }
        let inTurn = Self.sentences(text).joined().contains(question.words)
        kept = (lastSentence(question.text), position, inTurn ? startFrame : nil)
        revisions += 1
        let task = request(question.text, stamp: -revisions, before: deadline, reason: reason)
        finishing[-revisions] = (question, task)
        previousGeneration = task
    }

    // Number recent questions, whichever turn they belong to: recognition can span several turns or lag behind them.
    private func numberQuestions() {
        guard terminal.keepsReplies else { return }
        let sentences = (finalPieces + partials).sorted { $0.start < $1.start }.flatMap { Self.sentences($0.text) }
        let places = sentences.indices.filter { asks(sentences[$0]) }
        heardQuestions = places.enumerated().map { offset, place in
            // Wait for the end of the next sentence, because "違う" can also begin an ordinary one.
            let next = sentences[(place + 1)...].first ?? ""
            let ended = partials.isEmpty || place + 2 < sentences.count || ["。", "！", "!"].contains(where: next.hasSuffix)
            let corrected = ended && !["？", "?"].contains(where: next.hasSuffix) &&
                Self.corrections.contains(next.trimmingCharacters(in: .punctuationCharacters))
            return HeardQuestion(number: droppedQuestions + offset + 1, words: lastSentence(sentences[place]),
                                 text: sentences[...place].joined(), followed: place < sentences.count - 1, corrected: corrected)
        }
    }

    // Drop speech from before the current turn once a question in it would be too old to answer.
    private func dropEarlierPieces() {
        guard let startFrame else { return }
        let isOld = { [position] (piece: SpeechPiece) in piece.end <= min(startFrame, position - 288_000) }
        droppedQuestions += finalPieces.filter(isOld).flatMap { Self.sentences($0.text) }.count(where: asks)
        finalPieces.removeAll(where: isOld)
        numberQuestions()
    }

    private var completesSentence: Bool { question.last.map { "。！？!?".contains($0) } == true }

    // Recognition can repeat a kept question in the text of the next turn.
    private var alreadyKept: Bool {
        kept.map {
            position - $0.frame < 288_000 && $0.question == lastSentence(question) && ($0.start == startFrame || repeatsEarlierSpeech)
        } ?? false
    }

    // Compare questions without earlier sentences or a polite ending, which recognition may still revise.
    private func lastSentence(_ text: String) -> String {
        withoutPoliteEnding(Self.sentences(text).last?.trimmingCharacters(in: CharacterSet(charactersIn: "。！？!?")) ?? "")
    }

    // Remove polite endings, even unfinished ones, from words that ask for a reply without them.
    private func withoutPoliteEnding(_ words: String) -> String {
        for ending in Self.politeEndings {
            for count in 1...ending.count where words.hasSuffix(ending.prefix(count)) {
                let question = String(words.dropLast(count))
                // An introduction also calls for a reply, but "か" turns it into a question of its own.
                if engine.expectsReply(question), !KnowledgeSnapshot.isIntroduction(question) { return withoutPoliteEnding(question) }
            }
        }
        return words
    }

    // Check whether text asks for a reply or confirmation, even while recognition is adding a polite ending.
    private func asks(_ text: String) -> Bool {
        let words = lastSentence(text)
        return engine.expectsReply(text) || engine.expectsReply(words) || (words.hasSuffix("よね") && words != "そうですよね")
    }

    // Split recognized text after its punctuation, without spaces, whose positions can change.
    private static func sentences(_ text: String) -> [String] {
        text.filter { !$0.isWhitespace }.matches(of: /[^。！？!?]+[。！？!?]*/).map { String($0.output) }
    }

    // Display a reply with the question it answers, replacing an earlier one only for the same turn.
    private func show(_ candidate: ReplyCandidate, to question: String, turn: Int64? = nil) {
        #if MEETING_TESTING
        let write = TimingTrace.begin("terminal_write", context: traceContext)
        #endif
        terminal.suggestion(candidate.text, citations: candidate.citations, to: question,
                            revising: turn != nil && displayedTurn == turn)
        displayedTurn = turn
        if let reason = candidate.reason {
            Task { [terminal] in
                if let reason = await reason.value { terminal.explain(candidate.text, to: question, reason: reason) }
            }
        }
        #if MEETING_TESTING
        let writtenAt = DispatchTime.now().uptimeNanoseconds
        write?.finish("displayed", at: writtenAt)
        testDisplay(candidate.text, citations: candidate.citations, at: writtenAt)
        #endif
    }

    // Clear the current terminal suggestion and its display state.
    private func clearSuggestion() {
        guard visible else { return }
        terminal.clear()
        visible = false
        readingSuggestion = false
        #if MEETING_TESTING
        trace("terminal_clear")
        #endif
    }
    // Cancel reply work when recording in this segment stops.
    func stop() {
        #if MEETING_TESTING
        trace("turn_end", detail: "segment_stopped", fields: ["lastVoiceFrame": lastVoice])
        #endif
        active = false
        withdrawKeptReplies()
        invalidate(clear: false)
        clearSuggestion()
    }

    // Update speaker activity and split turns from captured audio.
    func audio(_ frame: CaptureFrame, anchor: ContinuousClock.Instant) {
        position = frame.start + Int64(frame.zoom.count)
        let mic = !frame.echoOnly && CaptureVoice.isVoiced(frame.microphone)
        let zoom = CaptureVoice.isVoiced(frame.zoom)
        if mic && terminal.keepsReplies {
            // Speaking or microphone noise must not hide a reply the user may be reading.
            lastMic = position
        } else if mic {
            if !micSpeaking {
                #if MEETING_TESTING
                trace("cancel_revision", detail: "microphone_started")
                #endif
                invalidate(clear: false)
                readingSuggestion = visible
            }
            if startFrame != nil { spokenOver = true }
            micSpeaking = true
            lastMic = position
        } else if micSpeaking && position - lastMic >= 14_400 {
            micSpeaking = false
            #if MEETING_TESTING
            trace("cancel_revision", detail: "microphone_ended")
            #endif
            invalidate()
        }
        if readingSuggestion && position - lastMic >= 28_800 { clearSuggestion() }
        if zoom {
            if !lastZoomVoiced {
                let changedSpeaker = !mic && lastMic > lastVoice && lastMic <= frame.start
                // A question that still waits for its last words or punctuation would be lost among those that follow.
                if terminal.keepsReplies, changedSpeaker || frame.start - lastVoice >= 14_400,
                   let deadline, ContinuousClock.now < deadline {
                    if !requested, !alreadyKept, asks(question) {
                        prepareReply(before: deadline, reason: "speech_resumed")
                    }
                    askUnheardQuestions(speechResumed: true)
                    unheard = (questionsHeard, deadline)
                }
                if startFrame == nil || changedSpeaker || frame.start - lastVoice >= 28_800 {
                    #if MEETING_TESTING
                    trace("turn_end", detail: "next_turn", fields: ["lastVoiceFrame": lastVoice])
                    traceState = [:]
                    #endif
                    keepPendingReply(endsTurn: true)
                    let previousText = textThrough >= lastVoice ? text : ""
                    previousSuppressedSpeech = spokenOver ? (lastVoice, previousText) : nil
                    startFrame = frame.start
                    spokenOver = mic && !terminal.keepsReplies
                    precedingMic = lastMic
                    text = ""
                    question = ""
                    textThrough = -1
                    awaitingContinuation = false
                    dropEarlierPieces()
                    #if MEETING_TESTING
                    trace("turn_start")
                    #endif
                } else {
                    #if MEETING_TESTING
                    trace("cancel_revision", detail: "speech_resumed")
                    #endif
                    keepPendingReply()
                }
                voiceStart = frame.start
                invalidate(clear: !micSpeaking)
                changedAt = .now
                questionChangedAt = changedAt
            }
            lastVoice = position
            deadline = anchor.advanced(by: .seconds(Double(lastVoice) / 48_000 + 6))
        }
        #if MEETING_TESTING
        if lastZoomVoiced && !zoom {
            trace("voice_end_detected", fields: ["lastVoiceFrame": lastVoice, "positionFrame": position])
        }
        #endif
        lastZoomVoiced = zoom
    }

    // Update the current turn from revised and finalized Zoom transcription.
    func recognition(_ final: [SpeechPiece], _ partial: [SpeechPiece], through: Int64) {
        #if MEETING_TESTING
        let previousWatermark = finalized
        #endif
        finalized = max(finalized, through)
        finalPieces.append(contentsOf: final)
        partials = partial
        let earlierQuestions = heardQuestions
        // Earlier turns are supplied through the conversation history.
        dropEarlierPieces()
        guard let startFrame else { return }
        let pieces = (finalPieces + partials).filter { $0.end > startFrame && $0.start < position + 960 }
            .compactMap { piece in
                if let previousSuppressedSpeech, piece.start < previousSuppressedSpeech.end, piece.start < startFrame {
                    return Self.wordsAfterEarlierSpeech(piece, previousText: previousSuppressedSpeech.text, start: startFrame)
                }
                return piece
            }
            .sorted { $0.start < $1.start }
        repeatsEarlierSpeech = pieces.last.map { $0.start < startFrame } ?? false
        let nowText = pieces.map(\.text).joined()
        #if MEETING_TESTING
        let previousTextThrough = textThrough
        #endif
        let hadCurrentWords = textThrough > voiceStart
        textThrough = pieces.lazy.map(\.end).max() ?? -1
        let clauses = pieces.last?.text.split(whereSeparator: { "。！？!?".contains($0) }) ?? []
        let waits = clauses.last.map {
            let words = $0.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return Self.continuations.contains(words) ||
                ((pieces.count > 1 || clauses.count > 1) && Self.corrections.contains(words))
        } ?? false
        let changed = text != nowText
        let continuationChanged = awaitingContinuation != waits
        awaitingContinuation = waits
        let revisedQuestion = changed ? Self.replyInput(nowText) : question
        if changed {
            text = nowText
            changedAt = .now
        }
        let sameRequest = terminal.keepsReplies && asks(question) && asks(revisedQuestion) &&
            lastSentence(question) == lastSentence(revisedQuestion)
        let questionChanged = question != revisedQuestion && !sameRequest
        if sameRequest { question = revisedQuestion }
        if questionChanged || continuationChanged || (hadCurrentWords && textThrough <= voiceStart) {
            #if MEETING_TESTING
            trace("cancel_revision", detail: "asr_changed")
            #endif
            if let asked {
                if heardQuestions.contains(where: { !$0.corrected && ($0.words == asked.words || ($0.followed && $0.number == asked.number)) }) {
                    keepPendingReply()
                } else if let deadline {
                    // Its revised words need a new request, even if others follow them at once.
                    unheard = (asked.number - 1, deadline)
                }
            }
            question = revisedQuestion
            questionChangedAt = changedAt
            invalidate(clear: !micSpeaking)
        }
        reviseKeptQuestions(from: earlierQuestions)
        askUnheardQuestions()
        #if MEETING_TESTING
        if changed || continuationChanged || !final.isEmpty || finalized != previousWatermark || textThrough != previousTextThrough {
            trace("asr_update", detail: questionChanged ? "text_changed" : (changed ? "equivalent_text" : "progress"),
                  fields: ["watermarkFrame": finalized, "lastVoiceFrame": lastVoice, "textThroughFrame": textThrough,
                           "finalPieces": Int64(final.count), "pendingPieces": Int64(partial.count),
                           "coversVoiceTail": recognitionReady ? 1 : 0])
        }
        #endif
    }

    // Normalize question punctuation without hiding a possible change in meaning.
    private static func replyInput(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let marked = trimmed.hasSuffix("?") || trimmed.hasSuffix("？")
        let words = marked ? trimmed.dropLast().trimmingCharacters(in: .whitespaces) : trimmed
        guard questionEndings.contains(where: words.hasSuffix)
        else { return trimmed }
        // Keep words, identifiers and punctuation that can change a question's meaning.
        let explicit = ["何ですか", "何時ですか", "何分ですか", "何秒ですか", "何回ですか", "何日ですか", "いつですか",
                        "誰ですか", "だれですか", "どこですか", "どちらですか", "もらえますか", "いただけますか",
                        "くれますか"].contains(where: words.hasSuffix)
        return marked || explicit ? words + "？" : trimmed
    }

    // Recover the new turn when recognition combines it with earlier suppressed speech.
    private static func wordsAfterEarlierSpeech(_ piece: SpeechPiece, previousText: String, start: Int64) -> SpeechPiece? {
        let stops = "。！？!?"
        let remainder: Substring
        if !previousText.isEmpty {
            let earlier = previousText.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: stops)))
            guard !earlier.isEmpty, piece.text.hasPrefix(earlier) else { return nil }
            remainder = piece.text.dropFirst(earlier.count).drop(while: \.isWhitespace)
            guard let mark = remainder.first, stops.contains(mark) else { return nil }
        } else {
            guard piece.text.split(whereSeparator: { stops.contains($0) }).count == 2,
                  let boundary = piece.text.firstIndex(where: { stops.contains($0) }) else { return nil }
            let earlier = piece.text[..<boundary].trimmingCharacters(in: .whitespacesAndNewlines)
            let mark = piece.text[boundary]
            guard !earlier.isEmpty,
                  mark == "？" || mark == "?" || (mark == "。" && questionEndings.contains(where: earlier.hasSuffix)) else { return nil }
            remainder = piece.text[boundary...]
        }
        let latest = remainder.drop(while: { stops.contains($0) || $0.isWhitespace })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !latest.isEmpty else { return nil }
        return SpeechPiece(start: start, end: piece.end, text: latest)
    }

    private var recognitionReady: Bool {
        finalized >= lastVoice && partials.allSatisfy { $0.start >= lastVoice }
    }

    // Final recognition takes too long when an earlier reply can stay beside a revised one.
    private var displayReady: Bool { recognitionReady || terminal.keepsReplies }

    // Track whether the preceding microphone speech has been transcribed.
    func microphoneRecognition(through frame: Int64, pending: [SpeechPiece]) {
        let wasReady = microphoneContextReady
        let wasMissing = microphoneContextMissing
        finalizedMic = frame
        pendingMicStart = pending.lazy.map(\.start).min()
        if wasReady && !settled && (!microphoneContextReady || wasMissing != microphoneContextMissing) {
            invalidate(clear: !micSpeaking)
        }
    }

    // Record the end of a finalization request separately from confirmed speech.
    func microphoneFinalizationCompleted(through frame: Int64) {
        completedMicFinalization = max(completedMicFinalization, frame)
    }

    // A displayed reply stays unchanged when late context arrives.
    private var settled: Bool { terminal.keepsReplies && visible }

    private var hasPendingMicrophoneContext: Bool {
        pendingMicStart.map { $0 < precedingMic } == true
    }

    private var microphoneContextMissing: Bool {
        finalizedMic < precedingMic || hasPendingMicrophoneContext
    }

    private var microphoneContextReady: Bool {
        !microphoneRecognitionAvailable ||
            (!hasPendingMicrophoneContext && max(finalizedMic, completedMicFinalization) >= precedingMic)
    }

    // Select the confirmed conversation available to the current turn.
    func setHistory(_ lines: [Utterance], base: Int64) {
        let boundary = base + (startFrame ?? 0)
        let omitMic = microphoneContextReady && microphoneContextMissing
        guard historyCount != lines.count || historyBoundary != boundary || historyOmitsMic != omitMic else { return }
        historyCount = lines.count
        historyBoundary = boundary
        historyOmitsMic = omitMic
        // Untranscribed recent speech may supersede an older statement by the user.
        let input = lines.filter { $0.endFrame <= boundary && (!omitMic || $0.source != .mic) }.sorted { $0.startFrame < $1.startFrame }
            .suffix(12).map { ConversationLine(speaker: $0.source.label, text: $0.text) }
        if history != input {
            history = input
            #if MEETING_TESTING
            trace("cancel_revision", detail: "history_changed")
            #endif
            if !settled { invalidate(clear: !micSpeaking) }
        }
    }

    // Start drafting a reply to the current question.
    private func prepareReply(before deadline: ContinuousClock.Instant, reason: String) {
        requested = true
        if asks(question) {
            asked = heardQuestions.last
            unheard?.questions = questionsHeard
        }
        generation = request(question, stamp: version, before: deadline, reason: reason)
    }

    // Draft a reply and show it, or hold it until the current turn is ready to display it.
    private func request(_ question: String, stamp: Int, before deadline: ContinuousClock.Instant,
                         reason: String) -> Task<Void, Never> {
        // An unfinished ending can make a question look incomplete to the model.
        let question = engine.expectsReply(question) ? question : withoutPoliteEnding(question)
        // Untranscribed recent speech may supersede an older statement by the user.
        let context = microphoneContextReady ? history : history.filter { $0.speaker != AudioSource.mic.label }
        // Other choices can draft on this Mac, where one reply has to finish before another starts.
        let previous = choice.judgesReplies ? nil : previousGeneration
        #if MEETING_TESTING
        let attempt = traceContext
        trace("reply_scheduled", detail: reason, fields: ["lastVoiceFrame": lastVoice, "positionFrame": position])
        #endif
        return Task { [weak self, engine, choice, snapshot] in
            defer {
                if let self {
                    finishing[stamp] = nil
                    if version == stamp { generation = nil }
                }
            }
            do {
                #if MEETING_TESTING
                let wait = previous == nil ? nil : TimingTrace.begin("previous_reply", context: attempt)
                #endif
                await previous?.value
                #if MEETING_TESTING
                wait?.finish(Task.isCancelled ? "cancelled" : "completed")
                #endif
                try Task.checkCancellation()
                let current: @Sendable () async -> Bool = { [weak self] in await self?.current(stamp) == true }
                let result: ReplyCandidate?
                #if MEETING_TESTING
                result = try await TimingTrace.$context.withValue(attempt) {
                    try await TimingTrace.measure("reply") {
                        try await engine.reply(question: question, history: context, knowledge: snapshot,
                                               choice: choice, isCurrent: current, deadline: deadline)
                    }
                }
                #else
                result = try await engine.reply(question: question, history: context, knowledge: snapshot,
                                                choice: choice, isCurrent: current, deadline: deadline)
                #endif
                guard let self, self.current(stamp) else {
                    #if MEETING_TESTING
                    TimingTrace.point("reply_outcome", context: attempt,
                                      detail: .now >= deadline ? "deadline" : "stale")
                    #endif
                    return
                }
                if finishing[stamp] != nil {
                    if let result, await engine.validate(result, knowledge: snapshot), self.current(stamp) { show(result, to: question) }
                } else { candidate = result }
                #if MEETING_TESTING
                TimingTrace.point("reply_outcome", context: attempt,
                                  detail: result == nil ? "no_candidate" : "candidate")
                #endif
            } catch {
                #if MEETING_TESTING
                TimingTrace.point("reply_outcome", context: attempt, detail: TimingTrace.outcome(error))
                #endif
                if let self, self.current(stamp), lastFailure != error.localizedDescription {
                    lastFailure = error.localizedDescription
                    terminal.status("返答案を休止しました（" + lastFailure + "）")
                }
            }
        }
    }

    // Request recognition, generation, and display as each becomes ready.
    func tick() {
        #if MEETING_TESTING
        traceAvailability()
        #endif
        guard active, startFrame != nil, !spokenOver, !micSpeaking,
              let deadline, ContinuousClock.now < deadline else { return }
        let silence = position - lastVoice
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let replyable = !words.isEmpty && !awaitingContinuation
        let stableText = changedAt.duration(to: .now) >= .milliseconds(300)
        // Early forced finalization can commit an incomplete sentence even after speech ends.
        let early = silence >= 28_800 && textThrough >= lastVoice && stableText && replyable &&
            text.trimmingCharacters(in: .whitespacesAndNewlines).last.map { "。！？!?".contains($0) } == true
        if (early || silence >= 144_000), askedFinal != lastVoice, finalized < lastVoice {
            askedFinal = lastVoice
            #if MEETING_TESTING
            trace("force_finalize_requested", detail: early ? "stable_text_through_voice" : "three_second_fallback",
                  fields: ["throughFrame": position - 960, "lastVoiceFrame": lastVoice, "textThroughFrame": textThrough])
            #endif
            requestFinal?(.zoom, position - 960)
        }
        guard replyable, textThrough > voiceStart else { return }
        if !microphoneContextReady {
            if position - precedingMic >= 144_000, askedMicFinal != precedingMic {
                askedMicFinal = precedingMic
                #if MEETING_TESTING
                trace("force_finalize_requested", detail: "preceding_microphone",
                      fields: ["throughFrame": position - 960, "lastVoiceFrame": lastVoice])
                #endif
                requestFinal?(.mic, position - 960)
            }
            return
        }
        let stableQuestion = questionChangedAt.duration(to: .now) >= .milliseconds(300)
        let readyAtVoiceEnd = silence >= 9_600 && (recognitionReady || (textThrough >= lastVoice && completesSentence))
        // Requests to hosted models cost money, and recognition can take a second to add the end of a sentence.
        let paused = !choice.judgesReplies || silence >= (completesSentence ? 9_600 : 52_800)
        if !requested, !alreadyKept, (stableQuestion && paused) || readyAtVoiceEnd {
            prepareReply(before: deadline, reason: stableQuestion ? "stable_text" : "complete_tail")
        }
        guard !visible, display == nil, let candidate, displayReady, silence >= 28_800 else { return }
        let stamp = version
        #if MEETING_TESTING
        let attempt = traceContext
        #endif
        display = Task {
            #if MEETING_TESTING
            let validation = TimingTrace.begin("display_validation", context: attempt)
            #endif
            let valid = await engine.validate(candidate, knowledge: snapshot)
            #if MEETING_TESTING
            validation?.finish(valid ? "valid" : "evidence_changed")
            #endif
            guard current(stamp), !lastZoomVoiced else {
                #if MEETING_TESTING
                TimingTrace.point("display_skipped", context: attempt, detail: .now >= deadline ? "deadline" : "stale")
                #endif
                return
            }
            guard displayReady else {
                display = nil
                return
            }
            if valid {
                show(candidate, to: question, turn: startFrame)
                visible = true
            } else {
                #if MEETING_TESTING
                trace("cancel_revision", detail: "display_evidence_changed")
                #endif
                invalidate()
                changedAt = .now
                questionChangedAt = changedAt
            }
        }
    }

    // Check whether a pending reply still belongs to the active turn.
    private func current(_ stamp: Int) -> Bool {
        if finishing[stamp] != nil { return active }
        return active && version == stamp && !spokenOver && !micSpeaking && microphoneContextReady && textThrough > voiceStart &&
            (deadline.map { ContinuousClock.now < $0 } ?? false)
    }
}

#if MEETING_TESTING
// Capture displayed replies and citations for verification.
@MainActor
private func testDisplay(_ text: String, citations: [String], at: UInt64) {
    guard let path = ProcessInfo.processInfo.environment["MEETING_TEST_DISPLAYS"],
          let data = try? JSONSerialization.data(withJSONObject: ["ns": at, "text": text, "citations": citations]) else { return }
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    if let f = FileHandle(forWritingAtPath: path) { _ = try? f.seekToEnd(); try? f.write(contentsOf: data + Data([10])); try? f.close() }
}
#endif
