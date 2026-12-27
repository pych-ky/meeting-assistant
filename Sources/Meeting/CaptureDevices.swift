// Manage the Core Audio sources for Zoom and the microphone.
import AppKit
import AVFoundation
import CoreAudio
import Darwin
import Foundation

enum CaptureFailure: LocalizedError {
    case reason(String)
    case audio(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .reason(let reason): reason
        case .audio(let operation, let status): "\(operation)に失敗しました（Core Audio: \(status)）。"
        }
    }
}

// Read the host clock used by the audio callbacks.
func captureHostTime() -> UInt64 {
    AudioGetCurrentHostTime()
}

// Convert host clock ticks to seconds.
func captureSeconds(_ ticks: UInt64) -> Double {
    Double(AudioConvertHostTimeToNanos(ticks)) / 1_000_000_000
}

// Report a Core Audio failure with its operation.
private func checkAudio(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw CaptureFailure.audio(operation, status) }
}

private let audioSystem = AudioObjectID(kAudioObjectSystemObject)

// Read a typed property from a Core Audio object.
private func audioProperty<T>(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T
) throws -> T {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    try checkAudio(status, "音声機器の情報取得")
    return value
}

// Enumerate audio objects for a property.
private func audioObjectList(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) throws -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    try checkAudio(AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size), "音声接続の一覧取得")
    guard size > 0 else { return [] }
    var values = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    try values.withUnsafeMutableBytes {
        try checkAudio(AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!), "音声接続の一覧取得")
    }
    return Array(values.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

private struct ZoomAudioRoute: Equatable {
    let process: AudioObjectID
    let selectedByBundle: Bool
    let outputs: Set<AudioObjectID>
}

private struct ZoomAudioProcesses {
    static let bundleID = "us.zoom.xos"
    let bundlePath: String
    let helperPaths: [String: String]
    let pid: pid_t

    // Locate the processes that provide Zoom audio.
    init() throws {
        guard
            let application = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first,
            let bundle = application.bundleURL
        else {
            throw CaptureFailure.reason("Zoom Workplaceを開いてから録音をやり直してください。")
        }
        let rootPath = bundle.resolvingSymlinksInPath().standardizedFileURL.path
        bundlePath = rootPath
        pid = application.processIdentifier
        helperPaths = ["ZoomMeeting.app", "CptHost.app"].reduce(into: [:]) { result, name in
            let helper = bundle.appending(path: "Contents/Frameworks/" + name).resolvingSymlinksInPath()
            guard helper.path.hasPrefix(rootPath + "/Contents/"),
                  let app = Bundle(url: helper), let id = app.bundleIdentifier,
                  let executable = app.executableURL?.resolvingSymlinksInPath() else { return }
            result[executable.path] = id
        }
    }

    // Resolve Zoom processes to their current audio routes.
    func routes() throws -> [ZoomAudioRoute] {
        let objects = try audioObjectList(audioSystem, kAudioHardwarePropertyProcessObjectList)
        return objects.compactMap { object in
            guard let process = try? audioProperty(object, kAudioProcessPropertyPID, pid_t(0)) else {
                return nil
            }
            var selectedByBundle = process == pid
            if process != pid {
                var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                guard proc_pidpath(process, &path, UInt32(path.count)) > 0 else { return nil }
                let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let executable = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self))
                    .resolvingSymlinksInPath().standardizedFileURL.path
                guard executable.hasPrefix(bundlePath + "/Contents/") else { return nil }
                selectedByBundle = helperPaths[executable] != nil
            }
            let outputs = try? audioObjectList(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            return ZoomAudioRoute(process: object, selectedByBundle: selectedByBundle, outputs: Set(outputs ?? []))
        }.sorted { $0.process < $1.process }
    }

    var isRunning: Bool {
        NSRunningApplication(processIdentifier: pid)?.isTerminated == false
    }
}

final class ZoomAudioDevice {
    private let zoom: ZoomAudioProcesses
    private let defaultOutput: AudioObjectID
    private let selectedProcesses: Set<AudioObjectID>
    private var outputs: Set<AudioObjectID>
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var running = false

    // Connect the Zoom output tap to the capture ring.
    init(_ ring: CaptureRing) throws {
        zoom = try ZoomAudioProcesses()
        let routes = try zoom.routes()
        outputs = Set(routes.flatMap(\.outputs))
        selectedProcesses = Set(routes.map(\.process))
        defaultOutput = try audioProperty(audioSystem, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))

        let description = CATapDescription(monoMixdownOfProcesses: routes.map(\.process))
        description.name = "Meeting — Zoom"
        description.isPrivate = true
        description.isExclusive = false
        description.muteBehavior = .unmuted
        description.bundleIDs = [ZoomAudioProcesses.bundleID] + zoom.helperPaths.values.sorted()

