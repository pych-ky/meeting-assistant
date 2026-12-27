// Index meeting references and select excerpts that support a reply.

import CryptoKit
import Darwin
import Foundation
import NaturalLanguage
import SQLite3

struct KnowledgeInput: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case text, git }

    var kind: Kind
    var path: String
    var allowCloud: Bool

    // Define a reference source and its sharing policy.
    init(kind: Kind, path: String, allowCloud: Bool = false) {
        self.kind = kind
        self.path = path
        self.allowCloud = allowCloud
    }

    private enum CodingKeys: String, CodingKey { case kind, path, allowCloud }

    // Default missing sharing permissions to local use.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(Kind.self, forKey: .kind)
        path = try values.decode(String.self, forKey: .path)
        allowCloud = try values.decodeIfPresent(Bool.self, forKey: .allowCloud) ?? false
    }

    // Check source paths and conflicting sharing settings.
    static func validate(_ inputs: [Self]) throws {
        var permissions: [String: Bool] = [:]
        for input in inputs {
            let url = try input.resolvedURL()
            let kind = fileType(url)
            if input.allowCloud && (input.kind != .text || kind == .typeDirectory ||
                !textExtension(url)) {
                throw KnowledgeError.message("外部送信を許可できるのは個別のMarkdown・テキストファイルだけです")
            }
            if input.kind == .text && kind != .typeDirectory {
                if let existing = permissions.updateValue(input.allowCloud, forKey: url.path),
                   existing != input.allowCloud {
                    throw KnowledgeError.message("同じ資料の外部送信設定が食い違っています")
                }
            }
        }
    }

    // Resolve the configured reference path.
    fileprivate func resolvedURL() throws -> URL {
        let expanded = NSString(string: path).expandingTildeInPath
        guard !expanded.isEmpty, expanded.hasPrefix("/"),
              !expanded.utf8.contains(0) else {
            throw KnowledgeError.message("資料のパスには絶対パスを指定してください")
        }
        let original = URL(fileURLWithPath: expanded).standardizedFileURL
        let resolved = original.resolvingSymlinksInPath()
        guard safeKnowledgePath(original.path), safeKnowledgePath(resolved.path) else {
            throw KnowledgeError.message("認証情報の保管場所は資料に指定できません")
        }
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard resolved.path == original.path || resolved.path.hasPrefix(parent + "/") else {
            throw KnowledgeError.message("指定場所の外を指すシンボリックリンクは資料に指定できません")
        }
        return resolved
    }
}

enum KnowledgeError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case let .message(message): message }
    }
}

private let privatePathComponents: Set<String> = [
    "secrets", "credentials", ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".codex",
    ".claude", ".npmrc", ".pypirc", ".netrc", ".pgpass", ".git-credentials",
    ".vault-token", ".bash_history", ".zsh_history", "keychains", "auth.json",
    "id_rsa", "id_ed25519",
]

// Exclude private files and directories from the index.
private func safeKnowledgePath(_ path: String) -> Bool {
    path.split(separator: "/").allSatisfy { component in
        let name = component.lowercased()
        return !privatePathComponents.contains(name) && !name.hasPrefix(".env") &&
            !name.hasPrefix(".claude.json") && !name.hasSuffix(".tfstate") &&
            !name.hasSuffix(".tfstate.backup") &&
            ![".pem", ".key", ".p12", ".pfx"].contains(where: name.hasSuffix)
    }
}

// Recognize supported text document extensions.
private func textExtension(_ url: URL) -> Bool {
    ["md", "markdown", "txt"].contains(url.pathExtension.lowercased())
}

// Read the file kind before indexing.
private func fileType(_ url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
}

// Fingerprint reference data for freshness checks.
private func knowledgeDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private struct Inventory: Codable, Sendable {
    struct File: Codable, Sendable {
        let path: String
        let allowCloud: Bool
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        let inode: UInt64
        let size: Int64

        // Record metadata for an eligible reference file.
        init?(url: URL, allowCloud: Bool) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            path = url.path
            self.allowCloud = allowCloud
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
            inode = info.st_ino
            size = info.st_size
        }
    }

    struct Repository: Codable, Sendable {
        let path: String
        let head: String
    }

    let files: [File]
    let repositories: [Repository]

    // Collect and order reference files and repositories.
    init(_ inputs: [KnowledgeInput]) throws {
        try KnowledgeInput.validate(inputs)
        var permissions: [String: Bool] = [:]
        var repositories: [String: Repository] = [:]
        for input in inputs {
            try Task.checkCancellation()
            let url = try input.resolvedURL()
            switch input.kind {
            case .text:
                if fileType(url) == .typeDirectory {
                    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
                    let children = FileManager.default.enumerator(
                        at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
                    )
                    while let child = children?.nextObject() as? URL {
                        try Task.checkCancellation()
                        guard safeKnowledgePath(child.path) else {
                            children?.skipDescendants()
                            continue
                        }
                        let values = try? child.resourceValues(forKeys: Set(keys))
                        if values?.isSymbolicLink == true {
                            children?.skipDescendants()
                        } else if values?.isRegularFile == true && textExtension(child) {
                            let path = child.standardizedFileURL.path
                            if permissions[path] == nil { permissions[path] = false }
                        }
                    }
                } else if textExtension(url), fileType(url) == .typeRegular {
                    permissions[url.path] = input.allowCloud
                }
            case .git:
                if let head = GitKnowledge.head(url.path) {
                    repositories[url.path] = .init(path: url.path, head: head)
                }
            }
        }
        files = permissions.keys.sorted().compactMap { path in
            File(url: URL(fileURLWithPath: path), allowCloud: permissions[path] == true)
        }
        self.repositories = repositories.values.sorted { $0.path < $1.path }
    }

    var version: String { knowledgeDigest(knowledgeJSON(self)) }
}

