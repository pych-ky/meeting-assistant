// Run the meeting command and coordinate recording and saving.

import AppKit
import Darwin

@main
struct MeetingCommand {
    // Start the command and report startup failures.
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] { print(Configuration.help); return }
        // Info.plist sets this variable only when Finder or Spotlight opens the app.
        let usesIcon = ProcessInfo.processInfo.environment["MEETING_ICON"] == "1"
        do {
            let config = try Configuration(arguments)
            if let query = config.search {
                try search(query, in: config.recordsDir)
                return
            }
            _ = umask(0o077)
            if usesIcon { try runIcon(config); return }
            let terminal = try Terminal()
            defer { terminal.restore() }
            let controller = try MeetingController(config: config, reply: config.reply, terminal: terminal)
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
            if usesIcon {
                let alert = NSAlert()
                alert.messageText = "Meetingを起動できません"
                alert.informativeText = error.localizedDescription
                NSApplication.shared.activate()
                alert.runModal()
            }
            FileHandle.standardError.write(Data(("meeting: " + Terminal.safe(error.localizedDescription) + "\n").utf8))
            Darwin.exit(2)
        }
    }

    // Run the session behind the floating icon.
    @MainActor private static func runIcon(_ config: Configuration) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let icon = FloatingIcon(records: config.recordsDir, summaries: config.summariesDir)
        let models = ReplyModelMenu(configured: config.reply)
        let controller = try MeetingController(config: config, reply: models.current, terminal: icon)
        models.load = controller.replyModels
        models.use = controller.use
        models.report = icon.status
        models.costs = controller.costs
        icon.replyModelItem = models.item
        icon.loadMeetings = controller.meetings
        icon.trashMeetings = controller.trash
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { controller.interrupt() }
        }
        Task { await controller.run() }
        app.run()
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
    private var phase = MeetingPhase.idle
    private let config: Configuration
    private var reply: ModelChoice
    private let terminal: any MeetingDisplay
    private let storage: MeetingStorage
    private let engine: ModelEngine
    let costs: ReplyCosts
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

    // Connect session settings, storage and the terminal or icon.
    init(config: Configuration, reply: ModelChoice, terminal: any MeetingDisplay) throws {
        self.config = config
        self.reply = reply
        self.terminal = terminal
        storage = try MeetingStorage(recordsDir: config.recordsDir, summariesDir: config.summariesDir)
        costs = ReplyCosts(file: config.recordsDir.deletingLastPathComponent().appending(path: "返答案の費用.csv")) { message in
            Task { @MainActor in terminal.status(message) }
        }
        #if MEETING_TESTING
        if let p = ProcessInfo.processInfo.environment["MEETING_TEST_ENDPOINT"], let url = URL(string: p),
           url.host == "127.0.0.1", url.scheme == "http" {
            engine = ModelEngine(testEndpoint: url, costs: costs)
        } else { engine = ModelEngine(costs: costs) }
        #else
        engine = ModelEngine(costs: costs)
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

    // Drive the meeting session from terminal keys or clicks on the icon.
    func run() async {
        terminal.guide(.idle, "返答 " + (reply == config.reply ? config.replyName : reply.name) + " ／ 要約 " + config.summaryName)
        switch reply {
        case .local: break
        case .openAI: terminal.status("OpenAIに返答用の今回と直近の発言、個別に許可した資料の抜粋を送信します")
        case let .hosted(model):
            terminal.status((model.provider == .openAI ? "OpenAIの " : "OpenRouterを通して ") + model.name +
                                " に、返答用の今回と直近の発言、個別に許可した資料を送信します")
            Task { await lookUp(model) }
        }
        if case .openAI = config.summary { terminal.status("OpenAIに要約用の会話全体の文字起こしを送信します") }
        modelsStatus()
        terminal.guide(.idle, "Zoomでミュートしても自分のマイクを録音します。Spaceで両方の入力を止められます。")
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
                case (.recording, .discard), (.paused, .discard): await discard()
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
            try? await Task.sleep(for: .milliseconds(phase == .recording ? 12 : 50))
        }
    }

    // Display the controls available between recordings.
    private func idle() {
        phase = .idle
        audioOnly = false
        terminal.discardKeys()
        terminal.guide(.idle, "待機中　Space 録音開始　R 音声だけ先に録音　Ctrl+C 終了")
    }

    // Report availability of the selected models.
    private func modelsStatus() {
        if let reason = engine.availability(for: reply) {
            terminal.status(reply == .local ? "端末内での返答を休止します（" + reason + "）" :
                                reply.name + "での返答を休止します（" + reason + "）")
        }
        if let reason = engine.availability(for: config.summary) { terminal.status("要約を休止します（" + reason + "）") }
    }

    // Replace saved details of the model, which change as prices and versions do.
    private func lookUp(_ model: HostedModel) async {
        let known = await engine.hosted.details(of: model)
        guard reply == .hosted(model) else { return }
        reply = .hosted(known)
        segment?.turn?.choice = reply
    }

    // List the models available for replies.
    func replyModels() async throws -> [ModelListing] { try await engine.hosted.models() }

    // Use a model for the current and later meetings, first trying a hosted one on a made-up remark.
    func use(_ choice: ModelChoice) async throws -> (choice: ModelChoice, note: String) {
        var choice = choice
        var note = ""
        if case let .hosted(listed) = choice {
            let model = await engine.hosted.details(of: listed)
            choice = .hosted(model)
            let started = ContinuousClock.now
            guard try await engine.hosted.reply(
                to: "バックアップは毎日取っているので、戻せるかどうかは確かめなくても大丈夫ですよね。",
                history: [], material: "", model: model
            ) != nil else { throw MeetingModelError.invalidResult }
            let seconds = started.duration(to: .now) / .seconds(1)
            note = "（返答まで" + seconds.formatted(.number.precision(.fractionLength(1))) + "秒）"
            if seconds > 4 { note += "。遅いため、返答案が間に合わないことがあります" }
        }
        try Task.checkCancellation()
        reply = choice
        if let segment, phase == .recording, let record, !audioOnly {
            if let turn = segment.turn { turn.use(choice) } else { segment.attach(record: record, turn: makeTurn()) }
        }
        return (choice, note)
    }

    // Create reply handling when the chosen model can be used.
    private func makeTurn() -> Turn? {
        var usable = engine.availability(for: reply) == nil
        // The on-device model answers from references that can't be sent to OpenAI.
        if case .openAI = reply, snapshot != nil, engine.availability(for: .local) == nil { usable = true }
        return usable ? Turn(engine: engine, choice: reply, snapshot: snapshot, terminal: terminal) : nil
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
        terminal.guide(.preparing, "録音を準備中")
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
                        if reply.judgesReplies, (snapshot?.cloudText().count ?? 0) > HostedModels.materialLimit {
                            terminal.status("資料が長いため、返答案には先頭の\(HostedModels.materialLimit)字だけを使います")
                        }
                    }
                    modelsStatus()
                    engine.prewarm(reply)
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
                live.attach(record: session, turn: audioOnly ? nil : makeTurn())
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
                terminal.guide(.recording, "録音中　Space 一時停止　M しおり　Enter 保存　Ctrl+C 中断")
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
        terminal.guide(.paused, "一時停止中　Space 再開　M しおり　Enter 保存　Ctrl+C 中断")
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
        terminal.guide(.saving, audioOnly ? "音声を保存中" : "文字起こしを確定中")
        operation = Task { [self] in
            for task in closing { await task.value }
            closing.removeAll()
            do {
                if audioOnly {
                    let audio = try await record.saveForLater()
                    terminal.status("音声を保存しました " + audio.path)
                } else {
                    let result = try await finish(record, recovering: false)
                    terminal.saved(result)
                }
            } catch { terminal.status(error.localizedDescription) }
            reset()
        }
    }

    // Prepare for the next meeting.
    private func reset() {
        capture = nil
        record = nil
        history.removeAll()
        snapshot = nil
        number = 0
        idle()
    }

    // Stop the current meeting and move its files to the Trash.
    private func discard() async {
        await stopRecording(save: false)
        guard let record else { return }
        closing.forEach { $0.cancel() }
        closing.removeAll()
        do {
            try storage.trash(directory: record.directory)
            reset()
        } catch { terminal.status("録音をゴミ箱に入れられません（" + error.localizedDescription + "）") }
    }

    // List the stored meetings without blocking the display.
    func meetings() async throws -> [StoredMeeting] {
        try await Task.detached { [storage] in try storage.meetings() }.value
    }

    // Move meetings to the Trash without letting recovery recreate their files.
    func trash(_ meetings: [StoredMeeting]) async throws {
        let ids = Set(meetings.map(\.id))
        let recovering = recoveries.first.map { ids.contains($0.id) } == true ? recovery : nil
        recoveries.removeAll { ids.contains($0.id) }
        recovering?.cancel()
        await recovering?.value
        for meeting in meetings { try storage.trash(directory: meeting.directory) }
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
