// Align microphone and Zoom packets on the recording timeline.
import Foundation

enum AudioSource: String, Codable, CaseIterable, Sendable {
    case mic, zoom

    var label: String {
        switch self {
        case .mic: "自分"
        case .zoom: "相手側"
        }
    }
}

struct CaptureFrame: Sendable {
    static let rate = 48_000
    static let block = 960

    let start: Int64
    let microphone: [Int16]
    let zoom: [Int16]
    let echoOnly: Bool
}

struct CaptureGap: Codable, Equatable, Sendable {
    let source: AudioSource
    let startFrame: Int64
    let endFrame: Int64
}

struct CaptureStop: Sendable {
    let frames: [CaptureFrame]
    let gaps: [CaptureGap]
}

// The meeting controller serializes start, drain and stop. Audio callbacks only touch the rings.
final class AudioCapture: @unchecked Sendable {
    private let micRing = CaptureRing()
    private let zoomRing = CaptureRing()
    private var microphone: MicrophoneAudioDevice?
    private var zoom: ZoomAudioDevice?
    private var micTimeline = CaptureTimeline()
    private var zoomTimeline = CaptureTimeline()
    private var voice = CaptureVoice()
    private var origin: UInt64 = 0
    private var routeCheck: UInt64 = 0
    private var position: Int64 = 0
    private var recordingError = false

