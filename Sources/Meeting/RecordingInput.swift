// Supply live or recorded audio to the meeting controller.
#if MEETING_TESTING
import AVFoundation
import Foundation
#endif

@MainActor
protocol RecordingInput: AnyObject {
    // Begin or resume reading audio.
    func start() async throws
    // Return available audio frames.
    func drain() throws -> [CaptureFrame]
    // Stop reading and report remaining audio.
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
    // Pair synchronized microphone and Zoom recordings.
    init(directory: URL) throws {
        // Open a mono recording in the expected sample format.
        func open(_ name: String) throws -> AVAudioFile {
            let f = try AVAudioFile(forReading: directory.appendingPathComponent(name), commonFormat: .pcmFormatInt16, interleaved: false)
            guard f.processingFormat.channelCount == 1, f.processingFormat.sampleRate == 48_000 else { throw MeetingError("固定音声は48 kHzモノラルで指定してください") }
            return f
        }
        mic = try open("mic.wav")
        zoom = try open("zoom.wav")
        guard mic.length == zoom.length else { throw MeetingError("固定音声の長さが一致しません") }
    }
    // Resume playback at the saved position.
    func start() async throws {
        offset = playhead
        begin = DispatchTime.now().uptimeNanoseconds
        if let path = ProcessInfo.processInfo.environment["MEETING_TEST_CLOCK"] {
            try Data("\(begin)\n".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
    // Build frames up to the current playback position.
    private func take(tail: Bool) throws -> [CaptureFrame] {
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        let end = min(mic.length, offset + Int64(Double(elapsed) * 0.000048))
        var frames: [CaptureFrame] = []
        while end - playhead >= 960 || (tail && playhead < end) {
            let n = min(960, end - playhead)
            // Read the next samples from one fixture channel.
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
    // Advance fixture playback using elapsed time.
    func drain() throws -> [CaptureFrame] { try take(tail: false) }
    // End playback and retain the current position.
    func stop() -> CaptureStop { CaptureStop(frames: (try? take(tail: true)) ?? [], gaps: []) }
}
#endif

@MainActor
struct DeviceInputFactory {
    // Select the audio source for this session.
    static func make() throws -> any RecordingInput {
        #if MEETING_TESTING
        if let directory = ProcessInfo.processInfo.environment["MEETING_TEST_INPUT"] {
            return try FixedInput(directory: URL(fileURLWithPath: directory))
        }
        #endif
        return AudioCapture()
    }
}

extension AudioCapture: RecordingInput {}
