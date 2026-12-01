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

    init(destination: URL) {
        self.destination = destination
        temporary = destination.appendingPathExtension("part")
    }

    deinit {
        removeTemporary()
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
        lock.withLock {
            guard let handle else { return }
            do {
                try handle.write(contentsOf: data)
                bytesWritten += data.count
            } catch {
                removeTemporary()
            }
        }
    }

    /// Keeps the file if all of the content arrived.
    /// - Parameter expectedLength: the length the server announced, 0 if unknown
    func finish(expectedLength: Int) {
        lock.withLock {
            guard let handle else { return }
            try? handle.close()
            self.handle = nil
            let isComplete = bytesWritten > 0 && (expectedLength <= 0 || bytesWritten == expectedLength)
            // rename replaces the destination atomically
            if isComplete, rename(temporary.path, destination.path) == 0 {
                return
            }
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    func discard() {
        lock.withLock { removeTemporary() }
    }

    /// Called with the lock held, or from deinit
    private func removeTemporary() {
        guard let handle else { return }
        try? handle.close()
        self.handle = nil
        try? FileManager.default.removeItem(at: temporary)
    }
}