// Encode index metadata with stable key ordering.
private func knowledgeJSON<T: Encodable>(_ value: T) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return (try? encoder.encode(value)) ?? Data()
}

private enum GitKnowledge {
    // Capture output from a Git query in the selected repository.
    static func read(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-lazy-fetch", "-C", path, "--no-pager", "-c", "core.fsmonitor=false"]
            + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    // Identify the revision at the repository tip.
    static func head(_ path: String) -> String? {
        guard let output = read(path, ["rev-parse", "--show-toplevel", "--verify", "HEAD"])?.trimmingCharacters(in: .newlines),
              let split = output.lastIndex(of: "\n"),
              URL(fileURLWithPath: String(output[..<split])).resolvingSymlinksInPath().path == path else {
            return nil
        }
        return String(output[output.index(after: split)...])
    }

    // Turn recent commits into searchable documents.
    static func documents(_ repository: Inventory.Repository) -> [KnowledgeDocument] {
        guard let log = read(repository.path, [
            "log", "--format=%x00%H%x00%s%n%b%x00", "--name-only", "-z",
            "--no-ext-diff", "--no-textconv", repository.head, "--",
        ]) else { return [] }
        let fields = log.split(separator: "\0", omittingEmptySubsequences: false)
        var documents: [KnowledgeDocument] = []
        var index = 0
        while index + 1 < fields.count {
            let commit = String(fields[index])
            index += 1
            guard fullCommit(commit) else { continue }
            let body = String(fields[index]).trimmingCharacters(in: .whitespacesAndNewlines)
            index += 1
            var paths: [String] = []
            while index < fields.count && !fullCommit(String(fields[index])) {
                let path = String(fields[index]).trimmingCharacters(in: .newlines)
                index += 1
                if !path.isEmpty && safeKnowledgePath(path) {
                    paths.append(path)
                }
            }
            documents.append(.init(path: repository.path, title: commit, version: commit,
                                   body: ([body] + paths).joined(separator: "\n"), pr: [], prAliases: [:],
                                   paths: paths, head: repository.head, allowCloud: false))
        }
        return documents
    }

    // Read the commit diff for paths relevant to the question.
    static func diff(for document: KnowledgeDocument, question: String) -> String? {
        let terms = knowledgeTerms(question).filter { $0.count >= 2 }
        let matching = terms.isEmpty ? [] : document.paths.filter { path in terms.contains(where: normalize(path).contains) }
        let paths = matching.isEmpty ? document.paths : matching
        guard !paths.isEmpty else { return nil }
        return read(document.path, ["--literal-pathspecs", "show", "--format=", "--no-ext-diff",
                                    "--no-textconv", "--no-color", "--no-renames", document.version, "--"] + paths)
    }

    // Recognize full Git object identifiers.
    static func fullCommit(_ text: String) -> Bool {
        [40, 64].contains(text.count) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct KnowledgeDocument: Codable, Equatable, Sendable {
    let path: String
    let title: String
    let version: String
    let body: String
    let pr: [String]
    let prAliases: [String: [String]]
    let paths: [String]
    let head: String?
    let allowCloud: Bool

    var citation: String {
        head == nil ? ([path, title].filter { !$0.isEmpty }.joined(separator: " § ")) :
            "\(URL(fileURLWithPath: path).lastPathComponent) \(version)"
    }

    // Recognize explicit references to this document.
    func named(in text: String) -> Bool {
        let text = normalize(text)
        if !Set(prKeys(text)).isDisjoint(with: prKeys(title)) { return true }
        let names = prAliases.values.joined() + [normalize(title)]
        return names.contains { name in name.count >= 2 && text.contains(name) }
    }

    // Remove a redundant pull request name before the spoken answer.
    func removingPRLead(from text: String) -> String {
        let headingKeys = prKeys(title)
        guard headingKeys.count == 1, let key = headingKeys.first,
              let lead = text.firstMatch(of: /^(.{1,64}?)では[、,]?\s*(.+)$/)
        else { return text }
        let label = normalize(String(lead.1)).filter { !$0.isWhitespace }
        let parts = key.components(separatedBy: "/pull/")
        if label == parts[0] + "#" + parts[1] { return String(lead.2) }
        guard let named = label.wholeMatch(of: /(.+?)の(?:プルリクエスト|プルリク|pr)#?([0-9〇零一二三四五六七八九十百千万]+)番?/),
              prNumber(String(named.2)) == parts[1], prAliases[key]?.contains(String(named.1)) == true
        else { return text }
        return String(lead.2)
    }

    var current: Bool {
        let url = URL(fileURLWithPath: path)
        guard url.resolvingSymlinksInPath().path == path, safeKnowledgePath(path) else { return false }
        if let head {
            return GitKnowledge.head(path) == head &&
                GitKnowledge.read(path, ["cat-file", "-e", "\(version)^{commit}"]) != nil
        }
        guard let data = readKnowledgeFile(url) else { return false }
        return knowledgeDigest(data) == version
    }
}

struct KnowledgeExcerpt: Equatable, Sendable {
    let document: KnowledgeDocument
    let text: String
}

enum KnowledgeResult: Sendable {
    case conversational
    case ambiguous
    case needsEvidence([KnowledgeExcerpt], identified: Bool)
}

// Normalize text for case and character width comparisons.
private func normalize(_ text: String) -> String {
    text.precomposedStringWithCompatibilityMapping.lowercased()
}

private let stopWords: Set<String> = [
    "は", "が", "を", "も", "と", "で", "に", "か", "の", "て", "な", "へ", "や",
    "です", "ます", "した", "する", "こと", "ため", "この", "その", "あの", "どの",
    "何", "なぜ", "どう", "理由", "変更", "聞く", "教え", "ください", "について",
]

// Extract unique search terms from Japanese text.
private func knowledgeTerms(_ text: String) -> [String] {
    let normalized = normalize(text)
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.setLanguage(.japanese)
    tokenizer.string = normalized
    var words: [String] = []
    var seen: Set<String> = []
    tokenizer.enumerateTokens(in: normalized.startIndex..<normalized.endIndex) { range, _ in
        let word = String(normalized[range])
        if word.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) &&
            !stopWords.contains(word) && seen.insert(word).inserted {
            words.append(word)
        }
        return true
    }
    return words
}

// Extract the matching reference fragments.
private func captures(_ pattern: String, in text: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
        Range($0.range(at: 1), in: text).map { String(text[$0]) }
    }
}

// Collect repository-qualified pull request keys.
private func prKeys(_ text: String) -> [String] {
    let text = normalize(text)
    let links = captures(#"/([a-z0-9_.-]+/[a-z0-9_.-]+/pull/[0-9]+)"#, in: text)
    let pattern = #"([a-z0-9_.-]+/[a-z0-9_.-]+)(?:\s+(?:の\s*)?pr\s*#?|の\s*pr\s*#?|\s*#)\s*([0-9]+)"#
    let regex = try? NSRegularExpression(pattern: pattern)
    let names: [String] = regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
        guard let repository = Range($0.range(at: 1), in: text),
              let number = Range($0.range(at: 2), in: text) else { return nil }
        return "\(text[repository])/pull/\(text[number])"
    } ?? []
    var seen: Set<String> = []
    return (links + names).filter { seen.insert($0).inserted }
}

// Find pull request numbers in a question or reference.
private func prNumbers(_ text: String, includeBareNumber: Bool = true) -> [String] {
    let text = normalize(text)
    let digits = "[0-9〇零一二三四五六七八九十百千万]+"
    let prefixed = captures("(?:(?<![a-z0-9_])pr|プルリクエスト|プルリク|/pull/|#)\\s*#?\\s*第?\\s*(\(digits))", in: text)
    let suffixed = includeBareNumber ? captures("(\(digits))\\s*番", in: text) : []
    var seen: Set<String> = []
    return (prefixed + suffixed).compactMap(prNumber).filter { seen.insert($0).inserted }
}

// Normalize a pull request number for comparison.
private func prNumber(_ digits: String) -> String? {
    if let number = Int(digits), number > 0 { return String(number) }
    let digitsMap = ["〇": 0, "零": 0, "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
                     "六": 6, "七": 7, "八": 8, "九": 9]
    guard digits.count <= 9 else { return nil }
    let units = ["十": 10, "百": 100, "千": 1_000]
    var total = 0
    var group = 0
    var value = 0
    var previousUnit = 10_000
    for character in digits {
        let string = String(character)
        if let number = digitsMap[string] ?? Int(string) {
            value = value * 10 + number
        } else if let unit = units[string], unit < previousUnit {
            group += max(value, 1) * unit
            value = 0
            previousUnit = unit
        } else if string == "万", total == 0 && group + value > 0 {
            total += (group + value) * 10_000
            group = 0
            value = 0
            previousUnit = 10_000
        } else {
            return nil
        }
    }
    let number = total + group + value
    return number > 0 ? String(number) : nil
}

// Collect commit references from text.
private func commitReferences(_ text: String) -> [String] {
    captures(#"(?<![a-z0-9])([0-9a-f]{7,64})(?![a-z0-9])"#, in: normalize(text))
}

// Split a reference file into searchable sections.
private func makeDocuments(_ file: Inventory.File) -> [KnowledgeDocument] {
    let url = URL(fileURLWithPath: file.path)
    guard let data = readKnowledgeFile(url),
          let text = String(data: data, encoding: .utf8) else { return [] }
    let version = knowledgeDigest(data)
    let keys = prKeys(text)
    let lines = text.components(separatedBy: .newlines)
    var aliases: [String: [String]] = [:]
    for line in lines where line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) != nil {
        let heading = normalize(line)
        for key in prKeys(heading) {
            let repo = String(key.split(separator: "/pull/")[0])
            guard let position = heading.range(of: repo)?.lowerBound else { continue }
            let label = heading[..<position].trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            if !label.isEmpty && label.count <= 32 {
                aliases[key, default: []].append(label)
            }
        }
    }
    var sections: [KnowledgeDocument] = []
    var title = ""
    var body: [String] = []
    // Save the current section under its heading.
    func appendSection() {
        let content = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        sections.append(.init(path: file.path, title: title, version: version, body: content,
                              pr: keys, prAliases: aliases, paths: [], head: nil, allowCloud: file.allowCloud))
    }
    for line in lines {
        if line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) != nil {
            appendSection()
            title = line.drop(while: { $0 == "#" || $0.isWhitespace }).description
            body.removeAll(keepingCapacity: true)
        } else {
            body.append(line)
        }
    }
    appendSection()
    return sections
}

// Read eligible text for indexing.
private func readKnowledgeFile(_ url: URL) -> Data? {
    guard url.resolvingSymlinksInPath().path == url.path, safeKnowledgePath(url.path) else { return nil }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return try? file.readToEnd()
}

private final class KnowledgeDatabase {
    private let connection: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // Open the SQLite index in the requested access mode.
    init(_ url: URL, readOnly: Bool) throws {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw KnowledgeError.message("資料の索引を開けません")
        }
        connection = db
    }