        do {
            try checkAudio(AudioHardwareCreateProcessTap(description, &tap), "Zoomの音声タップ作成")
            let format = try audioProperty(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32, format.mChannelsPerFrame == 1,
                  format.mBytesPerFrame == MemoryLayout<Float>.size, format.mSampleRate > 0 else {
                throw CaptureFailure.reason("Zoomの音声タップから対応する音声形式を取得できませんでした。")
            }
            let sampleRate = format.mSampleRate
            let specification: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Meeting — Zoom",
                kAudioAggregateDeviceUIDKey: "com.pych-ky.meeting.zoom." + UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
                ]
            ]
            try checkAudio(AudioHardwareCreateAggregateDevice(specification as CFDictionary, &aggregate), "Zoom録音用の集約デバイス作成")
            try checkAudio(AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregate, nil) { _, input, inputTime, _, _ in
                let buffer = input.pointee.mBuffers
                let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                let timestamp = inputTime.pointee
                guard input.pointee.mNumberBuffers == 1, buffer.mNumberChannels == 1,
                      timestamp.mFlags.contains(.hostTimeValid),
                      let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
                ring.write(samples, frames: frames, stride: 1, hostTime: timestamp.mHostTime, sampleRate: sampleRate)
            }, "Zoom音声の読み取り準備")
            try checkAudio(AudioDeviceStart(aggregate, ioProc), "Zoom音声の取り込み開始")
            running = true
        } catch {
            stop()
            throw error
        }
    }

    // Release the Zoom tap and its device resources.
    deinit { stop() }

    // Detect changes to the captured Zoom output route.
    func checkRoute() throws {
        guard zoom.isRunning else { throw CaptureFailure.reason("Zoom Workplaceが終了しました。") }
        let output = try audioProperty(audioSystem, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        guard output == defaultOutput else {
            throw CaptureFailure.reason("Macの出力先が変わりました。")
        }
        let current = try zoom.routes()
        let outputDevices = Set(current.flatMap(\.outputs))
        if !outputs.isEmpty, outputs != outputDevices {
            throw CaptureFailure.reason("Zoomの出力先が変わりました。")
        }
        if current.contains(where: { !$0.selectedByBundle && !selectedProcesses.contains($0.process) && !$0.outputs.isEmpty }) {
            throw CaptureFailure.reason("Zoomの出力プロセスが変わりました。")
        }
        outputs = outputDevices
    }

    // End the Zoom tap session.
    func stop() {
        if running {
            AudioDeviceStop(aggregate, ioProc)
            running = false
        }
        if let ioProc {
            AudioDeviceDestroyIOProcID(aggregate, ioProc)
            self.ioProc = nil
        }
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

final class MicrophoneAudioDevice {
    private let engine = AVAudioEngine()
    private let defaultInput: AudioObjectID
    private var installed = false

    // Request microphone access before starting capture.
    static func authorize() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
        default: break
        }
        throw CaptureFailure.reason("システム設定の「プライバシーとセキュリティ」→「マイク」で、Meeting（ターミナルから起動した場合はターミナル）に許可してください。")
    }

    // Route microphone input to its capture ring.
    init(_ ring: CaptureRing) throws {
        defaultInput = try audioProperty(audioSystem, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
        guard defaultInput != kAudioObjectUnknown else {
            throw CaptureFailure.reason("Macの入力機器が見つかりません。")
        }
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard node.inputFormat(forBus: 0).channelCount > 0,
              format.channelCount > 0, format.sampleRate > 0, format.commonFormat == .pcmFormatFloat32 else {
            throw CaptureFailure.reason("マイクの音声形式を取得できませんでした。")
        }
        node.installTap(onBus: 0, bufferSize: 960, format: nil) { buffer, time in
            guard let samples = buffer.floatChannelData, time.isHostTimeValid else { return }
            ring.write(samples[0], frames: Int(buffer.frameLength), stride: buffer.stride,
                       hostTime: time.hostTime, sampleRate: buffer.format.sampleRate)
        }
        installed = true
        do {
            try engine.start()
        } catch {
            stop()
            throw CaptureFailure.reason("マイクの開始に失敗しました（\(error.localizedDescription)）。")
        }
    }

    // Release the microphone capture resources.
    deinit { stop() }

    // Detect changes to the input device.
    func checkRoute() throws {
        let input = try audioProperty(audioSystem, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
        guard engine.isRunning, input == defaultInput else {
            throw CaptureFailure.reason("マイク接続が変わりました。")
        }
    }

    // End microphone capture.
    func stop() {
        if installed {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
    }
}
