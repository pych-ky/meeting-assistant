// Run the meeting command and coordinate recording and saving.

import Darwin
import Foundation

@main
struct MeetingCommand {
    // Start the command and report startup failures.
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] { print(Configuration.help); return }
        do {
            let config = try Configuration(arguments)
            if let query = config.search {
                try search(query, in: config.recordsDir)
                return
            }
            _ = umask(0o077)
            let terminal = try Terminal()
            defer { terminal.restore() }
            let controller = try MeetingController(config: config, terminal: terminal)
            let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            interrupt.setEventHandler {
                MainActor.assumeIsolated {
                    controller.interrupt()
                    terminal.restore()
                    #if MEETING_TESTING
                    TimingTrace.flush()
                    #endif
                    Darwin.exit(130)
                }
            }
            interrupt.resume()
            await controller.run()
            withExtendedLifetime(interrupt) {}
        } catch {
            FileHandle.standardError.write(Data(("meeting: " + Terminal.safe(error.localizedDescription) + "\n").utf8))
            Darwin.exit(2)
        }
    }

    // Search without opening recording devices, acquiring the lock or starting recovery.
    @MainActor private static func search(_ query: String, in records: URL) throws {
        let directories = try StorageFiles.nameExists(records) ? FileManager.default.contentsOfDirectory(
            at: records, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) : []
        var found = false
        for directory in directories.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let file = directory.appending(path: "transcript.md")
            guard StorageFiles.regularDirectory(directory), StorageFiles.regularFile(file) else { continue }
            let text: String
            do { text = try String(contentsOf: file, encoding: .utf8) }
            catch {
                FileHandle.standardError.write(Data(("読み取れません " + Terminal.safe(file.path) + "\n").utf8))
                continue
            }
            guard text.hasPrefix(MeetingRecord.transcriptHeader) else { continue }
            let matches = autoreleasepool {
                (text as NSString).components(separatedBy: .newlines).dropFirst().filter { line in
                    (line.hasPrefix("[") || line.hasPrefix("> [")) &&
                        line.range(of: query, options: [.caseInsensitive, .widthInsensitive]) != nil
                }
            }
            guard !matches.isEmpty else { continue }
            if found { print() }
            print(Terminal.safe(file.path))
            for line in matches { print("  " + Terminal.safe(line)) }
            found = true
        }
        if !found { FileHandle.standardError.write(Data("該当する発言やしおりはありません\n".utf8)) }
    }
}

@MainActor
private final class MeetingController {
    enum Phase { case idle, preparing, recording, paused, saving }
    private var phase: Phase = .idle
    private let config: Configuration
    private let terminal: Terminal
    private let storage: MeetingStorage
    private let engine: ModelEngine
    private var index: KnowledgeIndex?
    private var indexTask: Task<Void, Never>?
    private var nextScan = ContinuousClock.now
    private var recovery: Task<Void, Never>?
    private var recoveries: [MeetingRecord] = []
    private var startedHere: Set<String> = []
    private var operation: Task<Void, Never>?
    private var closing: [Task<Void, Never>] = []
    private var capture: (any RecordingInput)?
    private var segment: LiveSegment?
    private var record: MeetingRecord?
    private var audioOnly = false
    private var number = 0
    private var history: [Utterance] = []
    private var snapshot: KnowledgeSnapshot?

    // Connect session settings, storage and the terminal.
    init(config: Configuration, terminal: Terminal) throws {
        self.config = config
        self.terminal = terminal
        storage = try MeetingStorage(recordsDir: config.recordsDir, summariesDir: config.summariesDir)
        #if MEETING_TESTING
        if let p = ProcessInfo.processInfo.environment["MEETING_TEST_ENDPOINT"], let url = URL(string: p),
           url.host == "127.0.0.1", url.scheme == "http" {
            engine = ModelEngine(testEndpoint: url)
        } else { engine = ModelEngine() }
        #else
        engine = ModelEngine()
        #endif
        if !config.knowledge.isEmpty {
            #if MEETING_TESTING
            let cache = ProcessInfo.processInfo.environment["MEETING_TEST_CACHE"].map { URL(fileURLWithPath: $0) }
            #else
            let cache: URL? = nil
            #endif
            index = KnowledgeIndex(inputs: config.knowledge, cacheDirectory: cache, currentInputs: { try config.currentKnowledge() })
        }
    }

