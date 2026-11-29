import Foundation

@MainActor
final class Turn {
    private let engine: ModelEngine
    private let choice: ModelChoice
    private let snapshot: KnowledgeSnapshot?
    private let terminal: Terminal
    private var startFrame: Int64?
    private var lastVoice: Int64 = -1
    private var lastMic: Int64 = -48_000
    private var position: Int64 = 0
    private var lastZoomVoiced = false
    private var micSpeaking = false
    private var spokenOver = false
    private var visible = false
    private var finalized: Int64 = 0
    private var finalPieces: [SpeechPiece] = []
    private var partials: [SpeechPiece] = []
    private var text = ""
    private var textThrough: Int64 = -1
    private static let acknowledgements = ["それでですね", "ええと", "えっと", "うん", "なるほど", "そうですね"]
    private var history: [ConversationLine] = []
    private var historyBoundary: Int64 = -1
    private var historyCount = -1
    private var changedAt = ContinuousClock.now
    private var generation: Task<Void, Never>?
    private var previousGeneration: Task<Void, Never>?
    private var display: Task<Void, Never>?
    private var version = 0
    private var requested = false
    private var candidate: ReplyCandidate?
    private var askedFinal: Int64 = -1
    private var active = true
    private var deadline: ContinuousClock.Instant?
    var requestFinal: ((Int64) -> Void)?
    #if MEETING_TESTING
    private let traceStream = TimingTrace.enabled ? UUID().uuidString : ""
    private var traceState: [String: Int64] = [:]

    private var traceContext: TimingTrace.Context? {
        guard TimingTrace.enabled, let startFrame else { return nil }
        return TimingTrace.Context(stream: traceStream, turnFrame: startFrame, revision: version)
    }

    private func trace(_ event: String, detail: String? = nil, fields: [String: Int64] = [:]) {
        TimingTrace.point(event, context: traceContext, detail: detail, fields: fields)
    }

