// Feed live and recorded speech to the transcription analyzer.
import AVFoundation
import CoreMedia
import Speech

struct SpeechPiece: Equatable, Sendable {
    let start: Int64
    let end: Int64
    let text: String
}

struct SpeechRevision {
    var pending: [SpeechPiece] = []
    var watermark: Int64 = 0

    // Merge a recognition update through a frame boundary.
    mutating func ingest(_ piece: SpeechPiece?, through frame: Int64) -> [SpeechPiece] {
        if let piece, piece.end > watermark {
            pending.removeAll { $0.start < piece.end && piece.start < $0.end }
            if !piece.text.isEmpty { pending.append(piece) }
            pending.sort { $0.start < $1.start }
        }
        watermark = max(watermark, frame)
        let final = pending.filter { $0.end <= watermark }
        pending.removeAll { $0.end <= watermark }
        return final
    }
}

@MainActor
final class SpeechInput {
    typealias Update = @MainActor ([SpeechPiece], [SpeechPiece], Int64) -> Void

    // Resolve the speech locale and any required assets.
    static func locale(install: Bool) async throws -> Locale {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .init(identifier: "ja-JP"))
        else { throw MeetingError("このMacで日本語音声認識を利用できません") }
        let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        if await AssetInventory.status(forModules: [module]) != .installed {
            guard install else { throw MeetingError("日本語音声モデルは録音準備時にダウンロードします") }
            if let installation = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await installation.downloadAndInstall()
            }
            guard await AssetInventory.status(forModules: [module]) == .installed
            else { throw MeetingError("日本語音声モデルを準備できません") }
        }
        return locale
    }

    private let analyzer: SpeechAnalyzer
    private let converter: AVAudioConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let update: Update
    private var reader: Task<Void, Error>?
    private var revision = SpeechRevision()
    private(set) var failed: String?
    private(set) var submitted: Int64 = 0
    private var outputFrames: Int64 = 0
    private var closed = false
    private var cancelled = false
    private var progress = ContinuousClock.now

    // Connect the analyzer, audio converter and result handler.
    private init(analyzer: SpeechAnalyzer, converter: AVAudioConverter,
                 continuation: AsyncStream<AnalyzerInput>.Continuation, update: @escaping Update) {
        self.analyzer = analyzer
        self.converter = converter
        self.continuation = continuation
        self.update = update
    }

    // Start recognition and listen for transcription results.
    static func start(locale: Locale, update: @escaping Update) async throws -> SpeechInput {
        let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [module])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: format)
        else { throw MeetingError("音声認識用の形式に変換できません") }
        converter.primeMethod = .none
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let channel = SpeechInput(analyzer: analyzer, converter: converter, continuation: continuation, update: update)
        try await analyzer.prepareToAnalyze(in: format)
        let results = module.results
        channel.reader = Task { [weak channel] in
            do {
                for try await result in results {
                    guard let channel, !Task.isCancelled else { break }
                    channel.receive(result)
                }
                if let channel, !channel.closed, !Task.isCancelled {
                    channel.failed = "音声認識が録音中に終了しました"
                    channel.continuation.finish()
                }
            } catch {
                channel?.failed = error.localizedDescription
                throw error
            }
        }
        do { try await analyzer.start(inputSequence: stream) }
        catch { channel.cancel(); throw error }
        return channel
    }

    // Translate a recognition result into a speech update.
    private func receive(_ result: SpeechTranscriber.Result) {
        guard !cancelled else { return }
        // Convert analyzer time to a sample position.
        func frame(_ time: CMTime) -> Int64 {
            guard time.isNumeric else { return 0 }
            return max(0, CMTimeConvertScale(time, timescale: 48_000, method: .roundHalfAwayFromZero).value)
        }
        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        let piece = SpeechPiece(start: frame(result.range.start), end: frame(result.range.end), text: text)
        let final = revision.ingest(piece, through: frame(result.resultsFinalizationTime))
        progress = .now
        update(final, revision.pending, revision.watermark)
    }

    // Resample audio for the speech analyzer.
    private func convert(_ input: AVAudioPCMBuffer?, count: Int) throws -> [AnalyzerInput] {
        var outputs: [AnalyzerInput] = []
        // AVAudioConverter consumes this buffer once, then asks for more input.
        nonisolated(unsafe) var supplied = false
        nonisolated(unsafe) let source = input
        while true {
            let capacity = AVAudioFrameCount(ceil(Double(count) * converter.outputFormat.sampleRate / 48000)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity)
            else { throw MeetingError("認識用バッファを作れません") }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if let source, !supplied { supplied = true; state.pointee = .haveData; return source }
                state.pointee = source == nil ? .endOfStream : .noDataNow
                return nil
            }
            if let error { throw error }
            if output.frameLength > 0 {
                let time = CMTime(value: outputFrames, timescale: CMTimeScale(converter.outputFormat.sampleRate))
                outputFrames += Int64(output.frameLength)
                outputs.append(AnalyzerInput(buffer: output, bufferStartTime: time))
            }
            if status != .haveData || output.frameLength == 0 { break }
        }
        return outputs
    }

    // Create analyzer inputs from recorded samples.
    private func inputs(_ samples: [Int16]) throws -> [AnalyzerInput] {
        if let failed { throw MeetingError(failed) }
        guard !closed, !samples.isEmpty else { return [] }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: UInt32(samples.count)),
              let pointer = buffer.int16ChannelData?[0] else { throw MeetingError("認識の入力バッファを作れません") }
        samples.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: $0.count) }
        buffer.frameLength = UInt32(samples.count)
        submitted += Int64(samples.count)
        return try convert(buffer, count: samples.count)
    }

    // Submit live samples for recognition.
    func feed(_ samples: [Int16]) throws {
        for input in try inputs(samples) {
            guard case .enqueued = continuation.yield(input) else {
                throw MeetingError("認識が音声入力に追いつきません。保存時に再認識します")
            }
        }
    }

    // Send an ordered batch to the analyzer.
    private func enqueue(_ batch: [AnalyzerInput]) async throws {
        for input in batch {
            let start = ContinuousClock.now
            while true {
                try Task.checkCancellation()
                switch continuation.yield(input) {
                case .enqueued: break
                case .dropped:
                    if max(start, progress).duration(to: .now) > .seconds(60) { throw MeetingError("音声認識が60秒間進みませんでした") }
                    try await Task.sleep(for: .milliseconds(10))
                    continue
                default: throw MeetingError("音声認識が終了しました")
                }
                break
            }
        }
    }

    // Submit stored samples with backpressure.
    func feedFile(_ samples: [Int16]) async throws {
        try await enqueue(inputs(samples))
    }

    // Request final results through a frame boundary.
    func finalize(through frame: Int64) async {
        try? await analyzer.finalize(through: CMTime(value: frame, timescale: 48_000))
    }

    // Drain pending audio and wait for the last result.
    func finish() async throws {
        if let failed { cancel(); throw MeetingError(failed) }
        try await enqueue(convert(nil, count: 960))
        continuation.finish()
        closed = true
        progress = .now
        let (completion, outcome) = AsyncThrowingStream<Void, Error>.makeStream()
        let task = Task {
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await reader?.value
                outcome.finish()
            } catch { outcome.finish(throwing: error) }
        }
        let watchdog = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                if progress.duration(to: .now) >= .seconds(60) {
                    outcome.finish(throwing: MeetingError("音声認識が60秒間進みませんでした"))
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        do {
            for try await _ in completion {}
            try Task.checkCancellation()
        } catch {
            task.cancel()
            cancel()
            throw error
        }
        if let failed { throw MeetingError(failed) }
        let final = revision.ingest(nil, through: submitted)
        update(final, [], submitted)
    }

    // Stop recognition and discard pending work.
    func cancel() {
        cancelled = true
        closed = true
        continuation.finish()
        reader?.cancel()
        Task { await analyzer.cancelAndFinishNow() }
    }
}