    // Drive the meeting session from terminal input.
    func run() async {
        terminal.status("返答 " + config.replyName + " ／ 要約 " + config.summaryName)
        if case .openAI = config.reply { terminal.status("OpenAIに返答用の今回と直近の発言、個別に許可した資料の抜粋を送信します") }
        if case .openAI = config.summary { terminal.status("OpenAIに要約用の会話全体の文字起こしを送信します") }
        modelsStatus()
        terminal.status("Zoomでミュートしても自分のマイクを録音します。Spaceで両方の入力を止められます。")
        idle()
        Task {
            do { _ = try await SpeechInput.locale(install: false) }
            catch {
                if phase == .idle { terminal.status(error.localizedDescription) }
            }
        }
        let inventory = Task.detached(priority: .utility) { [storage] in
            var diagnostics: [String] = []
            let records = try storage.recoverable { diagnostics.append($0) }
            return (records, diagnostics)
        }
        Task {
            do {
                let (records, messages) = try await inventory.value
                recoveries = records.filter { $0.id != record?.id && !startedHere.contains($0.id) }
                messages.forEach(terminal.status)
            } catch { terminal.status("復旧対象を確認できません（" + error.localizedDescription + "）") }
        }
        while true {
            for key in terminal.readKeys() {
                switch (phase, key) {
                case (.idle, .space), (.paused, .space): prepare()
                case (.idle, .recordAudio):
                    audioOnly = true
                    prepare()
                case (.recording, .space): await stopRecording(save: false)
                case (.recording, .enter): await stopRecording(save: true)
                case (.paused, .enter): save()
                case (.recording, .bookmark), (.paused, .bookmark): await addBookmark()
                default: break
                }
            }
            if phase == .recording, let segment, let capture {
                var obtained = false
                do {
                    let frames = try capture.drain()
                    obtained = true
                    try await segment.append(frames)
                    segment.turn?.setHistory(history, base: segment.base)
                    segment.turn?.tick()
                    if !frames.isEmpty {
                        terminal.activity(frame: segment.base + segment.accepted, mic: segment.speaking(.mic),
                                          zoom: segment.speaking(.zoom), preparing: segment.turn?.preparingReply == true)
                    }
                } catch {
                    terminal.status(error.localizedDescription)
                    await stopRecording(save: false, lost: true, discardTail: obtained)
                }
            } else if phase == .idle {
                maintainIndex()
                recoverIfNeeded()
            }
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    // Display the controls available between recordings.
    private func idle() {
        phase = .idle
        audioOnly = false
        terminal.discardKeys()
        terminal.status("待機中　Space 録音開始　R 音声だけ先に録音　Ctrl+C 終了")
    }

    // Report availability of the selected models.
    private func modelsStatus() {
        if let reason = engine.availability(for: config.reply) {
            terminal.status(config.reply == .local ? "端末内での返答を休止します（" + reason + "）" :
                                "OpenAIでの返答を休止します（" + reason + "）")
        }
        if let reason = engine.availability(for: config.summary) { terminal.status("要約を休止します（" + reason + "）") }
    }

    // Keep the knowledge index up to date.
    private func maintainIndex() {
        guard let index, indexTask == nil, .now >= nextScan else { return }
        nextScan = .now.advanced(by: .seconds(5))
        indexTask = Task {
            do { try await index.refresh() } catch { terminal.status("資料の索引を更新できません（" + error.localizedDescription + "）") }
            indexTask = nil
        }
    }

    // Obtain a current snapshot for the session.
    private func verifiedSnapshot(_ index: KnowledgeIndex) async -> KnowledgeSnapshot? {
        let (ready, result) = AsyncStream<KnowledgeSnapshot?>.makeStream()
        let lookup = Task {
            result.yield(try? await index.snapshot())
            result.finish()
        }
        let timeout = Task {
            try await Task.sleep(for: .milliseconds(300))
            result.finish()
        }
        defer { lookup.cancel(); timeout.cancel() }
        for await snapshot in ready { return snapshot }
        return nil
    }

    // Start recording a new or paused meeting.
    private func prepare() {
        phase = .preparing
        recovery?.cancel()
        terminal.clear()
        terminal.status("録音を準備中")
        operation = Task { [self] in
            var opening: LiveSegment?
            var openedDevice: (any RecordingInput)?
            do {
                let locale = audioOnly ? nil : try await SpeechInput.locale(install: true)
                if let record { try await record.checkWritable() }
                if record == nil && !audioOnly {
                    if let index {
                        snapshot = await verifiedSnapshot(index)
                        if snapshot == nil { terminal.status("資料と索引を照合できなかったため、この会議では資料検索を休止します") }
                    }
                    modelsStatus()
                    engine.prewarm(config.reply)
                }
                let input = try capture ?? DeviceInputFactory.make()
                let base = await record?.lengths().accepted ?? 0
                let live = LiveSegment(number: number + 1, base: base, onText: { [weak self] lines in
                    guard let self else { return }
                    history.append(contentsOf: lines)
                    if let segment { segment.turn?.setHistory(history, base: segment.base) }
                }, notify: { [terminal] message in terminal.status(message) })
                opening = live
                if let locale { try await live.open(locale: locale) }
                openedDevice = input
                try await input.start()
                live.anchor = .now
                let session = try record ?? storage.create()
                var turn: Turn?
                if !audioOnly {
                    let localReferences = snapshot != nil && config.reply != .local && engine.availability(for: .local) == nil
                    if engine.availability(for: config.reply) == nil || localReferences {
                        turn = Turn(engine: engine, choice: config.reply, snapshot: snapshot, terminal: terminal)
                    }
                }
                live.attach(record: session, turn: turn)
                startedHere.insert(session.id)
                record = session
                capture = input
                segment = live
                number += 1
                phase = .recording
                terminal.discardKeys()
                if audioOnly && number == 1 {
                    terminal.status("音声のみ。返答案は表示しません。次回起動時にこのMacで文字起こしと要約を試みます。")
                }
                terminal.status("録音中　Space 一時停止　M しおり　Enter 保存　Ctrl+C 中断")
            } catch {
                _ = openedDevice?.stop()
                opening?.cancel()
                terminal.status(error.localizedDescription)
                if record == nil { idle() } else { paused() }
            }
        }
    }

    // Present the controls available while paused.
    private func paused() {
        phase = .paused
        terminal.discardKeys()
        terminal.status("一時停止中　Space 再開　M しおり　Enter 保存　Ctrl+C 中断")
    }

    // Mark the current position in the recording.
    private func addBookmark() async {
        do {
            if let frame = try await record?.bookmark() {
                terminal.status("しおりを追加しました " + Utterance.time(at: frame))
            }
        } catch {
            terminal.status("しおりを保存できません（" + error.localizedDescription + "）")
            if phase == .recording { await stopRecording(save: false, lost: true, discardTail: true) }
        }
    }

    // End capture and choose whether to save immediately.
    private func stopRecording(save shouldSave: Bool, lost: Bool = false, discardTail: Bool = false) async {
        guard let segment, let record else { return }
        phase = shouldSave ? .saving : .paused
        let tail = capture?.stop()
        segment.turn?.stop()
        terminal.endRecording()
        do {
            if !discardTail, let tail {
                try await record.noteCaptureGaps(tail.gaps, segment: segment.number, base: segment.base)
                if !tail.frames.isEmpty { try await segment.append(tail.frames) }
            }
            try await record.flush()
        } catch { terminal.status(error.localizedDescription) }
        closing.append(Task { await segment.close() })
        self.segment = nil
        if lost {
            let frames = await record.lengths().committed
            terminal.status("両入力を停止しました。保存済みの範囲は " + Utterance.time(at: frames) + " までです")
        }
        if shouldSave { save() } else { paused() }
    }

    // Start saving the current meeting.
    private func save() {
        guard let record else { return }
        phase = .saving
        terminal.status(audioOnly ? "音声を保存中" : "文字起こしを確定中")
        operation = Task { [self] in
            for task in closing { await task.value }
            closing.removeAll()
            do {
                if audioOnly {
                    let audio = try await record.saveForLater()
                    terminal.status("音声を保存しました " + audio.path)
                } else {
                    let result = try await finish(record, recovering: false)
                    FileHandle.standardOutput.write(Data((result.transcript.path + "\n" + result.summary.path + "\n").utf8))
                }
            } catch { terminal.status(error.localizedDescription) }
            capture = nil
            self.record = nil
            history.removeAll()
            snapshot = nil
            number = 0
            idle()
        }
    }

    // Complete or recover the meeting artifacts.
    private func finish(_ record: MeetingRecord, recovering: Bool) async throws -> SavedMeeting {
        let choice: ModelChoice = recovering ? .local : config.summary
        return try await record.finish(recognize: { audio, source in try await transcribeFile(audio, source: source) },
                                       summarize: { [engine, terminal] id, utterances in
            try Task.checkCancellation()
            if !recovering { await MainActor.run { terminal.status("要約を保存中") } }
            let lines = utterances.map {
                SummaryLine(id: $0.id(meetingID: id), time: Utterance.time(at: $0.startFrame), speaker: $0.source.label, text: $0.text)
            }
            return try await engine.summary(lines, choice: choice)
        })
    }

    // Find unfinished meetings at startup.
    private func recoverIfNeeded() {
        guard recovery == nil, let next = recoveries.first else { return }
        recovery = Task {
            do {
                let result = try await finish(next, recovering: true)
                if !result.wasAlreadyComplete {
                    terminal.status("復旧しました " + result.transcript.path + " ／ " + result.summary.path)
                }
            } catch {
                if !Task.isCancelled { terminal.status("復旧未完了 " + next.id + "　" + error.localizedDescription) }
            }
            if !Task.isCancelled { recoveries.removeFirst() }
            recovery = nil
        }
    }

    // Handle an interruption of the active session.
    func interrupt() {
        operation?.cancel()
        indexTask?.cancel()
        recovery?.cancel()
        segment?.cancel()
        closing.forEach { $0.cancel() }
        terminal.clear()
    }
}