    // Start both audio sources on a common clock.
    func start() async throws {
        try await MicrophoneAudioDevice.authorize()
        try Task.checkCancellation()
        do {
            microphone = try MicrophoneAudioDevice(micRing)
            zoom = try ZoomAudioDevice(zoomRing)
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if micRing.lastArrival > 0, zoomRing.lastArrival > 0 {
                    origin = captureHostTime()
                    routeCheck = origin
                    micRing.arm()
                    zoomRing.arm()
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            if micRing.lastArrival == 0 {
                throw CaptureFailure.reason("マイクから音声が届きませんでした。入力機器とマイクの許可を確認してください。")
            }
            throw CaptureFailure.reason("Zoomから音声が届きませんでした。「スピーカーのテスト」を鳴らしながら録音をやり直してください。システムオーディオの録音許可も確認してください。")
        } catch {
            _ = stop()
            throw error
        }
    }

    // Collect frames available at the current recording position.
    func drain() throws -> [CaptureFrame] {
        guard origin > 0 else { return [] }
        let now = captureHostTime()
        do {
            acceptPackets()
            if micRing.lostSamples || zoomRing.lostSamples || micTimeline.discontinuous || zoomTimeline.discontinuous {
                throw CaptureFailure.reason("音声を連続して取得できませんでした。取得済みの音声と欠けた範囲を記録します。")
            }
            if secondsSince(micRing.lastArrival, until: now) > 1.5 {
                throw CaptureFailure.reason("マイクから音声が届かなくなりました。")
            }
            if secondsSince(zoomRing.lastArrival, until: now) > 1.5 {
                throw CaptureFailure.reason("Zoomから音声が届かなくなりました。")
            }
            if secondsSince(routeCheck, until: now) > 0.5 {
                try microphone?.checkRoute()
                try zoom?.checkRoute()
                routeCheck = now
            }
        } catch {
            recordingError = true
            throw error
        }
        return try drainCapture(at: frame(at: now))
    }

    // Drain buffered audio through the requested boundary.
    private func drainCapture(at boundary: Int64) throws -> [CaptureFrame] {
        guard micTimeline.gaps.isEmpty, zoomTimeline.gaps.isEmpty else {
            throw CaptureFailure.reason("録音の途中で音声が欠けました。取得済みの音声と欠けた範囲を記録します。")
        }
        let lastCommonFrame = min(micTimeline.end, zoomTimeline.end, boundary)
        return makeFrames(until: lastCommonFrame, flush: false)
    }

    // Stop both devices and report any remaining frames or loss.
    func stop() -> CaptureStop {
        let boundary = captureHostTime()
        microphone?.stop()
        zoom?.stop()
        microphone = nil
        zoom = nil
        defer {
            micRing.reset()
            zoomRing.reset()
            micTimeline = CaptureTimeline()
            zoomTimeline = CaptureTimeline()
            voice = CaptureVoice()
            position = 0
            origin = 0
            routeCheck = 0
            recordingError = false
        }
        guard origin > 0 else { return CaptureStop(frames: [], gaps: []) }
        acceptPackets()
        return finishCapture(at: frame(at: boundary), lost: recordingError || micRing.lostSamples || zoomRing.lostSamples)
    }

    // Close the capture interval at its last usable frame.
    private func finishCapture(at boundary: Int64, lost: Bool) -> CaptureStop {
        micTimeline.finish()
        zoomTimeline.finish()
        let end = min(max(micTimeline.end, zoomTimeline.end), boundary)
        let inputs: [(AudioSource, Int64, [Range<Int64>])] = [
            (.mic, micTimeline.end, micTimeline.gaps), (.zoom, zoomTimeline.end, zoomTimeline.gaps),
        ]
        var gaps = inputs.flatMap { source, _, ranges -> [CaptureGap] in
            return ranges.compactMap { range in
                let stop = min(range.upperBound, end)
                guard range.lowerBound < stop else { return nil }
                return CaptureGap(source: source, startFrame: range.lowerBound, endFrame: stop)
            }
        }
        if lost || micTimeline.discontinuous || zoomTimeline.discontinuous || !gaps.isEmpty {
            for (source, through, _) in inputs where through < end {
                gaps.append(CaptureGap(source: source, startFrame: through, endFrame: end))
            }
        }
        gaps.sort { ($0.startFrame, $0.source.rawValue) < ($1.startFrame, $1.source.rawValue) }
        return CaptureStop(frames: makeFrames(until: end, flush: true), gaps: gaps)
    }

    #if MEETING_TESTING
    // Queue simulated packets for both audio sources.
    private func appendTestPackets(microphone: [CapturePacket], zoom: [CapturePacket]) {
        for packet in microphone { micTimeline.append(packet, at: Double(packet.hostTime)) }
        for packet in zoom { zoomTimeline.append(packet, at: Double(packet.hostTime)) }
    }

    // Read simulated packets through the live capture path.
    func drainTestCapture(microphone: [CapturePacket], zoom: [CapturePacket], boundary: Int64) throws -> [CaptureFrame] {
        appendTestPackets(microphone: microphone, zoom: zoom)
        return try drainCapture(at: boundary)
    }

    // End a simulated session at a controlled boundary.
    func finishTestCapture(microphone: [CapturePacket], zoom: [CapturePacket], boundary: Int64, lost: Bool = true) -> CaptureStop {
        appendTestPackets(microphone: microphone, zoom: zoom)
        return finishCapture(at: boundary, lost: lost)
    }
    #endif

    // Move device packets onto their channel timelines.
    private func acceptPackets() {
        for packet in micRing.read() {
            micTimeline.append(packet, at: Double(frame(at: packet.hostTime)))
        }
        for packet in zoomRing.read() {
            zoomTimeline.append(packet, at: Double(frame(at: packet.hostTime)))
        }
    }

    // Convert host time to a recording frame offset.
    private func frame(at time: UInt64) -> Int64 {
        let seconds = time < origin ? -captureSeconds(origin - time) : captureSeconds(time - origin)
        return Int64((seconds * Double(CaptureFrame.rate)).rounded())
    }

    // Measure elapsed capture time in seconds.
    private func secondsSince(_ time: UInt64, until now: UInt64) -> Double {
        time < now ? captureSeconds(now - time) : 0
    }

    // Combine aligned samples from the two channels.
    private func makeFrames(until end: Int64, flush: Bool) -> [CaptureFrame] {
        var frames: [CaptureFrame] = []
        while position < end {
            let count = min(CaptureFrame.block, Int(end - position))
            if count < CaptureFrame.block && !flush { break }
            let mic = micTimeline.take(start: position, count: count)
            let remote = zoomTimeline.take(start: position, count: count)
            frames.append(CaptureFrame(
                start: position, microphone: mic, zoom: remote, echoOnly: voice.echoOnly(microphone: mic, zoom: remote)
            ))
            position += Int64(count)
        }
        return frames
    }
}

private struct CaptureTimeline {
    private struct Chunk {
        let start: Double
        let end: Double
        let samples: [Float]
    }

    private var pending: (CapturePacket, Double)?
    private var chunks: [Chunk] = []
    private(set) var end: Int64 = 0
    private(set) var discontinuous = false
    private(set) var gaps: [Range<Int64>] = []

    // Place a packet at its expected position in the stream.
    mutating func append(_ packet: CapturePacket, at start: Double) {
        guard !discontinuous else { return }
        if let (previous, previousStart) = pending {
            let span = duration(previous)
            let expected = previousStart + span
            let difference = start - expected
            if difference < -Double(CaptureFrame.rate) * 0.12 || start <= previousStart {
                discontinuous = true
                return
            }
            // Small differences come from clock drift. Larger forward jumps leave samples missing.
            let previousEnd = abs(difference) < max(3, span * 0.02) ? start : expected
            add(previous, start: previousStart, end: min(previousEnd, start))
            if previousEnd < start {
                let firstMissing = max(0, Int64(previousEnd.rounded(.up)))
                let nextSample = Int64(start.rounded(.up))
                if firstMissing < nextSample { gaps.append(firstMissing..<nextSample) }
            }
        }
        pending = (packet, start)
    }

