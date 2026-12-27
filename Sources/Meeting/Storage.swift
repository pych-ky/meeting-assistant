// Persist audio, transcripts and summaries across interruptions.
import Darwin
import Foundation

struct Utterance: Codable, Sendable {
    var source: AudioSource
    var segment: Int
    var startFrame: Int64
    var endFrame: Int64
    var text: String

    // Identify a transcript entry by meeting, channel and frame range.
    func id(meetingID: String) -> String {
        "\(meetingID):\(source.rawValue):\(segment):\(startFrame):\(endFrame)"
    }

    // Format a recording position as elapsed time.
    static func time(at frame: Int64) -> String {
        let seconds = frame / 48_000
        return String(format: "%02d:%02d:%02d", Int(seconds / 3_600), Int(seconds / 60 % 60), Int(seconds % 60))
    }

    fileprivate var markdown: String {
        let singleLine = text.components(separatedBy: .newlines).joined(separator: " ")
        return "[\(Self.time(at: startFrame))] \(source.label)　\(singleLine)\n"
    }
}

struct StoredAudio: Sendable {
    let segment: Int
    let startFrame: Int64
    let frameCount: Int64
    let chunks: [URL]

    fileprivate var endFrame: Int64 { startFrame + frameCount }

    // Separate the interleaved microphone and Zoom samples.
    static func channels(of data: Data) throws -> (mic: [Int16], zoom: [Int16]) {
        guard data.count.isMultiple(of: 4) else {
            throw StorageError.problem("ステレオPCMのフレームが不完全です")
        }
        var mic: [Int16] = []
        var zoom: [Int16] = []
        mic.reserveCapacity(data.count / 4)
        zoom.reserveCapacity(data.count / 4)
        data.withUnsafeBytes { bytes in
            for index in stride(from: 0, to: bytes.count, by: 4) {
                mic.append(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: Int16.self)))
                zoom.append(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index + 2, as: Int16.self)))
            }
        }
        return (mic, zoom)
    }

    // Detect speech in the requested channel.
    fileprivate func hasSpeech(from source: AudioSource) throws -> Bool {
        var voice = CaptureVoice()
        for url in chunks {
            try Task.checkCancellation()
            let audio = try Self.channels(of: PCMChunk(url: url).read())
            for start in stride(from: 0, to: audio.mic.count, by: 960) {
                let end = min(start + 960, audio.mic.count)
                let zoom = Array(audio.zoom[start..<end])
                if source == .zoom {
                    if CaptureVoice.isVoiced(zoom) { return true }
                } else {
                    let mic = Array(audio.mic[start..<end])
                    let echoOnly = voice.echoOnly(microphone: mic, zoom: zoom)
                    if CaptureVoice.isVoiced(mic), !echoOnly { return true }
                }
            }
        }
        return false
    }
}

struct SavedMeeting: Sendable {
    let transcript: URL
    let summary: URL
    let wasAlreadyComplete: Bool
}

struct StoredMeeting: Identifiable, Sendable {
    let id: String
    let startedAt: Date
    let frames: Int64
    let excerpt: String
    let directory: URL
}

enum StorageError: LocalizedError {
    case problem(String)
    case captureIncomplete(transcript: URL, ranges: String)
    case summaryIncomplete(transcript: URL, reason: String)

    var errorDescription: String? {
        switch self {
        case let .problem(message): message
        case let .captureIncomplete(transcript, ranges):
            "\(transcript.path)\n録音の一部が欠けています（\(ranges)）。要約は未作成です。"
        case let .summaryIncomplete(transcript, reason):
            "\(transcript.path)\n要約は未作成です（\(reason)）"
        }
    }
}

private final class RecordingLock: @unchecked Sendable {
    private let descriptor: Int32

    // Acquire exclusive access to a meeting directory.
    init(directory: URL) throws {
        let url = directory.appending(path: ".meeting.lock")
        let opened = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw StorageFiles.failure("記録先のロックを開けません", url) }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            Darwin.close(opened)
            if error == EWOULDBLOCK {
                throw StorageError.problem("同じ記録先で meeting がすでに動いています（\(directory.path)）")
            }
            throw StorageFiles.failure("記録先をロックできません", url, code: error)
        }
        descriptor = opened
    }

    // Release the recording lock.
    deinit { Darwin.close(descriptor) }
}

struct MeetingStorage: Sendable {
    private let records: URL
    private let summaries: URL
    private let lock: RecordingLock

