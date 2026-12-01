//
//  StreamRecorder.swift
//  AudioStreaming
//

import Foundation

/// Saves a stream to a file once all of it has arrived, so it can be played again without the
/// network.
///
/// The data goes to a temporary file next to the destination, which replaces the destination only
/// when the stream completes: a reader never sees a partial file. Calls come from the network queue
/// and the source queue, so they take a lock.
final class StreamRecorder {
    private let destination: URL
    private let temporary: URL
    private let lock = UnfairLock()
    private var handle: FileHandle?
    private var bytesWritten = 0
    /// Called once, when the first recording ends, with true if the file was kept
    private var onEnd: ((Bool) -> Void)?

    init(destination: URL, onEnd: ((Bool) -> Void)? = nil) {
        self.destination = destination
        temporary = destination.appendingPathExtension("part")
        self.onEnd = onEnd
    }

    deinit {
        if handle != nil {
            removeTemporary()
            onEnd?(false)
        }
    }

    /// Starts over for a response that begins at the first byte of the content
    func start() {
        lock.withLock {
            removeTemporary()
            let fileManager = FileManager.default
            try? fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
            guard fileManager.createFile(atPath: temporary.path, contents: nil) else { return }
            handle = try? FileHandle(forWritingTo: temporary)
            bytesWritten = 0
        }
    }

    func append(_ data: Data) {
        let report = lock.withLock { () -> (() -> Void)? in
            guard let handle else { return nil }
            do {
                try handle.write(contentsOf: data)
                bytesWritten += data.count
                return nil
            } catch {
                removeTemporary()
                return takeReport(isKept: false)
            }
        }
        report?()
    }

    /// Keeps the file if all of the content arrived.
    /// - Parameter expectedLength: the length the server announced, 0 if unknown
    func finish(expectedLength: Int) {
        let report = lock.withLock { () -> (() -> Void)? in
            guard let handle else { return nil }
            try? handle.close()
            self.handle = nil
            let isComplete = bytesWritten > 0 && (expectedLength > 0 ? bytesWritten == expectedLength
                                                                     : !isCutOffOgg())
            // rename replaces the destination atomically
            if isComplete, rename(temporary.path, destination.path) == 0 {
                return takeReport(isKept: true)
            }
            try? FileManager.default.removeItem(at: temporary)
            return takeReport(isKept: false)
        }
        report?()
    }

    func discard() {
        let report = lock.withLock { () -> (() -> Void)? in
            guard handle != nil else { return nil }
            removeTemporary()
            return takeReport(isKept: false)
        }
        report?()
    }

    /// A transcoding server sends no length, and a stream it stops early can end like a complete
    /// response. An Ogg stream ends with a page flagged as the last one, see RFC 3533.
    /// Called with the lock held.
    private func isCutOffOgg() -> Bool {
        guard let reader = try? FileHandle(forReadingFrom: temporary) else { return true }
        defer { try? reader.close() }
        guard let head = try? reader.read(upToCount: 4), head == Data("OggS".utf8) else { return false }
        let tailLength = min(bytesWritten, Self.maxOggPageLength)
        guard (try? reader.seek(toOffset: UInt64(bytesWritten - tailLength))) != nil,
              let tail = try? reader.readToEnd()
        else { return true }
        return !Self.endsWithLastOggPage(tail)
    }

    /// Header, 255 lacing values and 255 segments of 255 bytes
    static let maxOggPageLength = 27 + 255 + 255 * 255

    /// Whether `data` ends with a whole Ogg page that has the end-of-stream flag
    static func endsWithLastOggPage(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        let capturePattern = Array("OggS".utf8)
        var start = bytes.count - 27
        while start >= 0 {
            // a page found from the end could be part of the audio data, its length has to reach
            // the end exactly
            if Array(bytes[start ..< start + 4]) == capturePattern, bytes[start + 4] == 0 {
                let headerEnd = start + 27 + Int(bytes[start + 26])
                if headerEnd <= bytes.count,
                   headerEnd + bytes[start + 27 ..< headerEnd].reduce(0, { $0 + Int($1) }) == bytes.count
                {
                    return bytes[start + 5] & 0x04 != 0
                }
            }
            start -= 1
        }
        return false
    }

    /// Called with the lock held; the caller runs the result after unlocking
    private func takeReport(isKept: Bool) -> (() -> Void)? {
        guard let onEnd else { return nil }
        self.onEnd = nil
        return { onEnd(isKept) }
    }

    /// Called with the lock held, or from deinit
    private func removeTemporary() {
        guard let handle else { return }
        try? handle.close()
        self.handle = nil
        try? FileManager.default.removeItem(at: temporary)
    }
}
