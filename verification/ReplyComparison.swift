// Compare reply candidates under a shared set of inputs.
import Foundation

struct ComparisonSource: Codable, Sendable {
    let id: String
    let excerpt: String
    let citation: String
}

struct ComparisonAttempt: Codable, Sendable {
    let target: String
    let history: [ConversationLine]
    let sources: [ComparisonSource]
    let action: String
    let mode: String
    let text: String
    let sourceIDs: [String]
    let supportingQuote: String
}

final class ComparisonTrace: @unchecked Sendable {
    @TaskLocal static var current: ComparisonTrace?
    private let lock = NSLock()
    private var attempts: [ComparisonAttempt] = []

    // Record the result of a generation attempt.
    func append(_ attempt: ComparisonAttempt) {
        lock.withLock { attempts.append(attempt) }
    }

    // Read the attempts collected so far.
    func snapshot() -> [ComparisonAttempt] {
        lock.withLock { attempts }
    }
}

private struct ComparisonInput: Decodable {
    let caseID: Int
    let history: [ConversationLine]
    let variants: [Variant]

    struct Variant: Decodable {
        let name: String
        let text: String?
    }
}

private struct ComparisonPlan: Decodable {
    let knowledge: [KnowledgeInput]
    let warmup: ComparisonInput
    let cases: [ComparisonInput]
    let controls: [ComparisonInput]
}

private struct ComparisonResult: Codable {
    let caseID: Int
    let variant: String
    let input: String?
    let status: String
    let elapsedMs: Int?
    let displayedText: String?
    let citations: [String]
    let attempts: [ComparisonAttempt]
    let error: String?
}

@main
private struct ReplyComparison {
    // Run the requested comparison plan.
    static func main() async throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let plan = try JSONDecoder().decode(
            ComparisonPlan.self, from: Data(contentsOf: output.appendingPathComponent("plan.json"))
        )
        let engine = ModelEngine()
        if let reason = engine.availability(for: .local) {
            FileHandle.standardError.write(Data((reason + "\n").utf8))
            exit(2)
        }
        let index = KnowledgeIndex(inputs: plan.knowledge,
                                   cacheDirectory: output.appendingPathComponent("cache", isDirectory: true))
        try await index.refresh()
        let snapshot = try await index.snapshot()
        let results = output.appendingPathComponent("results", isDirectory: true)
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)

        let remaining = (plan.cases + plan.controls).flatMap { item in
            item.variants.map { (item, $0) }
        }.filter { item, variant in
            !FileManager.default.fileExists(atPath: target(results, item, variant).path)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if !remaining.isEmpty {
            engine.prewarm(.local)
            let warmup = try await generate(plan.warmup, plan.warmup.variants[0], engine: engine, snapshot: snapshot)
            let log = output.appendingPathComponent("warmup-\(UUID().uuidString).json")
            try encoder.encode(warmup).write(to: log, options: .atomic)
        }

        for (item, variant) in remaining {
            let result = try await generate(item, variant, engine: engine, snapshot: snapshot)
            let url = target(results, item, variant)
            try encoder.encode(result).write(to: url, options: .atomic)
            print(item.caseID, variant.name, result.status, result.elapsedMs ?? 0)
            fflush(nil)
        }
    }

    // Resolve the destination of a comparison result.
    private static func target(_ directory: URL, _ item: ComparisonInput, _ variant: ComparisonInput.Variant) -> URL {
        directory.appendingPathComponent("\(item.caseID)-\(variant.name).json")
    }

    // Generate a reply for one input and model variant.
    private static func generate(_ item: ComparisonInput, _ variant: ComparisonInput.Variant, engine: ModelEngine,
                                 snapshot: KnowledgeSnapshot) async throws -> ComparisonResult {
        guard let question = variant.text, !question.isEmpty else {
            return .init(caseID: item.caseID, variant: variant.name, input: variant.text, status: "no_recognized_input",
                         elapsedMs: nil, displayedText: nil, citations: [], attempts: [], error: nil)
        }

        let trace = ComparisonTrace()
        let start = ContinuousClock.now
        var candidate: ReplyCandidate?
        var errorMessage: String?
        var status = "no_display"
        do {
            candidate = try await ComparisonTrace.$current.withValue(trace) {
                try await engine.reply(question: question, history: item.history, knowledge: snapshot, choice: .local,
                                       isCurrent: { true }, deadline: start.advanced(by: .seconds(6)))
            }
            if let selected = candidate, await engine.validate(selected, knowledge: snapshot) {
                status = "display"
            } else {
                candidate = nil
            }
        } catch {
            status = "error"
            errorMessage = error.localizedDescription
        }
        let elapsed = start.duration(to: .now).components
        let milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        return .init(caseID: item.caseID, variant: variant.name, input: variant.text, status: status,
                     elapsedMs: milliseconds, displayedText: candidate?.text, citations: candidate?.citations ?? [],
                     attempts: trace.snapshot(), error: errorMessage)
    }
}