    // Resolve storage locations for recordings and summaries.
    init(recordsDir: URL, summariesDir: URL) throws {
        guard !recordsDir.path.contains(where: \.isNewline), !summariesDir.path.contains(where: \.isNewline) else {
            throw StorageError.problem("記録先と要約先に改行は使えません")
        }
        try StorageFiles.createDirectory(recordsDir)
        records = try StorageFiles.resolvedDirectory(recordsDir)
        guard !records.path.contains(where: \.isNewline) else {
            throw StorageError.problem("記録先に改行は使えません")
        }
        lock = try RecordingLock(directory: records)
        try StorageFiles.createDirectory(summariesDir)
        summaries = try StorageFiles.resolvedDirectory(summariesDir)
        guard !summaries.path.contains(where: \.isNewline) else {
            throw StorageError.problem("要約先に改行は使えません")
        }
    }

    // Start a new meeting record.
    func create() throws -> MeetingRecord {
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let timestamp = formatter.string(from: now)
        while true {
            let suffix = UUID().uuidString.prefix(8).lowercased()
            let id = "\(timestamp)-\(suffix)"
            let directory = records.appending(path: id, directoryHint: .isDirectory)
            let summary = summaries.appending(path: "\(id).md")
            var summaryInfo = stat()
            if lstat(summary.path, &summaryInfo) == 0 { continue }
            guard errno == ENOENT else { throw StorageFiles.failure("要約先を確認できません", summary) }
            guard mkdir(directory.path, 0o700) == 0 else {
                if errno == EEXIST { continue }
                throw StorageFiles.failure("会議フォルダを作成できません", directory)
            }
            let manifest = MeetingManifest(
                meetingID: id,
                startedAt: now,
                recordPath: StorageFiles.directoryPath(directory),
                summaryPath: summary.path
            )
            let state = directory.appending(path: ".state")
            try StorageFiles.createDirectory(state)
            try StorageFiles.atomic(JSONEncoder().encode(manifest), to: state.appending(path: "manifest.json"))
            try StorageFiles.atomic(Data(MeetingRecord.transcriptHeader.utf8), to: directory.appending(path: "transcript.md"))
            return MeetingRecord(directory: directory, manifest: manifest, lock: lock, utterances: [:])
        }
    }

    // Read a meeting's progress and check that its paths belong to it.
    private func manifest(in directory: URL) throws -> MeetingManifest? {
        let url = directory.appending(path: ".state/manifest.json")
        let attributes = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink == false,
              StorageFiles.nameExists(url) else { return nil }
        guard StorageFiles.regularDirectory(url.deletingLastPathComponent()), StorageFiles.regularFile(url) else {
            throw StorageError.problem("会議の記録情報が通常のファイルではありません")
        }
        let manifest = try JSONDecoder().decode(MeetingManifest.self, from: Data(contentsOf: url))
        guard manifest.version == 1,
              manifest.meetingID == directory.lastPathComponent,
              manifest.recordPath == StorageFiles.directoryPath(directory),
              manifest.summaryPath.hasPrefix("/"),
              !manifest.summaryPath.contains(where: \.isNewline),
              URL(filePath: manifest.summaryPath).lastPathComponent == "\(manifest.meetingID).md",
              manifest.committedThrough >= 0 else {
            throw StorageError.problem("会議の記録情報と保存先が一致しません")
        }
        return manifest
    }

    // List stored meetings from newest to oldest.
    func meetings() throws -> [StoredMeeting] {
        try StorageFiles.fileManager.contentsOfDirectory(
            at: records, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).compactMap { directory in
            guard let manifest = try? manifest(in: directory) else { return nil }
            let text = (try? String(contentsOf: directory.appending(path: "transcript.md"), encoding: .utf8)) ?? ""
            let lines = text.dropFirst(MeetingRecord.transcriptHeader.count).split(whereSeparator: \.isNewline)
            let excerpt = lines.first { $0.hasPrefix("[") }?.split(separator: "] ", maxSplits: 1).last.map(String.init)
            return StoredMeeting(
                id: manifest.meetingID, startedAt: manifest.startedAt, frames: manifest.committedThrough,
                excerpt: excerpt ?? (manifest.artifacts[.transcript] == nil ? "文字起こし前" : "発言なし"),
                directory: directory
            )
        }.sorted { $0.startedAt > $1.startedAt }
    }

