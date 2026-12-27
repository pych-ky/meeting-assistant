// Resolve recording paths, knowledge sources and model choices.
import Foundation

struct MeetingError: LocalizedError, Sendable {
    let message: String
    // Preserve the error message for terminal display.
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
    let search: String?
    let knowledge: [KnowledgeInput]
    let path: URL
    let explicit: Bool

    static let help = """
    meeting [--config <パス>] [--reply-model <設定名>] [--summary-model <設定名>]
    meeting [--config <パス>] --search <語句>  保存した文字起こしを検索

    Space  録音開始・一時停止・再開
    R      音声だけ先に録音（次回起動時にこのMacで文字起こしと要約）
    M      録音中・一時停止中にしおりを追加
    Enter  保存して次の会議を待つ
    Ctrl+C 中断（次回起動時に復旧）
    --reply-model には openai/gpt-6.2-sol のような OpenRouter のモデルIDも指定できます。
    既定の設定ファイルは ~/.config/meeting/config.json です。
    """

    // Resolve a configured path to a file URL.
    private static func url(_ path: String) throws -> URL {
        guard !path.isEmpty, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw MeetingError("パスが空か、改行などの制御文字を含んでいます") }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        guard !url.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw MeetingError("保存先の絶対パスが制御文字を含んでいます") }
        return url
    }

    // Decode required or optional settings from disk.
    private static func load(_ url: URL, required: Bool) throws -> FileSettings {
        if !required && !FileManager.default.fileExists(atPath: url.path) { return FileSettings() }
        return try JSONDecoder().decode(FileSettings.self, from: Data(contentsOf: url))
    }

    // Reload the current list of reference sources.
    func currentKnowledge() throws -> [KnowledgeInput] {
        try Self.load(path, required: explicit).knowledge ?? []
    }

    // Combine command-line arguments with file settings.
    init(_ args: [String]) throws {
        var it = args.makeIterator()
        var options: [String: String] = [:]
        while let key = it.next() {
            guard ["--config", "--reply-model", "--summary-model", "--search"].contains(key),
                  options[key] == nil, let value = it.next(), !value.hasPrefix("--"), !value.isEmpty
            else { throw MeetingError("引数または指定値を確認してください（--help で使い方を表示）") }
            options[key] = value
        }
        search = options["--search"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let search, search.isEmpty || options["--reply-model"] != nil || options["--summary-model"] != nil {
            throw MeetingError("--search には検索する語句を指定してください。モデルの指定は不要です")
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
        // Resolve a model name to a configured provider.
        func choice(_ name: String) throws -> ModelChoice {
            if name == "local" { return .local }
            guard let profile = profiles[name] else { throw MeetingError("設定にモデル名「" + name + "」がありません") }
            return .openAI(profile.model)
        }
        replyName = options["--reply-model"] ?? config.replyModel ?? "local"
        summaryName = options["--summary-model"] ?? config.summaryModel ?? "local"
        reply = profiles[replyName] == nil && replyName.contains("/") ? .hosted(.init(id: replyName)) : try choice(replyName)
        summary = try choice(summaryName)
    }
}