    private func traceAvailability() {
        guard TimingTrace.enabled, startFrame != nil else { return }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let states: [String: Int64] = [
            "active": active ? 1 : 0,
            "speech_quiet": position - lastVoice >= 28_800 ? 1 : 0,
            "asr_ready": finalized >= lastVoice && partials.allSatisfy({ $0.start >= lastVoice }) ? 1 : 0,
            "has_text": words.isEmpty ? 0 : 1,
            "acknowledgement": Self.acknowledgements.contains(words) ? 1 : 0,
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

    init(engine: ModelEngine, choice: ModelChoice, snapshot: KnowledgeSnapshot?, terminal: Terminal) {
        self.engine = engine
        self.choice = choice
        self.snapshot = snapshot
        self.terminal = terminal
    }

    private func invalidate(clear: Bool = true) {
        version += 1
        if let generation { generation.cancel(); previousGeneration = generation }
        display?.cancel()
        generation = nil
        display = nil
        candidate = nil
        requested = false
        if clear && visible { terminal.clear(); visible = false }
    }
    func stop() {
        #if MEETING_TESTING
        trace("turn_end", detail: "segment_stopped", fields: ["lastVoiceFrame": lastVoice])
        #endif
        active = false
        invalidate()
    }

    func audio(_ frame: CaptureFrame, anchor: ContinuousClock.Instant) {
        position = frame.start + Int64(frame.zoom.count)
        let mic = !frame.echoOnly && CaptureVoice.isVoiced(frame.microphone)
        let zoom = CaptureVoice.isVoiced(frame.zoom)
        if mic {
            if !micSpeaking {
                #if MEETING_TESTING
                trace("cancel_revision", detail: "microphone_started")
                #endif
                invalidate(clear: false)
                if startFrame != nil { spokenOver = true }
            }
            micSpeaking = true
            lastMic = position
        } else if micSpeaking && position - lastMic >= 14_400 {
            micSpeaking = false
            #if MEETING_TESTING
            trace("cancel_revision", detail: "microphone_ended")
            #endif
            invalidate()
        }
        if zoom {
            if !lastZoomVoiced {
                if startFrame == nil || frame.start - lastVoice >= 28_800 {
                    #if MEETING_TESTING
                    trace("turn_end", detail: "next_turn", fields: ["lastVoiceFrame": lastVoice])
                    traceState = [:]
                    #endif
                    startFrame = frame.start
                    spokenOver = micSpeaking
                    text = ""
                    textThrough = -1
                    finalPieces.removeAll { $0.end <= frame.start }
                    #if MEETING_TESTING
                    trace("turn_start")
                    #endif
                } else {
                    #if MEETING_TESTING
                    trace("cancel_revision", detail: "speech_resumed")
                    #endif
                }
                invalidate(clear: !micSpeaking)
                changedAt = .now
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

    func recognition(_ final: [SpeechPiece], _ partial: [SpeechPiece], through: Int64) {
        #if MEETING_TESTING
        let previousWatermark = finalized
        #endif
        finalized = max(finalized, through)
        finalPieces.append(contentsOf: final)
        // Completed turns are already in the persisted conversation history.
        if let startFrame { finalPieces.removeAll { $0.end <= startFrame } }
        partials = partial
        guard let startFrame else { return }
        let pieces = (finalPieces + partials).filter { $0.end > startFrame && $0.start < position + 960 }
            .sorted { $0.start < $1.start }
        let nowText = pieces.map(\.text).joined()
        #if MEETING_TESTING
        let previousTextThrough = textThrough
        #endif
        textThrough = pieces.lazy.map(\.end).max() ?? -1
        let changed = text != nowText
        if changed {
            #if MEETING_TESTING
            trace("cancel_revision", detail: "asr_changed")
            #endif
            text = nowText
            changedAt = .now
            invalidate(clear: !micSpeaking)
        }
        #if MEETING_TESTING
        if changed || !final.isEmpty || finalized != previousWatermark || textThrough != previousTextThrough {
            trace("asr_update", detail: changed ? "text_changed" : "progress",
                  fields: ["watermarkFrame": finalized, "lastVoiceFrame": lastVoice, "textThroughFrame": textThrough,
                           "finalPieces": Int64(final.count), "pendingPieces": Int64(partial.count),
                           "coversVoiceTail": finalized >= lastVoice && partial.allSatisfy({ $0.start >= lastVoice }) ? 1 : 0])
        }
        #endif
    }

    func setHistory(_ lines: [Utterance], base: Int64) {
        let boundary = base + (startFrame ?? 0)
        guard historyCount != lines.count || historyBoundary != boundary else { return }
        historyCount = lines.count
        historyBoundary = boundary
        let input = lines.filter { $0.endFrame <= boundary }.sorted { $0.startFrame < $1.startFrame }
            .suffix(6).map { ConversationLine(speaker: $0.source.label, text: $0.text) }
        if history.map({ [$0.speaker, $0.text] }) != input.map({ [$0.speaker, $0.text] }) {
            history = input
            #if MEETING_TESTING
            trace("cancel_revision", detail: "history_changed")
            #endif
            invalidate(clear: !micSpeaking)
        }
    }

    func tick() {
        #if MEETING_TESTING
        traceAvailability()
        #endif
        guard active, startFrame != nil, !spokenOver, !micSpeaking,
              let deadline, ContinuousClock.now < deadline else { return }
        let silence = position - lastVoice
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let replyable = !words.isEmpty && !Self.acknowledgements.contains(words)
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
            requestFinal?(position - 960)
        }
        guard replyable else { return }
        if !requested, stableText {
            requested = true
            let stamp = version
            let question = text, context = history
            let previous = previousGeneration
            #if MEETING_TESTING
            let attempt = traceContext
            trace("reply_scheduled", fields: ["lastVoiceFrame": lastVoice, "positionFrame": position])
            #endif
            generation = Task { [weak self, engine, choice, snapshot] in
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
                    candidate = result
                    #if MEETING_TESTING
                    TimingTrace.point("reply_outcome", context: attempt,
                                      detail: result == nil ? "no_candidate" : "candidate")
                    #endif
                } catch {
                    #if MEETING_TESTING
                    TimingTrace.point("reply_outcome", context: attempt, detail: TimingTrace.outcome(error))
                    #endif
                    if let self, self.current(stamp) { terminal.status("返答案を休止しました（" + error.localizedDescription + "）") }
                }
            }
        }
        guard !visible, display == nil, let candidate, finalized >= lastVoice, silence >= 28_800,
              partials.allSatisfy({ $0.start >= lastVoice }) else { return }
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
            if valid {
                #if MEETING_TESTING
                let write = TimingTrace.begin("terminal_write", context: attempt)
                #endif
                terminal.suggestion(candidate.text, citations: candidate.citations)
                #if MEETING_TESTING
                let writtenAt = DispatchTime.now().uptimeNanoseconds
                write?.finish("displayed", at: writtenAt)
                testDisplay(candidate.text, citations: candidate.citations, at: writtenAt)
                #endif
                visible = true
            } else {
                #if MEETING_TESTING
                trace("cancel_revision", detail: "display_evidence_changed")
                #endif
                invalidate()
                changedAt = .now
            }
        }
    }

    private func current(_ stamp: Int) -> Bool {
        active && version == stamp && !spokenOver && !micSpeaking && (deadline.map { ContinuousClock.now < $0 } ?? false)
    }
}

#if MEETING_TESTING
@MainActor
private func testDisplay(_ text: String, citations: [String], at: UInt64) {
    guard let path = ProcessInfo.processInfo.environment["MEETING_TEST_DISPLAYS"],
          let data = try? JSONSerialization.data(withJSONObject: ["ns": at, "text": text, "citations": citations]) else { return }
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    if let f = FileHandle(forWritingAtPath: path) { _ = try? f.seekToEnd(); try? f.write(contentsOf: data + Data([10])); try? f.close() }
}
#endif