    // Move a meeting's summary and folder to the Trash.
    func trash(directory: URL) throws {
        // Keep the folder until the summary is gone so a failed move can be retried from the list.
        if let manifest = try manifest(in: directory), StorageFiles.nameExists(URL(filePath: manifest.summaryPath)),
           try manifest.ownsSummary() {
            try StorageFiles.fileManager.trashItem(at: URL(filePath: manifest.summaryPath), resultingItemURL: nil)
        }
        try StorageFiles.fileManager.trashItem(at: directory, resultingItemURL: nil)
    }

    // Find unfinished meetings available for recovery.
    func recoverable(report: (String) -> Void = { _ in }) throws -> [MeetingRecord] {
        let directories = try StorageFiles.fileManager.contentsOfDirectory(
            at: records,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        return directories.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { directory in
            do {
                guard let manifest = try manifest(in: directory) else { return nil }
                let summary = URL(filePath: manifest.summaryPath)
                let files: [(Artifact, URL)] = [
                    (.audio, directory.appending(path: "audio.m4a")),
                    (.transcript, directory.appending(path: "transcript.md")),
                    (.summary, summary),
                ]
                let unchanged = files.allSatisfy { artifact, file in
                    guard let proof = manifest.artifacts[artifact], let stamp = proof.stamp else { return false }
                    return proof.published && proof.frames == manifest.committedThrough && StorageFiles.stamp(of: file) == stamp
                }
                if unchanged, let transcript = manifest.artifacts[.transcript],
                   manifest.artifacts[.audio]?.inputHash == transcript.inputHash,
                   manifest.artifacts[.summary]?.inputHash == transcript.digest {
                    return nil
                }
                return MeetingRecord(directory: directory, manifest: manifest, lock: lock, utterances: nil)
            } catch {
                report("\(directory.lastPathComponent) の復旧は未完了です（\(error.localizedDescription)）")
                return nil
            }
        }
    }
}

private enum Artifact: String, Codable, CodingKeyRepresentable, Sendable {
    case audio, transcript, summary
}

private struct ArtifactProof: Codable, Sendable {
    var frames: Int64
    var inputHash: String
    var digest: String
    var published: Bool
    var stamp: StorageFileStamp?
}

private struct RecognitionProgress: Codable, Sendable {
    var source: AudioSource
    var segment: Int
    var throughFrame: Int64
    var hadSpeech: Bool
}

private struct RecordedCaptureGap: Codable, Equatable, Sendable {
    let segment: Int
    let range: CaptureGap
}

private struct MeetingManifest: Codable, Sendable {
    var version = 1
    var meetingID: String
    var startedAt: Date
    var recordPath: String
    var summaryPath: String
    var committedThrough: Int64 = 0
    var recognition: [RecognitionProgress] = []
    var artifacts: [Artifact: ArtifactProof] = [:]
    var captureGaps: [RecordedCaptureGap]?
    var bookmarks: [Int64]?

    var ownership: String { StorageFiles.digest(Data("\(recordPath)\n\(meetingID)".utf8)) }
    var summaryMarker: String { "<!-- meeting: \(ownership) -->\n" }

