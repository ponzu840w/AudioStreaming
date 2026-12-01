//
//  StreamRecorderTests.swift
//  AudioStreamingTests
//

import XCTest

@testable import AudioStreaming

final class StreamRecorderTests: XCTestCase {
    private var directory: URL!
    private var destination: URL!
    private var temporary: URL { destination.appendingPathExtension("part") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamRecorderTests-\(UUID().uuidString)")
        destination = directory.appendingPathComponent("song.ogg")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func record(_ chunks: [String], expectedLength: Int) {
        let recorder = StreamRecorder(destination: destination)
        recorder.start()
        chunks.forEach { recorder.append(Data($0.utf8)) }
        recorder.finish(expectedLength: expectedLength)
    }

    func testKeepsACompleteStream() throws {
        record(["abc", "def"], expectedLength: 6)
        XCTAssertEqual(try Data(contentsOf: destination), Data("abcdef".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testKeepsAStreamOfUnknownLength() throws {
        record(["abc"], expectedLength: 0)
        XCTAssertEqual(try Data(contentsOf: destination), Data("abc".utf8))
    }

    func testDropsAShortStream() {
        record(["abc"], expectedLength: 6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testReplacesAnEarlierRecording() throws {
        record(["old"], expectedLength: 0)
        record(["new!"], expectedLength: 4)
        XCTAssertEqual(try Data(contentsOf: destination), Data("new!".utf8))
    }

    func testDiscardKeepsNothing() {
        let recorder = StreamRecorder(destination: destination)
        recorder.start()
        recorder.append(Data("abc".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path))
        recorder.discard()
        recorder.finish(expectedLength: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testStartOverDropsWhatCameBefore() throws {
        let recorder = StreamRecorder(destination: destination)
        recorder.start()
        recorder.append(Data("abc".utf8))
        recorder.start()
        recorder.append(Data("xyz".utf8))
        recorder.finish(expectedLength: 3)
        XCTAssertEqual(try Data(contentsOf: destination), Data("xyz".utf8))
    }

    func testReportsTheEndOnce() {
        var reports = [Bool]()
        let kept = StreamRecorder(destination: destination) { reports.append($0) }
        kept.start()
        kept.append(Data("abc".utf8))
        kept.finish(expectedLength: 3)
        kept.discard()
        XCTAssertEqual(reports, [true])

        reports = []
        let short = StreamRecorder(destination: destination) { reports.append($0) }
        short.start()
        short.append(Data("abc".utf8))
        short.finish(expectedLength: 6)
        XCTAssertEqual(reports, [false])

        reports = []
        let closed = StreamRecorder(destination: destination) { reports.append($0) }
        closed.discard()
        XCTAssertEqual(reports, [], "nothing was recording yet")
        closed.start()
        closed.discard()
        XCTAssertEqual(reports, [false])
    }
}
