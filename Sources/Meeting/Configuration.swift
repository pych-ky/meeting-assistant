import Foundation

struct MeetingError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Configuration: Sendable {
    struct Profile: Decodable {
        let provider: String
        let model: String
    }
    private struct FileSettings: Decodable {
        var recordsDir: String?
        var summariesDir: String?
        var replyModel: String?
        var summaryModel: String?
        var profiles: [String: Profile]?
        var knowledge: [KnowledgeInput]?
    }
    let recordsDir: URL
    let summariesDir: URL
    let replyName: String
    let summaryName: String
    let reply: ModelChoice
    let summary: ModelChoice
    let knowledge: [KnowledgeInput]
    let path: URL
    let explicit: Bool

    static let help = """
    meeting [--config <パス>] [--reply-model <設定名>] [--summary-model <設定名>]
    Space  録音開始・一時停止・再開
    Enter  保存して次の会議を待つ
    Ctrl+C 中断（次回起動時に復旧）
    既定の設定ファイルは ~/.config/meeting/config.json です。
    """

    private static func url(_ path: String) throws -> URL {
        guard !path.isEmpty, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw MeetingError("パスが空か、改行などの制御文字を含んでいます") }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        guard !url.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw MeetingError("保存先の絶対パスが制御文字を含んでいます") }
        return url
    }

    private static func load(_ url: URL, required: Bool) throws -> FileSettings {
        if !required && !FileManager.default.fileExists(atPath: url.path) { return FileSettings() }
        return try JSONDecoder().decode(FileSettings.self, from: Data(contentsOf: url))
    }

    func currentKnowledge() throws -> [KnowledgeInput] {
        let inputs = try Self.load(path, required: explicit).knowledge ?? []
        try KnowledgeInput.validate(inputs)
        return inputs
    }

    init(_ args: [String]) throws {
        var it = args.makeIterator()
        var options: [String: String] = [:]
        while let key = it.next() {
            guard ["--config", "--reply-model", "--summary-model"].contains(key),
                  options[key] == nil, let value = it.next(), !value.hasPrefix("--"), !value.isEmpty
            else { throw MeetingError("引数または指定値を確認してください（--help で使い方を表示）") }
            options[key] = value
        }
        explicit = options["--config"] != nil
        path = try Self.url(options["--config"] ?? "~/.config/meeting/config.json")
        let config = try Self.load(path, required: explicit)
        recordsDir = try Self.url(config.recordsDir ?? "~/Meetings/records")
        summariesDir = try Self.url(config.summariesDir ?? "~/Meetings/summaries")
        knowledge = config.knowledge ?? []
        try KnowledgeInput.validate(knowledge)
        let profiles = config.profiles ?? [:]
        guard profiles["local"] == nil, profiles.values.allSatisfy({ $0.provider == "openai" && !$0.model.isEmpty })
        else { throw MeetingError("profiles の provider は openai、local は予約名です") }
        func choice(_ name: String) throws -> ModelChoice {
            if name == "local" { return .local }
            guard let profile = profiles[name] else { throw MeetingError("設定にモデル名「" + name + "」がありません") }
            return .openAI(profile.model)
        }
        replyName = options["--reply-model"] ?? config.replyModel ?? "local"
        summaryName = options["--summary-model"] ?? config.summaryModel ?? "local"
        reply = try choice(replyName)
        summary = try choice(summaryName)
    }
}