    // Check that the file at the summary's path was made for this meeting.
    func ownsSummary() throws -> Bool {
        let handle = try FileHandle(forReadingFrom: URL(filePath: summaryPath))
        defer { try? handle.close() }
        return try handle.read(upToCount: summaryMarker.utf8.count) == Data(summaryMarker.utf8)
    }
}

actor MeetingRecord {
    nonisolated let id: String
    nonisolated let directory: URL
    nonisolated let transcript: URL
    nonisolated let summary: URL

    static let transcriptHeader = "[元の音声](audio.m4a)\n\n"

    private let state: URL
    private let manifestURL: URL
    private let journal: URL
    private let audio: URL
    private let lock: RecordingLock
    private var manifest: MeetingManifest
    private var utterances: [String: Utterance]?
    private var segment: Int?
    private var pending = Data()
    private var finishing = false

    // Open a locked record with its saved progress.
    fileprivate init(directory: URL, manifest: MeetingManifest, lock: RecordingLock, utterances: [String: Utterance]?) {
        id = manifest.meetingID
        self.directory = directory
        transcript = directory.appending(path: "transcript.md")
        summary = URL(filePath: manifest.summaryPath)
        state = directory.appending(path: ".state")
        manifestURL = state.appending(path: "manifest.json")
        journal = state.appending(path: "utterances.jsonl")
        audio = directory.appending(path: "audio.m4a")
        self.manifest = manifest
        self.lock = lock
        self.utterances = utterances
    }

    // Report received and committed audio lengths.
    func lengths() -> (accepted: Int64, committed: Int64) {
        let committed = manifest.committedThrough
        return (committed + Int64(pending.count / 4), committed)
    }

    // Check whether the meeting still accepts writes.
    func checkWritable() throws {
        try saveManifest()
    }

    // Mark the current recording position.
    func bookmark() throws -> Int64? {
        let frame = lengths().accepted
        guard frame > 0, manifest.bookmarks?.last.map({ $0 / 48_000 }) != frame / 48_000 else { return nil }
        let previous = manifest.bookmarks
        manifest.bookmarks = (previous ?? []) + [frame]
        do {
            // Flushing audio also saves the bookmark in the same manifest.
            if pending.isEmpty { try saveManifest() }
            else { try flush() }
        } catch {
            manifest.bookmarks = previous
            throw error
        }
        return frame
    }

    // Record missing audio relative to the segment start.
    func noteCaptureGaps(_ gaps: [CaptureGap], segment: Int, base: Int64) throws {
        guard !gaps.isEmpty else { return }
        let previous = manifest.captureGaps
        let absolute = gaps.map {
            RecordedCaptureGap(segment: segment, range: CaptureGap(
                source: $0.source, startFrame: base + $0.startFrame, endFrame: base + $0.endFrame
            ))
        }
        manifest.captureGaps = (previous ?? []) + absolute
        do { try saveManifest() }
        catch { manifest.captureGaps = previous; throw error }
    }

    // Buffer incoming audio for the active segment.
    func appendPCM(_ interleaved: Data, segment newSegment: Int) throws {
        guard !finishing, interleaved.count.isMultiple(of: 4),
              newSegment >= 0, segment.map({ newSegment >= $0 }) ?? true else {
            throw StorageError.problem("録音区間の順序またはPCMの形式が不正です")
        }
        if segment != newSegment {
            try flush()
            segment = newSegment
        }
        pending.append(interleaved)
        do {
            while pending.count >= PCMChunk.framesPerChunk * 4 {
                try commitPCM(bytes: PCMChunk.framesPerChunk * 4, segment: newSegment)
            }
        } catch {
            pending.removeAll(keepingCapacity: true)
            throw error
        }
    }

    // Commit the remaining audio samples.
    func flush() throws {
        guard let segment, !pending.isEmpty else { return }
        do {
            try commitPCM(bytes: pending.count, segment: segment)
        } catch {
            pending.removeAll(keepingCapacity: true)
            throw error
        }
    }

    // Write a complete block and advance the recorded length.
    private func commitPCM(bytes: Int, segment: Int) throws {
        let data = Data(pending.prefix(bytes))
        let chunk = PCMChunk(segment: segment, start: manifest.committedThrough, data: data, directory: state)
        try StorageFiles.atomic(data, to: chunk.url, overwrite: false)
        pending.removeFirst(bytes)
        manifest.committedThrough = chunk.end
        try saveManifest()
    }

    // Persist the current meeting state.
    private func saveManifest() throws {
        try StorageFiles.atomic(JSONEncoder().encode(manifest), to: manifestURL)
    }

    // Save newly recognized speech.
    func appendUtterances(_ new: [Utterance]) throws {
        guard !finishing else { return }
        var existing = try loadUtterances()
        var added: [Utterance] = []
        for value in new where value.startFrame >= 0 && value.endFrame > value.startFrame && !value.text.isEmpty {
            let key = value.id(meetingID: id)
            if existing[key] == nil {
                existing[key] = value
                added.append(value)
            }
        }
        guard !added.isEmpty else { return }
        do {
            try StorageFiles.append(try encode(added), to: journal)
            utterances = existing
        } catch {
            utterances = nil
            throw error
        }
        try StorageFiles.append(Data(added.map(\.markdown).joined().utf8), to: transcript)
    }

    // Update recognition progress for a channel.
    func markRecognized(_ source: AudioSource, segment: Int, throughFrame: Int64, hadSpeech: Bool) throws {
        guard !finishing else { return }
        setProgress(source, segment: segment, through: throughFrame, hadSpeech: hadSpeech)
        try saveManifest()
    }

    // Track the last recognized frame in each segment.
    private func setProgress(_ source: AudioSource, segment: Int, through: Int64, hadSpeech: Bool) {
        if let index = manifest.recognition.firstIndex(where: { $0.segment == segment && $0.source == source }) {
            manifest.recognition[index].throughFrame = max(manifest.recognition[index].throughFrame, through)
            manifest.recognition[index].hadSpeech = manifest.recognition[index].hadSpeech || hadSpeech
        } else {
            manifest.recognition.append(.init(source: source, segment: segment, throughFrame: through, hadSpeech: hadSpeech))
        }
    }

    // Encode utterances for the transcript journal.
    private func encode(_ values: [Utterance]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var result = Data()
        for value in values {
            result.append(try encoder.encode(value))
            result.append(10)
        }
        return result
    }

    // Read the journal into a collection keyed by utterance ID.
    private func loadUtterances() throws -> [String: Utterance] {
        if let utterances { return utterances }
        var loaded: [String: Utterance] = [:]
        guard StorageFiles.nameExists(journal) else {
            utterances = loaded
            return loaded
        }
        guard StorageFiles.regularFile(journal) else { throw StorageError.problem("発言記録を開けません") }
        let bytes = try Data(contentsOf: journal)
        let lastNewline = bytes.lastIndex(of: 10).map { $0 + 1 } ?? 0
        let valid = bytes.prefix(lastNewline)
        let decoder = JSONDecoder()
        for line in valid.split(separator: 10) {
            do {
                let value = try decoder.decode(Utterance.self, from: line)
                loaded[value.id(meetingID: id)] = value
            } catch {
                throw StorageError.problem("発言記録の途中に読み取れない行があります")
            }
        }
        if lastNewline < bytes.count {
            try StorageFiles.atomic(Data(valid), to: journal)
        }
        utterances = loaded
        return loaded
    }

    // Replace the transcript journal with the revised entries.
    private func replaceUtterances(with values: [Utterance]) throws {
        var unique: [String: Utterance] = [:]
        for value in values { unique[value.id(meetingID: id)] = value }
        try StorageFiles.atomic(try encode(sorted(unique.values)), to: journal)
        utterances = unique
    }

    // Order utterances for transcript output.
    private func sorted(_ values: some Sequence<Utterance>) -> [Utterance] {
        values.sorted {
            ($0.startFrame, $0.source == .mic ? 0 : 1, $0.endFrame) <
            ($1.startFrame, $1.source == .mic ? 0 : 1, $1.endFrame)
        }
    }

    private var gapDescription: String {
        // Format the time of a transcript item.
        func stamp(_ frame: Int64) -> String {
            Utterance.time(at: frame) + String(format: ".%03d", Int(frame % 48_000 / 48))
        }
        return (manifest.captureGaps ?? []).map {
            let range = $0.range
            return "\(range.source.label) \(stamp(range.startFrame))〜\(stamp(range.endFrame))"
        }.joined(separator: "、")
    }

    // Render transcript text with bookmarks.
    private func render(_ values: some Sequence<Utterance>) -> Data {
        let gaps = gapDescription
        let notice = gaps.isEmpty ? "" : "> 録音の一部が欠けています（\(gaps)）\n\n"
        var text = Self.transcriptHeader + notice
        var marks = (manifest.bookmarks ?? [])[...]
        // Include marks that precede the next utterance.
        func insertBookmarks(through frame: Int64) {
            while let mark = marks.first, mark <= frame {
                if !text.hasSuffix("\n\n") { text += "\n" }
                text += "> [\(Utterance.time(at: mark))] しおり\n\n"
                marks = marks.dropFirst()
            }
        }
        for value in sorted(values) {
            insertBookmarks(through: value.startFrame)
            text += value.markdown
        }
        insertBookmarks(through: manifest.committedThrough)
        return Data(text.utf8)
    }

    // Collect the transcript context for saved marks.
    private func bookmarkSection(_ source: [Utterance]) -> String {
        guard let marks = manifest.bookmarks, !marks.isEmpty else { return "" }
        let items = marks.map { frame in
            let stamp = "- [\(Utterance.time(at: frame))]"
            guard let line = source.last(where: { $0.startFrame < frame }), frame - line.endFrame <= 480_000 else {
                return stamp
            }
            let text = line.text.components(separatedBy: .newlines).joined(separator: " ")
            let excerpt = text.count > 100 ? text.prefix(100) + "…" : text[...]
            return "\(stamp) \(line.source.label)「\(excerpt)」"
        }
        return "\n## しおり\n\n" + items.joined(separator: "\n") + "\n"
    }

    // Read the audio chunks available for recovery.
    private func readChunks() throws -> [PCMChunk] {
        let files = try StorageFiles.fileManager.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
        let chunks = try files
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.pathExtension == "pcm" }
            .map(PCMChunk.init)
            .sorted { $0.start < $1.start }
        guard !chunks.isEmpty else {
            if manifest.committedThrough > 0 {
                throw StorageError.problem("音声と文字起こしを照合できず、復旧に使う確定済みの録音区間もありません")
            }
            throw StorageError.problem("確定済みの録音区間がありません")
        }
        var end: Int64 = 0
        var previous = 0
        for chunk in chunks {
            try Task.checkCancellation()
            guard chunk.start == end, chunk.segment >= previous else {
                throw StorageError.problem("録音に欠損か重複があります（\(end) フレームに対して次の区間は \(chunk.start) フレームから）")
            }
            _ = try chunk.read()
            end = chunk.end
            previous = chunk.segment
        }
        guard end >= manifest.committedThrough else {
            throw StorageError.problem("確定済みの録音末尾が欠けています（\(end)〜\(manifest.committedThrough) フレーム）")
        }
        manifest.committedThrough = end
        try saveManifest()
        return chunks
    }

