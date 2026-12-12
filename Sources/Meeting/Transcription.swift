// Transcribe live or saved audio and store confirmed speech.

import Foundation

@MainActor
private final class VoiceRanges {
    private var ranges: [Range<Int64>] = []
    var lastVoice: Int64? { ranges.last?.upperBound }
    // Track intervals that contain speech.
    func voiced(from start: Int64, to end: Int64) {
        if let last = ranges.last, start - last.upperBound < 4800 {
            ranges[ranges.count - 1] = last.lowerBound..<end
        } else { ranges.append(start..<end) }
    }
    // Match a recognition result to detected speech.
    func heard(_ piece: SpeechPiece) -> SpeechPiece? {
        guard piece.end > piece.start else { return nil }
        let range = piece.start..<piece.end
        guard let first = ranges.first(where: { $0.overlaps(range) }),
              let last = ranges.last(where: { $0.overlaps(range) }) else { return nil }
        return SpeechPiece(start: max(piece.start, first.lowerBound), end: min(piece.end, last.upperBound), text: piece.text)
    }
}

@MainActor
final class LiveSegment {
    let number: Int
    let base: Int64
    var anchor = ContinuousClock.now
    private var record: MeetingRecord?
    var turn: Turn?
    private var analyzers: [AudioSource: SpeechInput] = [:]
    private let voiceRanges: [AudioSource: VoiceRanges] = [.mic: VoiceRanges(), .zoom: VoiceRanges()]
    private var pending: [Utterance] = []
    private(set) var accepted: Int64 = 0
    private let onText: ([Utterance]) -> Void
    private let notify: (String) -> Void

    // Connect the segment timeline to text and status updates.
    init(number: Int, base: Int64, onText: @escaping ([Utterance]) -> Void, notify: @escaping (String) -> Void) {
        self.number = number
        self.base = base
        self.onText = onText
        self.notify = notify
    }

    // Start speech recognition with priority for the Zoom channel.
    func open(locale: Locale) async throws {
        for source in [AudioSource.zoom, .mic] {
            do {
                #if MEETING_TESTING
                if source == .mic && ProcessInfo.processInfo.environment["MEETING_TEST_ONE_ANALYZER"] == "1" {
                    throw MeetingError("試験で2本目の認識器を休止")
                }
                #endif
                analyzers[source] = try await SpeechInput.start(locale: locale) { [weak self] final, partial, water in
                    guard let self else { return }
                    let ranges = voiceRanges[source] ?? VoiceRanges()
                    let audible = final.compactMap(ranges.heard)
                    let lines = audible.filter { !$0.text.isEmpty }.map {
                        Utterance(source: source, segment: number, startFrame: base + $0.start, endFrame: base + $0.end, text: $0.text)
                    }
                    pending += lines
                    if !lines.isEmpty { onText(lines) }
                    let remaining = partial.compactMap(ranges.heard)
                    if source == .zoom { turn?.recognition(audible, remaining, through: water) }
                    else { turn?.microphoneRecognition(through: water, pending: remaining) }
                }
            } catch {
                if source == .zoom { throw error }
                notify("自分の声は録音し、保存時に文字起こしします（" + error.localizedDescription + "）")
            }
        }
    }

    // Connect the segment to its meeting record and reply turn.
    func attach(record: MeetingRecord, turn: Turn?) {
        self.record = record
        self.turn = turn
        turn?.microphoneRecognitionAvailable = analyzers[.mic] != nil
        turn?.requestFinal = { [weak self] source, frame in
            guard let analyzer = self?.analyzers[source] else { return }
            Task { [weak self] in
                await analyzer.finalize(through: frame)
                if source == .mic { self?.turn?.microphoneFinalizationCompleted(through: frame) }
            }
        }
    }

    // Report current speech activity for one source.
    func speaking(_ source: AudioSource) -> Bool {
        guard let last = voiceRanges[source]?.lastVoice else { return false }
        return accepted - last < 14_400
    }

