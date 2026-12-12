// Record timing events for controlled meeting checks.
#if MEETING_TESTING
import Darwin
import Dispatch
import Foundation

enum TimingTrace {
    struct Context: Sendable {
        let stream: String
        let turnFrame: Int64
        let revision: Int
    }

    struct Span {
        private let name: String
        private let context: Context
        private let id: String

        // Record the start of a timed operation.
        fileprivate init(_ name: String, context: Context, detail: String?) {
            self.name = name
            self.context = context
            id = UUID().uuidString
            emit(name, context: context, phase: "begin", id: id, detail: detail)
        }

        // Close a span with its result and end time.
        func finish(_ result: String, at ns: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            emit(name, context: context, phase: "end", id: id, detail: result, at: ns)
        }
    }

    @TaskLocal static var context: Context?

    private struct Event: Encodable {
        let ns: UInt64
        let stream: String
        let turnFrame: Int64
        let revision: Int
        let event: String
        let phase: String?
        let span: String?
        let detail: String?
        let fields: [String: Int64]?
    }

    private final class Writer: Sendable {
        private let queue = DispatchQueue(label: "meeting.timing-trace", qos: .utility)
        private let descriptor: Int32

        // Open the requested trace destination.
        init?(path: String) {
            descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
        }

        // Close the trace file descriptor.
        deinit { close(descriptor) }

        // Queue an event for serialization.
        func append(_ event: Event) {
            queue.async { [self] in
                guard var data = try? JSONEncoder().encode(event) else { return }
                data.append(0x0a)
                data.withUnsafeBytes { buffer in
                    guard let start = buffer.baseAddress else { return }
                    var offset = 0
                    while offset < buffer.count {
                        let written = Darwin.write(descriptor, start.advanced(by: offset), buffer.count - offset)
                        if written > 0 { offset += written }
                        else if written == -1 && errno == EINTR { continue }
                        else { break }
                    }
                }
            }
        }

        // Wait for queued writes to complete.
        func flush() { queue.sync {} }
    }

    private static let writer = ProcessInfo.processInfo.environment["MEETING_TEST_TRACE"].flatMap(Writer.init(path:))
    static var enabled: Bool { writer != nil }

    // Record an instantaneous trace event.
    static func point(_ name: String, context: Context? = context, detail: String? = nil,
                      fields: [String: Int64] = [:], at ns: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        emit(name, context: context, detail: detail, fields: fields, at: ns)
    }

    // Start a span when tracing is enabled.
    static func begin(_ name: String, context: Context? = context, detail: String? = nil) -> Span? {
        guard enabled, let context else { return nil }
        return Span(name, context: context, detail: detail)
    }

    // Measure synchronous work and record its outcome.
    static func measure<Value>(_ name: String, detail: String? = nil, _ operation: () throws -> Value) rethrows -> Value {
        guard let span = begin(name, detail: detail) else { return try operation() }
        do {
            let value = try operation()
            span.finish("completed")
            return value
        } catch {
            span.finish(outcome(error))
            throw error
        }
    }

    // Measure asynchronous work and record its outcome.
    static func measure<Value>(_ name: String, detail: String? = nil,
                               isolation: isolated (any Actor)? = #isolation,
                               _ operation: () async throws -> Value) async rethrows -> Value {
        guard let span = begin(name, detail: detail) else { return try await operation() }
        do {
            let value = try await operation()
            span.finish("completed")
            return value
        } catch {
            span.finish(outcome(error))
            throw error
        }
    }

    // Classify a failure for the timing trace.
    static func outcome(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let failure = error as? MeetingModelError {
            switch failure {
            case .deadline: return "deadline"
            case .context: return "context_limit"
            case .unavailable: return "unavailable"
            case .invalidResult: return "invalid"
            case .evidenceChanged: return "evidence_changed"
            default: break
            }
        }
        return "error"
    }

    // Finish pending trace output.
    static func flush() { writer?.flush() }

    // Attach timing and turn metadata to a trace event.
    private static func emit(_ name: String, context: Context?, phase: String? = nil, id: String? = nil,
                             detail: String? = nil, fields: [String: Int64] = [:],
                             at ns: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard let writer, let context else { return }
        writer.append(Event(ns: ns, stream: context.stream, turnFrame: context.turnFrame,
                            revision: context.revision, event: name, phase: phase, span: id,
                            detail: detail, fields: fields.isEmpty ? nil : fields))
    }
}
#endif