    // Close the index connection.
    deinit { sqlite3_close(connection) }

    // Run a statement without consuming result rows.
    func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw sqliteError() }
    }

    // Bind query values and pass rows to the reader.
    func query(_ sql: String, _ values: [String] = [], read: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw sqliteError()
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, Self.transient) == SQLITE_OK else {
                throw sqliteError()
            }
        }
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            read(statement)
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw sqliteError() }
    }

    // Read the version stored with the index.
    func version() throws -> String? {
        var version: String?
        try query("SELECT version FROM state") { version = Self.text($0, 0) }
        return version
    }

    // Index a document and its short search terms.
    func add(_ document: KnowledgeDocument) throws {
        let metadata = String(decoding: knowledgeJSON(document), as: UTF8.self)
        let normalized = normalize([document.title, document.body].joined(separator: "\n"))
        try query("INSERT INTO documents VALUES (?, ?)", [normalized, metadata])
        let rowID = String(sqlite3_last_insert_rowid(connection))
        for term in knowledgeTerms(normalized) where term.count <= 2 {
            try query("INSERT INTO short_terms VALUES (?, ?)", [term, rowID])
        }
        for key in document.pr {
            try query("INSERT INTO refs VALUES (?, ?)", [key, rowID])
        }
        for alias in Set(document.prAliases.values.flatMap { $0 }) {
            try query("INSERT INTO refs VALUES (?, ?)", ["alias/" + alias, rowID])
        }
        if document.head != nil {
            try query("INSERT INTO refs VALUES (?, ?)", [document.version, rowID])
        }
    }

    // Prepare the index tables for a reference version.
    func prepareIndex(version: String) throws {
        try execute("""
            CREATE TABLE state (version TEXT NOT NULL);
            CREATE VIRTUAL TABLE documents USING fts5(body, metadata UNINDEXED, tokenize='trigram');
            CREATE TABLE short_terms (term TEXT NOT NULL, document INTEGER NOT NULL);
            CREATE INDEX short_terms_name ON short_terms(term);
            CREATE TABLE refs (ref TEXT NOT NULL, document INTEGER NOT NULL);
            CREATE INDEX refs_name ON refs(ref);
            """)
        try query("INSERT INTO state VALUES (?)", [version])
    }

    // Read optional text from a result column.
    static func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    // Describe the latest database failure.
    private func sqliteError() -> KnowledgeError {
        let message = String(cString: sqlite3_errmsg(connection))
        return .message("資料の索引を処理できません（\(message)）")
    }

    // Decode matched rows into reference documents.
    func queryDocuments(_ sql: String, _ arguments: [String]) throws -> [KnowledgeDocument] {
        var result: [KnowledgeDocument] = []
        try query(sql, arguments) { statement in
            if let json = Self.text(statement, 0),
               let doc = try? JSONDecoder().decode(KnowledgeDocument.self, from: Data(json.utf8)) {
                result.append(doc)
            }
        }
        return result
    }
}

