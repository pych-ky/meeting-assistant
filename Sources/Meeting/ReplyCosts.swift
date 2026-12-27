// Keep a daily record of what replies cost.

import Foundation

struct ModelUsage: Decodable, Sendable {
    struct Details: Decodable, Sendable { let cached_tokens, cache_write_tokens: Int? }

    let prompt_tokens, completion_tokens: Int
    let prompt_tokens_details: Details?
    // US dollars. Only OpenRouter reports what it charged.
    let cost: Double?

    var cacheRead: Int { prompt_tokens_details?.cached_tokens ?? 0 }
    var cacheWrite: Int { prompt_tokens_details?.cache_write_tokens ?? 0 }

    // Work out the price in US dollars.
    func cost(at rates: HostedModel.Rates) -> Double {
        Double(prompt_tokens - cacheRead - cacheWrite) * rates.input + Double(completion_tokens) * rates.output +
            Double(cacheRead) * (rates.cacheRead ?? rates.input) + Double(cacheWrite) * (rates.cacheWrite ?? rates.input)
    }
}

actor ReplyCosts {
    private static let header = "日付,モデル,送り先,回数,入力トークン,うちキャッシュ読み取り,うちキャッシュ書き込み,出力トークン,自腹の場合の金額（ドル）"
    nonisolated let file: URL
    private let report: @Sendable (String) -> Void
    private var failure: String?

    // Connect the record to its file and the display.
    init(file: URL, report: @escaping @Sendable (String) -> Void) {
        self.file = file
        self.report = report
    }

    // Add one request to today's total for the model and provider.
    func add(_ usage: ModelUsage, cost: Double?, model: HostedModel) {
        do {
            guard let cost else { throw MeetingModelError.unavailable(model.name + "の料金を確かめられません") }
            var lines = try Self.lines(of: file)
            let key = [Self.today(), model.id, model.provider.rawValue]
            var values = [1, usage.prompt_tokens, usage.cacheRead, usage.cacheWrite, usage.completion_tokens].map(Double.init) + [cost]
            let row = lines.lastIndex { $0.hasPrefix(key.joined(separator: ",") + ",") }
            // Leave a row that was edited into another form and start a new one.
            let earlier = row.map { lines[$0].split(separator: ",").dropFirst(key.count).compactMap { Double($0) } }
            if let earlier, earlier.count == values.count { values = zip(earlier, values).map(+) }
            let line = (key + values.dropLast().map { String(Int($0)) } + [String(format: "%.6f", values.last!)]).joined(separator: ",")
            if let row, earlier?.count == values.count { lines[row] = line } else { lines.append(line) }
            // The mark at the start lets Excel read the Japanese headings. Reading the file drops it.
            try Data(("\u{FEFF}" + lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
            failure = nil
        } catch {
            guard failure != error.localizedDescription else { return }
            failure = error.localizedDescription
            report("返答案の費用を記録できません（" + error.localizedDescription + "）")
        }
    }

    // Total this month's record in US dollars.
    nonisolated func monthTotal() throws -> Double {
        let month = Self.today().prefix(8)
        return try Self.lines(of: file).filter { $0.hasPrefix(month) }
            .compactMap { $0.split(separator: ",").last.flatMap { Double($0) } }.reduce(0, +)
    }

    // Read the record, or start one with its headings.
    private static func lines(of file: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [header] }
        return try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
    }

    // Name the day in the user's time zone.
    private static func today() -> String {
        Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }
}