    // Build transcription inputs from committed chunks.
    private func recognitionInputs(_ chunks: [PCMChunk]) -> [StoredAudio] {
        Dictionary(grouping: chunks, by: \.segment)
            .sorted { $0.key < $1.key }
            .compactMap { segment, chunks in
                guard let first = chunks.first, let last = chunks.last else { return nil }
                return StoredAudio(segment: segment, startFrame: first.start, frameCount: last.end - first.start, chunks: chunks.map(\.url))
            }
    }

    // Trim reported audio gaps to the stored recording.
    private func clipCaptureGaps(to inputs: [StoredAudio]) throws {
        guard let gaps = manifest.captureGaps, !gaps.isEmpty else { return }
        let inputBySegment = Dictionary(uniqueKeysWithValues: inputs.map { ($0.segment, $0) })
        let kept: [RecordedCaptureGap] = gaps.compactMap { gap in
            guard let input = inputBySegment[gap.segment] else { return nil }
            let start = max(gap.range.startFrame, input.startFrame)
            let end = min(gap.range.endFrame, input.endFrame)
            guard start < end else { return nil }
            return RecordedCaptureGap(segment: gap.segment,
                                      range: CaptureGap(source: gap.range.source, startFrame: start, endFrame: end))
        }
        if kept != gaps {
            manifest.captureGaps = kept
            try saveManifest()
        }
    }