actor KnowledgeIndex {
    private let inputs: [KnowledgeInput]
    private let directory: URL
    private let currentInputs: (@Sendable () throws -> [KnowledgeInput])?
    private var current: KnowledgeSnapshot?
    private var refreshing = false

    // Configure index sources, cache location and update checks.
    init(inputs: [KnowledgeInput], cacheDirectory: URL? = nil,
         currentInputs: (@Sendable () throws -> [KnowledgeInput])? = nil) {
        self.inputs = inputs
        directory = cacheDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.pych-ky.meeting", isDirectory: true)
        self.currentInputs = currentInputs
    }

    // Update the index from the current reference inventory.
    func refresh() async throws {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let inputs = inputs
        let directory = directory
        let existing = current
        let currentInputs = currentInputs
        let task = Task.detached(priority: .utility) {
            let inputs = try currentInputs?() ?? inputs
            let inventory = try Inventory(inputs)
            if existing?.version == inventory.version { return existing }
            return try KnowledgeSnapshot.build(inventory: inventory, inputs: inputs, directory: directory,
                                               currentInputs: currentInputs)
        }
        current = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // Return a usable view of the reference index.
    func snapshot() throws -> KnowledgeSnapshot {
        guard !refreshing, let current, try Inventory(currentInputs?() ?? inputs).version == current.version else {
            throw KnowledgeError.message("資料の索引を更新中です。この会議の資料検索は休止します")
        }
        return current
    }
}

struct KnowledgeSnapshot: Sendable {
    let version: String
    private let databaseURL: URL
    private let inputs: [KnowledgeInput]
    private let currentInputs: (@Sendable () throws -> [KnowledgeInput])?
    private let cloudPaths: Set<String>

    // Remember which files could leave the Mac, because a link can later point to another file.
    private init(version: String, databaseURL: URL, inputs: [KnowledgeInput],
                 currentInputs: (@Sendable () throws -> [KnowledgeInput])?) {
        self.version = version
        self.databaseURL = databaseURL
        self.inputs = inputs
        self.currentInputs = currentInputs
        cloudPaths = Set(inputs.filter(\.allowCloud).compactMap { try? $0.resolvedURL().path })
    }

    // Build or reuse the database for an inventory.
    fileprivate static func build(inventory: Inventory, inputs: [KnowledgeInput], directory: URL,
                                  currentInputs: (@Sendable () throws -> [KnowledgeInput])?) throws -> Self {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard fileType(directory) == .typeDirectory, chmod(directory.path, 0o700) == 0 else {
            throw KnowledgeError.message("資料の索引のアクセス権を設定できません")
        }
        let key = knowledgeDigest(knowledgeJSON(inputs))
        let target = directory.appendingPathComponent("v3-\(key).sqlite3")
        if fileType(target) == .typeRegular,
           chmod(target.path, 0o600) == 0,
           let database = try? KnowledgeDatabase(target, readOnly: true),
           (try? database.version()) == inventory.version {
            return .init(version: inventory.version, databaseURL: target, inputs: inputs,
                         currentInputs: currentInputs)
        }
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).sqlite3")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw KnowledgeError.message("資料の索引の一時ファイルを作れません") }
        close(fd)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let database = try KnowledgeDatabase(temporary, readOnly: false)
        let version = inventory.version
        try database.prepareIndex(version: version)
        try database.execute("BEGIN")
        for file in inventory.files {
            try Task.checkCancellation()
            for doc in makeDocuments(file) { try database.add(doc) }
        }
        for repository in inventory.repositories {
            try Task.checkCancellation()
            for doc in GitKnowledge.documents(repository) { try database.add(doc) }
        }
        try database.execute("COMMIT")
        guard try Inventory(inputs).version == version,
              rename(temporary.path, target.path) == 0 else {
            throw KnowledgeError.message("資料の索引を更新できませんでした")
        }
        return .init(version: version, databaseURL: target, inputs: inputs, currentInputs: currentInputs)
    }

    // Recheck excerpt versions and sharing permissions.
    func current(_ excerpts: [KnowledgeExcerpt], forCloud: Bool) -> Bool {
        var seen: Set<String> = []
        let unique = excerpts.map(\.document).filter { seen.insert($0.path + "\0" + $0.version).inserted }
        guard let live = liveInputs() else { return false }
        return unique.allSatisfy { document in
            isSelected(document, among: live, forCloud: forCloud) && document.current
        }
    }

    // Read every file the user allows to leave the Mac, for models that take whole documents.
    func cloudText() -> String {
        (liveInputs() ?? []).filter(\.allowCloud).compactMap { input in
            guard let url = try? input.resolvedURL(), cloudPaths.contains(url.path), let data = readKnowledgeFile(url) else { return nil }
            return String(data: data, encoding: .utf8)
        }.joined(separator: "\n\n")
    }

    // Read the sources still enabled by the user.
    private func liveInputs() -> [KnowledgeInput]? {
        guard let live = try? (currentInputs?() ?? inputs),
              (try? KnowledgeInput.validate(live)) != nil else { return nil }
        return live
    }

    // Match a document to an allowed reference source.
    private func isSelected(_ doc: KnowledgeDocument, among inputs: [KnowledgeInput], forCloud: Bool) -> Bool {
        if forCloud && (!doc.allowCloud || doc.head != nil) { return false }
        return inputs.contains { input in
            guard let url = try? input.resolvedURL() else { return false }
            if doc.head != nil { return input.kind == .git && url.path == doc.path }
            guard input.kind == .text else { return false }
            if forCloud { return input.allowCloud && url.path == doc.path }
            return url.path == doc.path ||
                (fileType(url) == .typeDirectory && doc.path.hasPrefix(url.path + "/"))
        }
    }

    // Find the sources needed to answer the latest turn.
    func search(question: String, history: [ConversationLine]) throws -> KnowledgeResult {
        let text = normalize(question)
        if Self.conversational(text) { return .conversational }
        guard let live = liveInputs() else { return .needsEvidence([], identified: false) }
        // Restrict search results to eligible documents.
        func eligible(_ doc: KnowledgeDocument) -> Bool {
            isSelected(doc, among: live, forCloud: false)
        }
        let database = try KnowledgeDatabase(databaseURL, readOnly: true)
        guard try database.version() == version else { return .needsEvidence([], identified: false) }
        let explicitKeys = prKeys(text)
        let commits = commitReferences(text)
        let workQuestion = Self.needsEvidence(text)
        let hasPRContext = history.contains { !prNumbers($0.text, includeBareNumber: false).isEmpty }
        let numbers = prNumbers(text, includeBareNumber: hasPRContext || workQuestion)
        let recentReference = history.reversed().first { line in
            !prNumbers(line.text).isEmpty || !commitReferences(line.text).isEmpty
        }?.text ?? ""
        var unresolvedFollowUp = false
        if explicitKeys.isEmpty, numbers.isEmpty, commits.isEmpty {
            // Find documents explicitly named in an utterance.
            func namedDocuments(_ utterance: String) throws -> [KnowledgeDocument] {
                let terms = knowledgeTerms(utterance)
                return try database.queryDocuments("""
                    SELECT DISTINCT metadata FROM documents JOIN refs ON document = documents.rowid
                    WHERE ref GLOB 'alias/*' AND instr(?, substr(ref, 7)) > 0
                    """, [utterance]).filter { doc in
                        eligible(doc) && doc.current && doc.prAliases.values.contains { labels in
                            labels.contains { registeredTitle($0, matches: utterance, terms: terms) }
                        }
                    }
            }
            var named = try namedDocuments(text)
            if named.isEmpty, text.contains("何の") || text.contains("どの") {
                let values = Self.factNumbers(text)
                if !values.isEmpty {
                    let terms = Self.factKeywords(text)
                    for line in history.suffix(6) {
                        let previous = normalize(line.text)
                        named += try namedDocuments(previous).filter { doc in
                            values.isSubset(of: Self.factNumbers(doc.body)) &&
                                doc.prAliases.values.joined().contains { label in
                                    previous.contains(label) && !Self.factKeywords(label).isDisjoint(with: terms)
                                }
                        }
                    }
                    if Set(named.flatMap(\.pr)).count > 1 { return .ambiguous }
                }
            }
            if named.isEmpty, ["変え", "変わ", "減ら", "増や", "回数"].contains(where: text.contains) {
                let terms = Self.factKeywords(text)
                for line in history.reversed() {
                    let previous = normalize(line.text)
                    let documents = try namedDocuments(previous)
                    guard !documents.isEmpty else { continue }
                    let shared = terms.intersection(Self.factKeywords(previous))
                    if !shared.isEmpty {
                        named = documents.filter { doc in shared.contains(where: normalize(doc.body).contains) }
                    }
                    unresolvedFollowUp = named.isEmpty
                    break
                }
            }
            if !named.isEmpty {
                let keys = Set(named.flatMap(\.pr))
                let previousNumbers = prNumbers(recentReference)
                let resolved = keys.count > 1 ? keys.filter { key in
                    previousNumbers.contains(where: { key.hasSuffix("/pull/" + $0) })
                } : keys
                guard resolved.count == 1, let key = resolved.first else { return .ambiguous }
                let docs = named.filter { $0.pr.contains(key) }
                return .needsEvidence(excerpts(docs, question: question), identified: true)
            }
        }
        let change = ["変更", "再試行", "リトライ", "プルリク", "コミット", "差分", "の理由"]
        let followUp = ["なぜ", "どうして", "理由", "目的", "経緯"].contains(where: text.contains) &&
            ["減ら", "増や", "変え", "直し", "削", "追加", "切り替", "それ", "そう"].contains(where: text.contains)
        let relatesToChange = followUp || change.contains(where: text.contains)
        let earlier = relatesToChange ? recentReference : ""
        let keys = explicitKeys.isEmpty && numbers.isEmpty && commits.isEmpty ? prKeys(earlier) : explicitKeys
        let requestedNumbers = numbers.isEmpty && keys.isEmpty && commits.isEmpty ? prNumbers(earlier) : numbers
        let requestedCommits = commits.isEmpty && keys.isEmpty && requestedNumbers.isEmpty ?
            commitReferences(earlier) : commits
        if let key = keys.last {
            let docs = try database.queryDocuments(
                "SELECT metadata FROM documents JOIN refs ON document = documents.rowid WHERE ref = ?", [key]
            )
            return .needsEvidence(excerpts(docs.filter(eligible), question: question), identified: true)
        }
        if let number = requestedNumbers.last {
            let docs = try database.queryDocuments(
                "SELECT metadata FROM documents JOIN refs ON document = documents.rowid WHERE ref LIKE ?", ["%/pull/\(number)"]
            )
            let valid = docs.filter { eligible($0) && $0.current }
            let availableKeys = Set(valid.flatMap(\.pr).filter { $0.hasSuffix("/pull/\(number)") })
            let selected = Self.selectPR(availableKeys, from: valid, question: text, history: history, number: number)
            if availableKeys.count > 1 && selected == nil { return .ambiguous }
            let matches = valid.filter { doc in selected.map { doc.pr.contains($0) } ?? false }
            return .needsEvidence(excerpts(matches, question: question), identified: selected != nil)
        }
        if let commit = requestedCommits.last {
            let docs = try database.queryDocuments(
                "SELECT metadata FROM documents JOIN refs ON document = documents.rowid WHERE ref LIKE ?", [commit + "%"]
            )
            let active = docs.filter { eligible($0) && $0.current }
            if active.count > 1 { return .ambiguous }
            return .needsEvidence(excerpts(active, question: question, includeDiff: true), identified: true)
        }
        let terms = Array(knowledgeTerms(text).prefix(16))
        let long = terms.filter { $0.count >= 3 }
        let short = terms.filter { $0.count <= 2 }
        var matches: [KnowledgeDocument] = []
        if !long.isEmpty {
            let fts = long.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
                .joined(separator: " OR ")
            matches = try database.queryDocuments(
                "SELECT metadata FROM documents WHERE documents MATCH ? ORDER BY bm25(documents) LIMIT 24", [fts]
            )
        }
        if !short.isEmpty {
            let placeholders = Array(repeating: "?", count: short.count).joined(separator: ",")
            matches += try database.queryDocuments("""
                SELECT metadata FROM documents JOIN short_terms ON document = documents.rowid
                WHERE term IN (\(placeholders)) GROUP BY documents.rowid ORDER BY count(*) DESC LIMIT 24
                """, short)
        }
        let personal = Self.personalQuestion(text)
        let relevant = matches.filter { doc in
            guard eligible(doc), workQuestion || registeredTitle(doc.title, matches: text, terms: terms) else { return false }
            if personal {
                return doc.head == nil && ["プロフィール", "経歴", "自己紹介", "担当業務"]
                    .contains(where: (doc.title + doc.body).contains)
            }
            return true
        }
        let selected = excerpts(relevant, question: question)
        if !selected.isEmpty || workQuestion || unresolvedFollowUp {
            return .needsEvidence(selected, identified: !selected.isEmpty)
        }
        return .conversational
    }

    // Resolve a pull request using the question and recent turns.
    private static func selectPR(_ keys: Set<String>, from docs: [KnowledgeDocument],
                                 question: String, history: [ConversationLine], number: String) -> String? {
        if keys.count <= 1 { return keys.first }
        let labels = keys.map { key in
            let repo = String(key.split(separator: "/pull/")[0])
            return (key: key, aliases: [repo] + docs.flatMap { $0.prAliases[key] ?? [] })
        }
        for line in [question] + history.reversed().map(\.text) {
            let numbers = prNumbers(line)
            guard numbers.isEmpty || numbers.contains(number) else { continue }
            let normalized = normalize(line)
            let matches = labels.filter { $0.aliases.contains(where: normalized.contains) }
            if !matches.isEmpty { return matches.count == 1 ? matches.first?.key : nil }
        }
        return nil
    }

    // Check whether the question names a registered title.
    private func registeredTitle(_ title: String, matches question: String, terms: [String]) -> Bool {
        let title = normalize(title)
        guard !title.isEmpty, title.count <= 32 else { return false }
        if title.count <= 2 || title.unicodeScalars.allSatisfy(\.isASCII) {
            return terms.contains(title)
        }
        return question.contains(title)
    }

    // Identify questions that require supporting material.
    static func needsEvidence(_ text: String) -> Bool {
        if conversational(normalize(text)) { return false }
        return ["コミット", "変更", "再試行", "社内", "仕様", "実装", "リポジトリ", "何を担当",
          "経歴", "自己紹介", "プロフィール", "用語", "略称", "呼び方"].contains(where: normalize(text).contains) ||
            !prNumbers(text, includeBareNumber: false).isEmpty || !commitReferences(text).isEmpty
    }

    // Recognize questions about the speaker or their work.
    static func personalQuestion(_ text: String) -> Bool {
        !isIntroduction(text) && ["自己紹介", "経歴", "プロフィール", "何を担当", "どんな仕事"]
            .contains(where: text.contains)
    }

    // Identify questions that require a fact stated in the conversation.
    static func knownFactQuestion(_ text: String) -> Bool {
        if personalQuestion(text) { return true }
        if asksWho(text) { return true }
        if deadlineCapabilityQuestion(text) != nil { return true }
        let domain = ["会議", "出張", "予定", "参加", "担当", "責任者", "当番", "期限", "日程", "集合",
                      "訪問", "打ち合わせ", "打ち合せ", "打合わせ", "打合せ", "締め切り", "連絡", "運用", "昼休み", "休憩"]
        guard domain.contains(where: text.contains) else { return false }
        let interrogatives = ["誰", "だれ", "どなた", "いつ", "何時", "何日", "何曜", "どこ", "何人", "何名"]
        if interrogatives.contains(where: text.contains) { return true }
        let end = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let status = ["決まっ", "決まり", "確定", "決定", "未定", "有無"]
        return (end.hasSuffix("か") || text.hasSuffix("？") || text.hasSuffix("?")) &&
            status.contains(where: text.contains)
    }

    // Detect a request for a person's identity.
    static func asksWho(_ text: String) -> Bool {
        ["誰が", "だれが", "どなたが", "誰ですか", "どなたですか"].contains(where: text.contains)
    }

    // Extract the time and action from a deadline question.
    static func deadlineCapabilityQuestion(_ text: String) -> (time: String, action: Set<String>)? {
        let text = normalize(text).replacingOccurrences(of: "本日", with: "今日")
        guard let limit = text.firstMatch(of: /(((?:今日|明日|明後日|今夜|当日|今週|来週|今月)(?:中|まで))|[月火水木金土日]曜日?まで|[0-9〇零一二三四五六七八九十]+(?:時間|時|分|日)(?:まで|以内)|期限まで)/),
              text.range(of: #"(?:そう(?:です|でしょう)|可能(?:です|でしょう)|できます|間に合います|[えけげせてねべめれい]ます)(?:か|[？?])"#,
                         options: .regularExpression) != nil else { return nil }
        let remainder = String(text[limit.range.upperBound...])
        let modal: Set<String> = ["そう", "でき", "できる", "です", "可能", "でしょう", "なり", "ませ"]
        let following = claimKeywords(remainder).subtracting(modal)
        let action = following.isEmpty ? claimKeywords(String(text[..<limit.range.lowerBound])) : following
        return (String(limit.output.0), action)
    }

    // Select terms for comparing factual statements.
    static func factKeywords(_ text: String) -> Set<String> {
        let generic: Set<String> = [
            "誰", "だれ", "どなた", "いつ", "何時", "何日", "何曜", "どこ", "何人", "何名",
            "今日", "明日", "昨日", "今週", "来週", "先週", "来月", "先月", "予定", "する", "い",
        ]
        return Set(knowledgeTerms(text).filter { $0.count >= 2 && !generic.contains($0) })
    }

    // Normalize quantities for comparison across utterances.
    static func factNumbers(_ text: String) -> Set<String> {
        let text = normalize(text)
        var values = Set(text.matches(of: /([0-9〇零一二三四五六七八九十百千万]+)(時|分|秒|日|人|名|回|件|階|月|席)/)
            .compactMap { match in
                let literal = String(match.1)
                return (prNumber(literal) ?? (literal == "0" ? "0" : nil)).map { $0 + match.2 }
            })
        if text.contains("正午") { values.insert("12時") }
        return values
    }

    // Identify terms that carry the substance of a claim.
    static func claimKeywords(_ text: String) -> Set<String> {
        let grammar: Set<String> = [
            "だ", "でし", "まし", "ません", "た", "っ", "れ", "し", "い", "いる", "ある", "あり",
            "よう", "なっ", "もと", "され", "なり", "なかっ", "から", "よる", "資料",
        ]
        return Set(knowledgeTerms(text).filter { term in
            guard !grammar.contains(term) else { return false }
            return term.count >= 2 || term.unicodeScalars.contains {
                (0x3400...0x9fff).contains($0.value) || CharacterSet.decimalDigits.contains($0)
            }
        })
    }

    // Recognize conversational turns that need no lookup.
    private static func conversational(_ text: String) -> Bool {
        let greetings = ["おはようございます", "お疲れさまです", "お疲れ様です", "こんにちは", "こんばんは",
                         "ありがとうございます", "よろしくお願いします", "そうですね", "それでですね"]
        return greetings.contains(text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))) ||
            isIntroduction(text) || (text.contains("自己紹介") && isOffer(text))
    }

    // Recognize offers and requests for permission.
    static func isOffer(_ text: String) -> Bool {
        let end = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return ["ましょうか", "てもいいですか", "ていいですか", "でもいいですか", "てよろしいですか"]
            .contains(where: end.hasSuffix)
    }

    // Recognize a speaker introducing their work.
    static func isIntroduction(_ text: String) -> Bool {
        !introductionTerms(text).isEmpty
    }

    // Find the topic the other speaker introduced about their work.
    static func introductionTerms(_ text: String) -> [String] {
        let unpunctuated = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let asks = ["ですか", "ますか", "でしょうか", "ください"].contains(where: unpunctuated.hasSuffix)
        guard !asks, !text.hasSuffix("？"), !text.hasSuffix("?") else { return [] }
        let role = text.range(of: #"(?:を担当(?:してい|しており)|の担当です|に携わって|として働いて|を務めて)"#,
                              options: .regularExpression) != nil
        let earlier = #"(?:です|と申します|こんにちは|初めまして|はじめまして)[。、\s]+(?:最近|普段|今は|現在|主に|(?:今週|今月)は)"#
        let recentWork = role ? text.range(of: #"^(?:最近|普段|今は|現在|主に)"#, options: .regularExpression) : nil
        let nameAndWork = role ? text.range(of: #"^[\p{L}・]{1,18}(?:です|と申します)[。、\s]+"#,
                                             options: .regularExpression) : nil
        guard let introduction = text.range(of: earlier, options: .regularExpression) ?? recentWork ?? nameAndWork,
              prNumbers(text, includeBareNumber: false).isEmpty, commitReferences(text).isEmpty
        else { return [] }
        let common: Set<String> = ["担当", "仕事", "社員", "取り組", "取り組み", "働い", "活動", "最近", "い", "やっ"]
        return knowledgeTerms(String(text[introduction.upperBound...])).filter {
            !common.contains($0) && $0.count >= 2
        }
    }

    // Rank candidate documents by search term matches.
    private func orderedDocuments(_ docs: [KnowledgeDocument], terms: [String]) -> [KnowledgeDocument] {
        guard docs.count > 1 else { return docs }
        // Weight exact term matches above partial matches.
        func score(_ doc: KnowledgeDocument) -> Int {
            let content = normalize(doc.title + "\n" + doc.body)
            let exact = Set(knowledgeTerms(content))
            return terms.reduce(0) { sum, term in
                sum + (exact.contains(term) ? 4 : (term.count >= 3 && content.contains(term) ? 1 : 0))
            }
        }
        let ranked = docs.enumerated().map { (offset: $0.offset, doc: $0.element, score: score($0.element)) }
        return ranked.sorted { left, right in
            left.score == right.score ? left.offset < right.offset : left.score > right.score
        }.map(\.doc)
    }

    // Select supporting passages from ranked documents.
    private func excerpts(_ docs: [KnowledgeDocument], question: String,
                          includeDiff: Bool = false) -> [KnowledgeExcerpt] {
        let terms = knowledgeTerms(question)
        var seen: Set<String> = []
        let unique = docs.filter { seen.insert([$0.path, $0.title, $0.body].joined(separator: "\0")).inserted }
        var result: [KnowledgeExcerpt] = []
        for doc in orderedDocuments(unique, terms: terms) where doc.current {
            var text = bestExcerpt(doc.body, terms: terms)
            if includeDiff, let diff = GitKnowledge.diff(for: doc, question: question) {
                let changedLines = diff.split(whereSeparator: \.isNewline).filter { line in
                    (line.hasPrefix("+") || line.hasPrefix("-")) &&
                        !line.hasPrefix("+++") && !line.hasPrefix("---")
                }.joined(separator: "\n")
                let change = bestExcerpt(changedLines, terms: terms)
                if !change.isEmpty { text = String(text.prefix(120)) + "\n" + String(change.prefix(359)) }
            }
            if !text.isEmpty { result.append(.init(document: doc, text: text)) }
            if result.count == 3 { break }
        }
        return result
    }

    // Locate the most relevant passage in a document.
    private func bestExcerpt(_ text: String, terms: [String]) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { line in
            line.trimmingCharacters(in: .whitespaces).range(
                of: #"^https?://\S+$"#, options: .regularExpression
            ) == nil
        }
        guard !lines.isEmpty else { return "" }
        let ranked = lines.enumerated().map { index, line in
            let normalized = normalize(line)
            let rank = terms.reduce(0) { sum, term in sum + (normalized.contains(term) ? 1 : 0) }
            return (index: index, rank: rank)
        }
        let center = ranked.max { left, right in
            left.rank == right.rank ? left.index > right.index : left.rank < right.rank
        }?.index ?? 0
        let lower = max(0, center - 1)
        let upper = min(lines.count, center + 4)
        let excerpt = lines[lower..<upper].joined(separator: "\n")
        if excerpt.count <= 480 { return excerpt }
        let relevant = lines[center]
        if relevant.count > 480, let term = terms.first(where: normalize(relevant).contains),
           let match = relevant.range(of: term, options: [.caseInsensitive, .widthInsensitive]) {
            let start = relevant.index(match.lowerBound, offsetBy: -100, limitedBy: relevant.startIndex)
                ?? relevant.startIndex
            return String(relevant[start...].prefix(480))
        }
        return String(relevant.prefix(480))
    }
}