    // Store captured frames and feed them to the speech recognizers.
    func append(_ frames: [CaptureFrame]) async throws {
        guard let record else { return }
        var stereo: [Int16] = []
        stereo.reserveCapacity(frames.reduce(0) { $0 + $1.zoom.count * 2 })
        for frame in frames {
            for (mic, zoom) in zip(frame.microphone, frame.zoom) { stereo.append(mic); stereo.append(zoom) }
        }
        if !stereo.isEmpty {
            let data = stereo.withUnsafeBytes { Data($0) }
            try await record.appendPCM(data, segment: number)
        }
        for frame in frames {
            turn?.audio(frame, anchor: anchor)
            accepted = frame.start + Int64(frame.zoom.count)
            for source in [AudioSource.zoom, .mic] {
                let samples = source == .zoom ? frame.zoom :
                    (frame.echoOnly ? [Int16](repeating: 0, count: frame.microphone.count) : frame.microphone)
                if CaptureVoice.isVoiced(samples) {
                    voiceRanges[source]?.voiced(from: frame.start, to: accepted)
                }
                do { try analyzers[source]?.feed(samples) }
                catch {
                    analyzers.removeValue(forKey: source)?.cancel()
                    if source == .zoom { turn?.stop(); turn = nil }
                    else { turn?.microphoneRecognitionAvailable = false }
                    notify(source.label + "の文字起こしを保存時にやり直します（" + error.localizedDescription + "）")
                }
            }
        }
        try await persist()
    }

    // Write finalized utterances whose audio has been accepted.
    private func persist() async throws {
        guard let record, !pending.isEmpty else { return }
        let lines = pending.filter { $0.endFrame <= base + accepted }
        try await record.appendUtterances(lines)
        let ids = Set(lines.map { $0.id(meetingID: record.id) })
        pending.removeAll { ids.contains($0.id(meetingID: record.id)) }
    }

    // Finish pending recognition for this segment.
    func close() async {
        guard let record else { return }
        let durable = await record.lengths().committed
        let finishes = analyzers.map { source, analyzer in
            Task { @MainActor () -> AudioSource? in
                do {
                    try await analyzer.finish()
                    return source
                } catch {
                    analyzer.cancel()
                    notify(source.label + "の文字起こしを保存音声から補います（" + error.localizedDescription + "）")
                    return nil
                }
            }
        }
        var completed: [AudioSource] = []
        for task in finishes {
            if let source = await task.value { completed.append(source) }
        }
        do {
            try await persist()
            if base + accepted <= durable {
                for source in completed where !pending.contains(where: { $0.source == source }) {
                    try await record.markRecognized(source, segment: number, throughFrame: base + accepted,
                                                    hadSpeech: voiceRanges[source]?.lastVoice != nil)
                }
            }
        } catch { notify(error.localizedDescription) }
        analyzers.removeAll()
    }

    // Cancel active transcription work.
    func cancel() {
        turn?.stop()
        analyzers.values.forEach { $0.cancel() }
    }
}

// Transcribe one channel of a saved audio segment.
@MainActor
func transcribeFile(_ audio: StoredAudio, source: AudioSource) async throws -> [Utterance] {
    let locale = try await SpeechInput.locale(install: false)
    var lines: [Utterance] = []
    let voiceRanges = VoiceRanges()
    var offset: Int64 = 0
    let channel = try await SpeechInput.start(locale: locale) { final, _, _ in
        lines += final.compactMap(voiceRanges.heard).compactMap { piece in
            let end = min(audio.frameCount, piece.end)
            guard end > piece.start else { return nil }
            return Utterance(source: source, segment: audio.segment, startFrame: audio.startFrame + piece.start,
                             endFrame: audio.startFrame + end, text: piece.text)
        }
    }
    var voice = CaptureVoice()
    do {
        for url in audio.chunks {
            try Task.checkCancellation()
            let stereo = try StoredAudio.channels(of: Data(contentsOf: url))
            var samples = source == .zoom ? stereo.zoom : stereo.mic
            if source == .mic {
                for start in stride(from: 0, to: samples.count, by: 960) {
                    let end = min(start + 960, samples.count)
                    if voice.echoOnly(microphone: Array(samples[start..<end]), zoom: Array(stereo.zoom[start..<end])) {
                        samples.replaceSubrange(start..<end, with: repeatElement(Int16(0), count: end - start))
                    }
                }
            }
            for start in stride(from: 0, to: samples.count, by: 960) {
                let end = min(samples.count, start + 960)
                if CaptureVoice.isVoiced(Array(samples[start..<end])) {
                    voiceRanges.voiced(from: offset + Int64(start), to: offset + Int64(end))
                }
            }
            offset += Int64(samples.count)
            for start in stride(from: 0, to: samples.count, by: 48_000) {
                try await channel.feedFile(Array(samples[start..<min(samples.count, start + 48_000)]))
            }
            await Task.yield()
        }
        try await channel.finish()
        return lines
    } catch { channel.cancel(); throw error }
}
