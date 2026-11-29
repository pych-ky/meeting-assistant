import Synchronization

struct CapturePacket {
    let hostTime: UInt64
    let sampleRate: Double
    let samples: [Float]
}

final class CaptureRing: @unchecked Sendable {
    private struct PacketInfo {
        let hostTime: UInt64
        let sampleRate: Double
        let frames: Int
    }

    private static let capacity = 256
    private static let maxFrames = 8192
    private let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity * maxFrames)
    private let metadata = UnsafeMutablePointer<PacketInfo>.allocate(capacity: capacity)
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    private let arrival = Atomic<UInt64>(0)
    private let overflow = Atomic<Bool>(false)
    private let armed = Atomic<Bool>(false)
    private let totalFrames = Atomic<Int64>(0)

    init() {
        storage.initialize(repeating: 0, count: Self.capacity * Self.maxFrames)
        metadata.initialize(repeating: PacketInfo(hostTime: 0, sampleRate: 0, frames: 0), count: Self.capacity)
    }

    deinit {
        metadata.deinitialize(count: Self.capacity)
        metadata.deallocate()
        storage.deinitialize(count: Self.capacity * Self.maxFrames)
        storage.deallocate()
    }

    var lastArrival: UInt64 { arrival.load(ordering: .acquiring) }
    var lostSamples: Bool { overflow.load(ordering: .acquiring) }
    var framesReceived: Int64 { totalFrames.load(ordering: .relaxed) }

    // Each input has one producer and one consumer. Release only after copying the entire packet.
    func write(_ samples: UnsafePointer<Float>, frames: Int, stride: Int, hostTime: UInt64, sampleRate: Double) {
        guard frames > 0, sampleRate > 0, hostTime > 0, !lostSamples else { return }
        arrival.store(captureHostTime(), ordering: .releasing)
        _ = totalFrames.wrappingAdd(Int64(frames), ordering: .relaxed)
        guard armed.load(ordering: .acquiring) else { return }
        let next = head.load(ordering: .relaxed)
        let index = next % Self.capacity
        guard frames <= Self.maxFrames, next - tail.load(ordering: .acquiring) < Self.capacity else {
            overflow.store(true, ordering: .releasing)
            return
        }
        let target = storage + index * Self.maxFrames
        if stride == 1 {
            target.update(from: samples, count: frames)
        } else {
            for frame in 0..<frames {
                target[frame] = samples[frame * stride]
            }
        }
        metadata[index] = PacketInfo(hostTime: hostTime, sampleRate: sampleRate, frames: frames)
        head.store(next + 1, ordering: .releasing)
    }

    func reset() {
        armed.store(false, ordering: .relaxed)
        head.store(0, ordering: .relaxed)
        tail.store(0, ordering: .relaxed)
        arrival.store(0, ordering: .relaxed)
        overflow.store(false, ordering: .relaxed)
        totalFrames.store(0, ordering: .relaxed)
    }

    func arm() {
        armed.store(true, ordering: .releasing)
    }

    func read() -> [CapturePacket] {
        let end = head.load(ordering: .acquiring)
        var next = tail.load(ordering: .relaxed)
        var packets: [CapturePacket] = []
        packets.reserveCapacity(end - next)
        while next < end {
            let index = next % Self.capacity
            let info = metadata[index]
            let samples = Array(UnsafeBufferPointer(start: storage + index * Self.maxFrames, count: info.frames))
            packets.append(CapturePacket(hostTime: info.hostTime, sampleRate: info.sampleRate, samples: samples))
            next += 1
            tail.store(next, ordering: .releasing)
        }
        return packets
    }
}
