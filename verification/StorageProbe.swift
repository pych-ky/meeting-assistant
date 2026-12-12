// Exercise saving and recovery with synthetic audio.
import AVFoundation
import Darwin
import Foundation

@main
struct Probe {
    // Create a stereo sample block with distinct microphone and Zoom tones.
    static func audio(frames: Int, silent: Bool = false) -> Data {
        var result = Data()
        let samples: [Int16] = (0..<frames).flatMap { i in
            let mic = silent ? 0 : Int16(9_000 * sin(Double(i) * 480 * 2 * .pi / 48_000))
            let zoom = silent ? 0 : Int16(2_000 * sin(Double(i) * 1200 * 2 * .pi / 48_000))
            return [mic.littleEndian, zoom.littleEndian]
        }
        samples.withUnsafeBytes { result.append(contentsOf: $0) }
        return result
    }

    // Signal a checkpoint to the controlling process.
    static func say(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    // Return controlled recognition results for stored audio.
    static func recognize(_ input: StoredAudio, _ source: AudioSource) async throws -> [Utterance] {
        say("recognize \(input.segment) \(source.rawValue)")
        let mode = ProcessInfo.processInfo.environment["TEST_RECOGNIZE"]
        if mode == "fail-zoom", source == .zoom { throw StorageError.problem("模擬認識停止") }
        if mode == "empty" { return [] }
        return [Utterance(
            source: source,
            segment: input.segment,
            startFrame: input.startFrame,
            endFrame: input.startFrame + input.frameCount,
            text: source == .mic ? "自分の最後の発言。" : "相手の最後の発言。"
        )]
    }

    // Simulate summary generation at the requested checkpoint.
    static func summarize(_ id: String, _ values: [Utterance]) async throws -> String {
        say("summarize \(id) \(values.count)")
        if ProcessInfo.processInfo.environment["TEST_SUMMARIZE"] == "fail" {
            throw StorageError.problem("模擬要約停止")
        }
        return "## 要点\n\n" + values.map(\.text).joined(separator: "\n") + "\n"
    }

    // Check echo classification with synthetic channels.
    static func verifyEcho() {
        let remote = (0..<960).map { Int16(7_000 * sin(2 * .pi * Double($0) / 48)) }
        let myself = (0..<960).map { Int16(2_800 * sin(2 * .pi * Double($0) / 120)) }
        var voice = CaptureVoice()
        precondition(voice.echoOnly(microphone: remote, zoom: remote), "Echo alone should be suppressed")
        let mixed = zip(remote, myself).map(+)
        voice = CaptureVoice()
        precondition(!voice.echoOnly(microphone: mixed, zoom: remote), "Concurrent speech at 40% RMS was removed")
    }

    struct InteriorFixture {
        var source: AudioSource = .mic
        var gaps: [Range<Int64>] = [1920..<5760]
        var boundary: Int64 = 7680
        var silent = false
        var jitter = false
        var shortTail = false

        // Select a capture scenario for the probe.
        init(_ mode: String) {
            switch mode {
            case "capture-interior-zoom": source = .zoom
            case "capture-interior-multiple":
                gaps.append(6720..<13440)
                boundary = 15360
            case "capture-interior-cut": boundary = 2400
            case "capture-interior-tail": shortTail = true
            case "capture-interior-normal-tail":
                gaps = []
                shortTail = true
            case "capture-interior-quiet": silent = true
            case "capture-interior-silent":
                gaps = []
                silent = true
            case "capture-interior-jitter":
                gaps = []
                jitter = true
            default: break
            }
        }

        // Construct input packets for one audio source.
        func packets(for channel: AudioSource) -> [CapturePacket] {
            let end = max(7680, boundary)
            let starts = stride(from: Int64(0), to: end, by: 960)
            return starts.compactMap { frame in
                if channel == source, gaps.contains(where: { $0.contains(frame) }) { return nil }
                if channel == source, shortTail, frame == 6720 { return nil }
                let shifted = jitter && channel == source && frame % 1920 == 960 && frame != 6720 ? frame + 8 : frame
                let amplitude: Float = silent ? 0 : channel == .mic ? 0.1 : 0.05
                return CapturePacket(hostTime: UInt64(shifted), sampleRate: 48_000,
                                     samples: Array(repeating: amplitude, count: 960))
            }
        }

        var expectedGaps: [CaptureGap] {
            var expected = gaps.map {
                CaptureGap(source: source, startFrame: $0.lowerBound, endFrame: min($0.upperBound, boundary))
            }
            if shortTail, !expected.isEmpty {
                expected.append(CaptureGap(source: source, startFrame: 6720, endFrame: boundary))
            }
            return expected
        }
    }

    // Exercise a gap inside a recording.
    static func captureInterior(_ record: MeetingRecord, mode: String) async throws {
        let fixture = InteriorFixture(mode)
        let mic = fixture.packets(for: .mic)
        let zoom = fixture.packets(for: .zoom)
        let capture = AudioCapture()
        var frames = try capture.drainTestCapture(microphone: Array(mic.prefix(2)), zoom: Array(zoom.prefix(2)), boundary: 960)
        precondition(frames.count == 1 && frames[0].start == 0)
        do {
            frames += try capture.drainTestCapture(microphone: Array(mic.dropFirst(2)), zoom: Array(zoom.dropFirst(2)),
                                                    boundary: fixture.boundary)
            precondition(fixture.gaps.isEmpty, "Streaming did not stop on missing input")
        } catch {
            guard !fixture.gaps.isEmpty, error.localizedDescription.contains("録音の途中") else { throw error }
        }
        let tail = capture.finishTestCapture(microphone: [], zoom: [], boundary: fixture.boundary, lost: false)
        precondition(tail.gaps == fixture.expectedGaps, "Missing input range did not match")
        frames += tail.frames
        let own = frames.flatMap(\.microphone)
        let other = frames.flatMap(\.zoom)
        for channel in AudioSource.allCases {
            let samples = channel == .mic ? own : other
            precondition(samples.count == fixture.boundary)
            for (index, sample) in samples.enumerated() {
                let frame = Int64(index)
                let absent = channel == fixture.source && (
                    fixture.gaps.contains { $0.contains(frame) } || (fixture.shortTail && frame >= 6720)
                )
                precondition((sample == 0) == (fixture.silent || absent), "PCM did not match the original sample coverage")
            }
        }
        try await record.noteCaptureGaps(tail.gaps, segment: 0, base: 0)
        let stereo = zip(own, other).flatMap { [$0.littleEndian, $1.littleEndian] }
        try await record.appendPCM(stereo.withUnsafeBytes { Data($0) }, segment: 0)
        if mode == "capture-interior-crash" {
            try await record.flush()
            say("stop:interior-gap")
            raise(SIGSTOP)
        }
        if fixture.silent {
            for source in AudioSource.allCases {
                try await record.markRecognized(source, segment: 0, throughFrame: fixture.boundary, hadSpeech: false)
            }
        }
    }

    // Exercise recording loss at the capture boundary.
    static func captureLoss(_ record: MeetingRecord, silent: Bool, resume: Bool) async throws {
        // Build a packet with controlled timing and amplitude.
        func packet(at frame: UInt64, amplitude: Float) -> CapturePacket {
            CapturePacket(hostTime: frame, sampleRate: 48_000, samples: Array(repeating: amplitude, count: 960))
        }
        let microphone = [0, 960, 1920].map { packet(at: $0, amplitude: silent ? 0 : 0.1) }
        let zoom = [0, 960].map { packet(at: $0, amplitude: silent ? 0 : 0.05) }
        let capture = AudioCapture()
        let tail = capture.finishTestCapture(microphone: microphone, zoom: zoom, boundary: 2390)
        precondition(tail.frames.reduce(0) { $0 + $1.microphone.count } == 2390)
        precondition(tail.gaps == [CaptureGap(source: .zoom, startFrame: 1920, endFrame: 2390)])
        let last = tail.frames.last!
        precondition(last.start == 1920 && last.zoom.allSatisfy { $0 == 0 })
        precondition(silent || last.microphone.allSatisfy { $0 != 0 })

        try await record.noteCaptureGaps(tail.gaps, segment: 0, base: 0)
        let frames = resume ? tail.frames.dropLast() : tail.frames[...]
        let samples = frames.flatMap { frame in
            zip(frame.microphone, frame.zoom).flatMap { [$0.littleEndian, $1.littleEndian] }
        }
        try await record.appendPCM(samples.withUnsafeBytes { Data($0) }, segment: 0)
        if resume {
            // The missing tail never reached disk and new recording reuses its playback position.
            try await record.flush()
            try await record.appendPCM(audio(frames: 600), segment: 1)
            return
        }
        if !silent {
            try await record.appendUtterances([
                Utterance(source: .mic, segment: 0, startFrame: 1920, endFrame: 2390, text: "相手側が切れた後の発言。"),
                Utterance(source: .zoom, segment: 0, startFrame: 0, endFrame: 1920, text: "音声が切れる前の発言。"),
            ])
        }
        for source in AudioSource.allCases {
            try await record.markRecognized(source, segment: 0, throughFrame: 2390, hadSpeech: !silent)
        }
    }

    // Run the selected storage operation in the fixture directory.
    static func main() async {
        let arguments = CommandLine.arguments
        let command = arguments[1]
        let home = URL(filePath: arguments[2])
        do {
            if command == "echo" {
                verifyEcho()
                return
            }
            if command == "inspect" {
                let file = try AVAudioFile(forReading: home, commonFormat: .pcmFormatFloat32, interleaved: false)
                let capacity = AVAudioFrameCount(file.length)
                let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)!
                try file.read(into: pcm)
                let left = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
                let right = UnsafeBufferPointer(start: pcm.floatChannelData![1], count: Int(pcm.frameLength))
                let energy = [left, right].map { $0.reduce(Float(0)) { $0 + $1 * $1 } }
                print("\(file.length) \(file.fileFormat.sampleRate) \(file.fileFormat.channelCount) \(energy[0]) \(energy[1])")
                return
            }
            let storage = try MeetingStorage(
                recordsDir: home.appending(path: "records"),
                summariesDir: home.appending(path: arguments.count > 3 && command == "recover" ? arguments[3] : "summaries")
            )
            if command == "recover" {
                var failed = false
                for record in try storage.recoverable(report: { say($0); failed = true }) {
                    do {
                        let saved = try await record.finish(recognize: recognize, summarize: summarize)
                        say("recovered \(record.id) \(saved.wasAlreadyComplete)")
                    } catch {
                        say(error.localizedDescription)
                        failed = true
                    }
                }
                exit(failed ? 1 : 0)
            }

            let record = try storage.create()
            say(record.id)
            if command == "lock" {
                say("stop:lock")
                raise(SIGSTOP)
                return
            }

            let frames = arguments.count > 3 ? Int(arguments[3])! : 10_001
            let silent = arguments.count > 4 && arguments[4] == "silent"
            if command.hasPrefix("capture-interior") {
                try await captureInterior(record, mode: command)
            } else if command.hasPrefix("capture-loss") {
                try await captureLoss(record, silent: command == "capture-loss-quiet", resume: command == "capture-loss-resume")
            } else if command == "disk" {
                do {
                    try await record.appendPCM(audio(frames: 240_000), segment: 0)
                    throw StorageError.problem("書き込み障害が再現しません")
                } catch {
                    say("write failed \(error.localizedDescription)")
                    let lengths = await record.lengths()
                    precondition(lengths.accepted == 0 && lengths.committed == 0)
                }
                unsetenv("TEST_DISK")
                try await record.checkWritable()
                try await record.appendPCM(audio(frames: frames), segment: 1)
            } else {
                try await record.appendPCM(audio(frames: frames, silent: silent), segment: 0)
                if command == "empty-crash" {
                    say("stop:empty-crash")
                    raise(SIGSTOP)
                }
                if !silent {
                    let mic = Utterance(source: .mic, segment: 0, startFrame: 0, endFrame: Int64(frames), text: "自分の最後の発言。")
                    let zoom = Utterance(source: .zoom, segment: 0, startFrame: 0, endFrame: Int64(frames), text: "相手の最後の発言。")
                    try await record.appendUtterances([zoom, mic, zoom])
                }
                if command == "keep-live" {
                    for source in AudioSource.allCases {
                        try await record.markRecognized(source, segment: 0, throughFrame: Int64(frames), hadSpeech: !silent)
                    }
                }
                if command == "keep-two" {
                    try await record.flush()
                    try await record.appendPCM(audio(frames: 2310), segment: 1)
                    let utterance = Utterance(source: .zoom, segment: 1, startFrame: Int64(frames), endFrame: Int64(frames) + 2310, text: "休止後の発言。")
                    try await record.appendUtterances([utterance])
                    try await record.markRecognized(.zoom, segment: 1, throughFrame: Int64(frames) + 2310, hadSpeech: true)
                }
            }
            if command == "collision" {
                try Data("他の会議\n".utf8).write(to: record.summary, options: .withoutOverwriting)
            }

            let saved = try await record.finish(recognize: recognize, summarize: summarize)
            print(saved.transcript.path)
            print(saved.summary.path)
        } catch {
            say(error.localizedDescription)
            exit(1)
        }
    }
}