    // Check whether an utterance belongs to an audio segment.
    private func contains(_ value: Utterance, in input: StoredAudio) -> Bool {
        value.segment == input.segment &&
        value.startFrame >= input.startFrame &&
        value.endFrame <= input.endFrame &&
        value.endFrame > value.startFrame
    }

    // Complete transcription for any outstanding audio.
    private func finishRecognition(
        inputs: [StoredAudio],
        recognize: @Sendable (StoredAudio, AudioSource) async throws -> [Utterance]
    ) async throws -> [Utterance] {
        var existing = Array(try loadUtterances().values)
        let bySegment = Dictionary(uniqueKeysWithValues: inputs.map { ($0.segment, $0) })
        let lost = existing.filter { value in
            bySegment[value.segment].map { !contains(value, in: $0) } ?? true
        }
        if !lost.isEmpty {
            for value in lost {
                manifest.recognition.removeAll { $0.source == value.source && $0.segment == value.segment }
            }
            try saveManifest()
            existing.removeAll { value in
                bySegment[value.segment].map { !contains(value, in: $0) } ?? true
            }
            try replaceUtterances(with: existing)
            try StorageFiles.atomic(render(existing), to: transcript)
        }

        var errors: [String] = []
        for input in inputs {
            for source in [AudioSource.zoom, .mic] {
                try Task.checkCancellation()
                let progress = manifest.recognition.first { $0.source == source && $0.segment == input.segment }
                let hasText = existing.contains { $0.source == source && $0.segment == input.segment }
                do {
                    if progress?.throughFrame == input.endFrame {
                        if hasText { continue }
                        let hadSpeech = try progress?.hadSpeech == true || input.hasSpeech(from: source)
                        if !hadSpeech { continue }
                    }
                    let recognized = try await recognize(input, source)
                    try Task.checkCancellation()
                    guard recognized.allSatisfy({ $0.source == source && contains($0, in: input) && !$0.text.isEmpty }) else {
                        throw StorageError.problem("認識した発言が録音範囲と一致しません")
                    }
                    let hadSpeech = try !recognized.isEmpty || progress?.hadSpeech == true || input.hasSpeech(from: source)
                    guard !hadSpeech || !recognized.isEmpty else {
                        throw StorageError.problem("発声を文字にできませんでした")
                    }
                    existing.removeAll { $0.source == source && $0.segment == input.segment }
                    existing.append(contentsOf: recognized)
                    try replaceUtterances(with: existing)
                    try StorageFiles.atomic(render(existing), to: transcript)
                    manifest.recognition.removeAll { $0.source == source && $0.segment == input.segment }
                    setProgress(source, segment: input.segment, through: input.endFrame, hadSpeech: hadSpeech)
                    try saveManifest()
                } catch {
                    try Task.checkCancellation()
                    errors.append("\(source.label) \(input.startFrame)〜\(input.endFrame) フレーム（\(error.localizedDescription)）")
                }
            }
        }
        guard errors.isEmpty else {
            throw StorageError.problem("文字起こしは未完了です。\(errors.joined(separator: "、"))")
        }
        return sorted(try loadUtterances().values)
    }