    // Flush the last pending packet.
    mutating func finish() {
        if let (packet, start) = pending {
            add(packet, start: start, end: start + duration(packet))
            pending = nil
        }
    }

    // Convert the packet length to recording frames.
    private func duration(_ packet: CapturePacket) -> Double {
        Double(packet.samples.count) * Double(CaptureFrame.rate) / packet.sampleRate
    }

    // Add resampled audio to the channel buffer.
    private mutating func add(_ packet: CapturePacket, start: Double, end: Double) {
        guard end > 0, end > start else { return }
        chunks.append(Chunk(start: start, end: end, samples: packet.samples))
        self.end = max(self.end, Int64(end.rounded(.up)))
    }

    // Consume a frame range from the channel.
    mutating func take(start: Int64, count: Int) -> [Int16] {
        let through = start + Int64(count)
        var result = [Int16](repeating: 0, count: count)
        for chunk in chunks {
            let first = max(start, Int64(chunk.start.rounded(.up)))
            let last = min(through, Int64(chunk.end.rounded(.up)))
            guard first < last else { continue }
            let ratio = Double(chunk.samples.count) / (chunk.end - chunk.start)
            for index in first..<last {
                let sample = (Double(index) - chunk.start) * ratio
                let lower = min(Int(sample), chunk.samples.count - 1)
                let upper = min(lower + 1, chunk.samples.count - 1)
                let weight = Float(sample - Double(lower))
                let value = chunk.samples[lower] * (1 - weight) + chunk.samples[upper] * weight
                if value.isFinite {
                    result[Int(index - start)] = Int16(clamping: Int((min(max(value, -1), 1) * 32767).rounded()))
                }
            }
        }
        chunks.removeAll { $0.end <= Double(through) }
        return result
    }
}

struct CaptureVoice {
    private static let decimation = 8
    private static let maximumDelay = 1200
    private static let minimumVoiceRMS = 180.0
    private var remoteHistory: [Double] = []

    // Detect speech activity in a block of samples.
    static func isVoiced(_ samples: [Int16]) -> Bool {
        guard !samples.isEmpty else { return false }
        let squares = samples.reduce(0.0) { sum, value in
            sum + Double(value) * Double(value)
        }
        return squares > Double(samples.count) * minimumVoiceRMS * minimumVoiceRMS
    }

    // Check whether microphone activity can be explained by Zoom playback.
    mutating func echoOnly(microphone: [Int16], zoom: [Int16]) -> Bool {
        let right = Self.decimate(zoom)
        remoteHistory.append(contentsOf: right)
        let maximumHistory = Self.maximumDelay + right.count
        if remoteHistory.count > maximumHistory {
            remoteHistory.removeFirst(remoteHistory.count - maximumHistory)
        }
        guard Self.isVoiced(microphone), remoteHistory.contains(where: { $0 != 0 }) else { return false }
        let left = Self.decimate(microphone)
        guard left.count == right.count, left.count >= 80 else { return false }

        let mean = left.reduce(0, +) / Double(left.count)
        let centered = left.map { $0 - mean }
        let leftSquared = centered.reduce(0) { $0 + $1 * $1 }
        guard leftSquared > 0 else { return false }

        for start in 0...remoteHistory.count - left.count {
            var rightSum = 0.0
            var rightSquared = 0.0
            var crossProduct = 0.0
            for (offset, value) in centered.enumerated() {
                let remote = remoteHistory[start + offset]
                rightSum += remote
                rightSquared += remote * remote
                crossProduct += value * remote
            }
            rightSquared -= rightSum * rightSum / Double(left.count)
            // Strong correlation and a plausible gain are required before suppressing microphone speech.
            if rightSquared > 0, leftSquared < rightSquared * 4,
               crossProduct * crossProduct > 0.81 * leftSquared * rightSquared {
                let residualSquared = max(0, leftSquared - crossProduct * crossProduct / rightSquared)
                if residualSquared <= Double(left.count) * Self.minimumVoiceRMS * Self.minimumVoiceRMS {
                    return true
                }
            }
        }
        return false
    }

    // Reduce the sample count for echo comparison.
    private static func decimate(_ samples: [Int16]) -> [Double] {
        stride(from: 0, to: samples.count, by: Self.decimation).map { start in
            let chunk = samples[start..<min(start + Self.decimation, samples.count)]
            return Double(chunk.reduce(0) { $0 + Int($1) }) / Double(chunk.count)
        }
    }
}
