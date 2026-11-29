import Foundation
import AVFoundation

@MainActor
protocol RecordingInput: AnyObject {
    func start() async throws
    func drain() throws -> [CaptureFrame]
    func stop() -> CaptureStop
}

#if MEETING_TESTING
@MainActor
final class FixedInput: RecordingInput {
    private let mic: AVAudioFile
    private let zoom: AVAudioFile
    private var begin: UInt64 = 0
    private var offset: Int64 = 0
    private var playhead: Int64 = 0
    private var echo = CaptureVoice()
    init(directory: URL) throws {
        func open(_ name: String) throws -> AVAudioFile {
            let f = try AVAudioFile(forReading: directory.appendingPathComponent(name), commonFormat: .pcmFormatInt16, interleaved: false)
            guard f.processingFormat.channelCount == 1, f.processingFormat.sampleRate == 48_000 else { throw MeetingError("固定音声は48 kHzモノラルで指定してください") }
            return f
        }
        mic = try open("mic.wav")
        zoom = try open("zoom.wav")
        guard mic.length == zoom.length else { throw MeetingError("固定音声の長さが一致しません") }
    }
    func start() async throws {
        offset = playhead
        begin = DispatchTime.now().uptimeNanoseconds
        if let path = ProcessInfo.processInfo.environment["MEETING_TEST_CLOCK"] {
            try Data("\(begin)\n".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
    private func take(tail: Bool) throws -> [CaptureFrame] {
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        let end = min(mic.length, offset + Int64(Double(elapsed) * 0.000048))
        var frames: [CaptureFrame] = []
        while end - playhead >= 960 || (tail && playhead < end) {
            let n = min(960, end - playhead)
            func read(_ f: AVAudioFile) throws -> [Int16] {
                let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: UInt32(n))!
                try f.read(into: b, frameCount: UInt32(n))
                guard b.frameLength == n else { throw MeetingError("固定音声の途中で入力が途切れました") }
                return Array(UnsafeBufferPointer(start: b.int16ChannelData![0], count: Int(n)))
            }
            let m = try read(mic), z = try read(zoom)
            frames.append(CaptureFrame(start: playhead - offset, microphone: m, zoom: z, echoOnly: echo.echoOnly(microphone: m, zoom: z)))
            playhead += n
        }
        return frames
    }
    func drain() throws -> [CaptureFrame] { try take(tail: false) }
    func stop() -> CaptureStop { CaptureStop(frames: (try? take(tail: true)) ?? [], gaps: []) }
}
#endif

@MainActor
struct DeviceInputFactory {
    static func make() throws -> any RecordingInput {
        #if MEETING_TESTING
        if let directory = ProcessInfo.processInfo.environment["MEETING_TEST_INPUT"] {
            return try FixedInput(directory: URL(fileURLWithPath: directory))
        }
        #endif
        return LiveInput()
    }
}

@MainActor
private final class LiveInput: RecordingInput {
    let device = AudioCapture()
    func start() async throws { try await device.start() }
    func drain() throws -> [CaptureFrame] { try device.drain() }
    func stop() -> CaptureStop { device.stop() }
}