    // Check an existing output against its recorded identity.
    private func matches(_ artifact: Artifact, at url: URL, frames: Int64, inputHash: String? = nil) throws -> Bool {
        guard let proof = manifest.artifacts[artifact],
              proof.frames == frames,
              inputHash.map({ $0 == proof.inputHash }) ?? true,
              let stamp = StorageFiles.stamp(of: url),
              try StorageFiles.digest(file: url) == proof.digest,
              StorageFiles.stamp(of: url) == stamp else { return false }
        if !proof.published || proof.stamp != stamp {
            manifest.artifacts[artifact]?.published = true
            manifest.artifacts[artifact]?.stamp = stamp
            try saveManifest()
        }
        return true
    }

    // Publish an artifact and record its completion.
    private func complete(
        _ artifact: Artifact,
        at url: URL,
        frames: Int64,
        inputHash: String,
        make: (URL) throws -> Void
    ) throws {
        try Task.checkCancellation()
        let temporary = StorageFiles.temporaryURL(for: url, owner: artifact == .summary ? manifest.ownership : nil)
        defer { try? StorageFiles.fileManager.removeItem(at: temporary) }
        try make(temporary)
        let digest = try StorageFiles.digest(file: temporary)
        manifest.artifacts[artifact] = .init(frames: frames, inputHash: inputHash, digest: digest, published: false)
        try saveManifest()
        try StorageFiles.publish(temporary, as: url, overwrite: artifact != .summary)
        manifest.artifacts[artifact]?.published = true
        manifest.artifacts[artifact]?.stamp = StorageFiles.stamp(of: url)
        try saveManifest()
    }

    // Remove leftover staging files belonging to this recording.
    private func discardTemporaries(in directory: URL, prefixes: [String]) throws {
        let files = try StorageFiles.fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.lastPathComponent.contains(".partial.") &&
            prefixes.contains(where: { file.lastPathComponent.hasPrefix($0) }) &&
            StorageFiles.regularFile(file) {
            try StorageFiles.fileManager.removeItem(at: file)
        }
    }

    // Remove the intermediate audio chunks.
    private func discardPCM() throws {
        let files = try StorageFiles.fileManager.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
        for file in files where (try? PCMChunk(url: file)) != nil && file.pathExtension == "pcm" {
            try Task.checkCancellation()
            try StorageFiles.fileManager.removeItem(at: file)
        }
    }

    // Prepare the saved audio and identify its inputs.
    private func prepareAudio() throws -> (inputs: [StoredAudio], hash: String) {
        let chunks = try readChunks()
        let frames = manifest.committedThrough
        let pcmHash = StorageFiles.digest(Data(chunks.map(\.hash).joined().utf8))
        if try !matches(.audio, at: audio, frames: frames, inputHash: pcmHash) {
            try complete(.audio, at: audio, frames: frames, inputHash: pcmHash) { output in
                try StorageFiles.makeAudio(chunks: chunks, frames: frames, output: output)
            }
        }
        let inputs = recognitionInputs(chunks)
        try clipCaptureGaps(to: inputs)
        return (inputs, pcmHash)
    }

