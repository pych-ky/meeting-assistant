// Manage recording paths, file integrity and atomic publication.
import AVFoundation
import CryptoKit
import Darwin
import Foundation

struct StorageFileStamp: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let bytes: Int64
    let changedSeconds: Int
    let changedNanoseconds: Int
}

enum StorageFiles {
    static var fileManager: FileManager { .default }

    // Create a directory for meeting data.
    static func createDirectory(_ url: URL) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    // Identify a regular file at the given path.
    static func regularFile(_ url: URL) -> Bool {
        stamp(of: url) != nil
    }

    // Capture file metadata for later comparison.
    static func stamp(of url: URL) -> StorageFileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return StorageFileStamp(
            device: info.st_dev,
            inode: info.st_ino,
            bytes: info.st_size,
            changedSeconds: info.st_ctimespec.tv_sec,
            changedNanoseconds: info.st_ctimespec.tv_nsec
        )
    }

    // Return the directory path used by storage operations.
    static func directoryPath(_ url: URL) -> String {
        let path = url.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // Identify a directory without following a replacement link.
    static func regularDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(directoryPath(url), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    // Resolve a usable storage directory.
    static func resolvedDirectory(_ url: URL) throws -> URL {
        guard let resolved = realpath(url.path, nil) else { throw failure("保存先を確認できません", url) }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    // Check whether a directory entry already occupies the name.
    static func nameExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    // Describe a failed filesystem operation.
    static func failure(_ operation: String, _ location: URL, code: Int32 = errno) -> StorageError {
        let message = String(cString: strerror(code))
        return .problem("\(operation)（\(location.path)）\(message)")
    }

    // Fingerprint in-memory content.
    static func digest(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    // Fingerprint the contents of a stored file.
    static func digest(file url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hex(hash.finalize())
    }

    // Format a SHA-256 value for the manifest.
    private static func hex(_ bytes: SHA256.Digest) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // Create and write the staging file.
    static func write(_ data: Data, to temporary: URL) throws {
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw failure("一時ファイルを作成できません", temporary)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
    }

    // Extend an existing journal with new data.
    static func append(_ data: Data, to url: URL) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw failure("記録を追記できません", url) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
    }

    // Move a staged artifact to its final name.
    static func publish(_ temporary: URL, as url: URL, overwrite: Bool) throws {
        let status = overwrite
            ? Darwin.rename(temporary.path, url.path)
            : renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL))
        guard status == 0 else { throw failure("記録を確定できません", url) }
    }

    // Stage and publish one complete file.
    static func atomic(_ data: Data, to url: URL, overwrite: Bool = true) throws {
        let temporary = temporaryURL(for: url)
        defer { try? fileManager.removeItem(at: temporary) }
        try write(data, to: temporary)
        try publish(temporary, as: url, overwrite: overwrite)
    }

    // Choose a staging name beside the destination.
    static func temporaryURL(for url: URL, owner: String? = nil) -> URL {
        let ownerPrefix = owner.map { "\($0)-" } ?? ""
        return url.deletingLastPathComponent().appending(
            path: ".meeting-\(url.lastPathComponent)-\(ownerPrefix)\(UUID().uuidString).partial.\(url.pathExtension)"
        )
    }

    // Flush a file before recording completion.
    static func syncFile(_ url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    // Assemble audio from committed sample blocks.
    static func makeAudio(chunks: [PCMChunk], frames: Int64, output: URL) throws {
        try write(Data(), to: output)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: output, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        } catch let error as NSError where error.code == kAudioFormatUnsupportedDataFormatError {
            // Some systems can write PCM in an M4A container but have no AAC encoder.
            guard let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)
            else { throw error }
            file = try AVAudioFile(forWriting: output, settings: pcm.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        }
        defer { file.close() }
        for chunk in chunks {
            try Task.checkCancellation()
            let data = try chunk.read()
            guard let pcm = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(chunk.count)
            ), let samples = pcm.int16ChannelData else {
                throw StorageError.problem("ステレオ音声を変換できません")
            }
            pcm.frameLength = AVAudioFrameCount(chunk.count)
            data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples[0], count: data.count))
            try file.write(from: pcm)
        }
        file.close()
        try syncFile(output)
        let verified = try AVAudioFile(forReading: output)
        guard verified.length == frames,
              verified.fileFormat.sampleRate == 48_000,
              verified.fileFormat.channelCount == 2 else {
            throw StorageError.problem("変換した音声の長さや形式が録音と一致しません（\(verified.length) / \(frames) フレーム）")
        }
    }
}

struct PCMChunk: Sendable {
    static let framesPerChunk = 48_000 * 5

    var segment: Int
    var start: Int64
    var count: Int
    var hash: String
    var url: URL
    var end: Int64 { start + Int64(count) }

    // Describe a new audio chunk by segment and frame range.
    init(segment: Int, start: Int64, data: Data, directory: URL) {
        self.segment = segment
        self.start = start
        count = data.count / 4
        hash = StorageFiles.digest(data)
        url = directory.appending(path: "\(segment)-\(start)-\(count)-\(hash).pcm")
    }

    // Parse the identity of a saved audio chunk.
    init(url: URL) throws {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")
        guard parts.count == 4,
              let segment = Int(parts[0]), segment >= 0,
              let start = Int64(parts[1]), start >= 0,
              let count = Int(parts[2]), (1...Self.framesPerChunk).contains(count),
              start <= Int64.max - Int64(count),
              parts[3].utf8.count == 64,
              parts[3].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw StorageError.problem("録音区間名を確認できません（\(url.lastPathComponent)）")
        }
        self.segment = segment
        self.start = start
        self.count = count
        self.hash = String(parts[3])
        self.url = url
    }

    // Load the chunk and verify its recorded data.
    func read() throws -> Data {
        guard StorageFiles.regularFile(url) else { throw StorageError.problem("録音区間を開けません（\(start)〜\(end) フレーム）") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: count * 4 + 1),
              data.count == count * 4,
              StorageFiles.digest(data) == hash else {
            throw StorageError.problem("録音区間の内容が一致しません（\(start)〜\(end) フレーム）")
        }
        return data
    }
}