    // Leave the transcript unpublished so normal recovery can transcribe the original PCM.
    func saveForLater() throws -> URL {
        try flush()
        _ = try prepareAudio()
        let notice = "> 文字起こしは保留中です。次回起動時にこのMacで再試行します。\n"
        try StorageFiles.atomic(render([]) + Data(notice.utf8), to: transcript)
        if !gapDescription.isEmpty { throw StorageError.captureIncomplete(transcript: transcript, ranges: gapDescription) }
        return audio
    }

    // Complete the recording and its derived files.
    func finish(
        recognize: @Sendable (StoredAudio, AudioSource) async throws -> [Utterance],
        summarize: @Sendable (String, [Utterance]) async throws -> String
    ) async throws -> SavedMeeting {
        guard !finishing else { throw StorageError.problem("会議を保存中です") }
        finishing = true
        defer { finishing = false }
        try Task.checkCancellation()
        try discardTemporaries(in: state, prefixes: [".meeting-"])
        try discardTemporaries(in: directory, prefixes: [".meeting-audio.m4a-", ".meeting-transcript.md-"])
        try flush()
        var frames = manifest.committedThrough
        let wasPublished = [Artifact.audio, .transcript, .summary].allSatisfy { manifest.artifacts[$0]?.published == true }
        let existingAudio = try matches(.audio, at: audio, frames: frames)
        let existingTranscript = try matches(.transcript, at: transcript, frames: frames)
        var values: [Utterance]?
        if !existingAudio || !existingTranscript || frames == 0 {
            let prepared = try prepareAudio()
            frames = manifest.committedThrough
            let recognized = try await finishRecognition(inputs: prepared.inputs, recognize: recognize)
            values = recognized
            let data = render(recognized)
            try complete(.transcript, at: transcript, frames: frames, inputHash: prepared.hash) { output in
                try StorageFiles.write(data, to: output)
            }
        }

        guard let transcriptProof = manifest.artifacts[.transcript],
              try matches(.transcript, at: transcript, frames: frames),
              try matches(.audio, at: audio, frames: frames, inputHash: transcriptProof.inputHash) else {
            throw StorageError.problem("確定した音声と文字起こしを照合できません")
        }
        try discardPCM()
        let gaps = gapDescription
        if !gaps.isEmpty { throw StorageError.captureIncomplete(transcript: transcript, ranges: gaps) }
        do {
            let summaryDirectory = summary.deletingLastPathComponent()
            try StorageFiles.createDirectory(summaryDirectory)
            try discardTemporaries(
                in: summaryDirectory,
                prefixes: [".meeting-\(summary.lastPathComponent)-\(manifest.ownership)-"]
            )
            if try matches(.summary, at: summary, frames: frames, inputHash: transcriptProof.digest) {
                guard try manifest.ownsSummary() else { throw StorageError.problem("要約の会議IDが一致しません") }
                return SavedMeeting(transcript: transcript, summary: summary, wasAlreadyComplete: wasPublished && existingAudio && existingTranscript)
            }
            guard !StorageFiles.nameExists(summary) else {
                throw StorageError.problem("同じ場所に別の要約があります（\(summary.path)）")
            }
            let source = try values ?? sorted(loadUtterances().values)
            guard try StorageFiles.digest(file: transcript) == StorageFiles.digest(render(source)) else {
                throw StorageError.problem("文字起こしと発言記録が一致しません")
            }
            let markdown: String
            if source.isEmpty {
                markdown = "## 要点\n\n発言なし\n\n## 決まったこと\n\n該当なし\n\n## 次にすること\n\n該当なし\n"
            } else {
                markdown = try await summarize(id, source)
            }
            try Task.checkCancellation()
            guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StorageError.problem("要約が空でした")
            }
            try complete(.summary, at: summary, frames: frames, inputHash: transcriptProof.digest) { output in
                try StorageFiles.write(Data((manifest.summaryMarker + "\n" + markdown + bookmarkSection(source)).utf8), to: output)
            }
        } catch {
            try Task.checkCancellation()
            throw StorageError.summaryIncomplete(transcript: transcript, reason: error.localizedDescription)
        }
        return SavedMeeting(transcript: transcript, summary: summary, wasAlreadyComplete: false)
    }
}
