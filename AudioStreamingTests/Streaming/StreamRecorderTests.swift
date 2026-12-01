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
        record(chunks.map { Data($0.utf8) }, expectedLength: expectedLength)
    }

    private func record(_ chunks: [Data], expectedLength: Int) {
        let recorder = StreamRecorder(destination: destination)
        recorder.start()
        chunks.forEach { recorder.append($0) }
        recorder.finish(expectedLength: expectedLength)
    }

    private func oggPage(flags: UInt8, body: Data) -> Data {
        var page = Data("OggS".utf8)
        page.append(0)
        page.append(flags)
        // granule position, serial number, page sequence number, checksum
        page.append(Data(count: 20))
        page.append(1)
        page.append(UInt8(body.count))
        page.append(body)
        return page
    }

    private var firstPage: Data { oggPage(flags: 0x02, body: Data("abc".utf8)) }
    private var lastPage: Data { oggPage(flags: 0x04, body: Data("def".utf8)) }

    func testKeepsAnOggStreamThatEnds() throws {
        record([firstPage, lastPage], expectedLength: 0)
        XCTAssertEqual(try Data(contentsOf: destination), firstPage + lastPage)
    }

    func testDropsAnOggStreamCutOff() {
        record([firstPage, oggPage(flags: 0, body: Data("def".utf8))], expectedLength: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        record([firstPage, lastPage.dropLast()], expectedLength: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testKeepsAnOggFileOfTheAnnouncedLength() throws {
        let file = firstPage + oggPage(flags: 0, body: Data("def".utf8))
        record([file], expectedLength: file.count)
        XCTAssertEqual(try Data(contentsOf: destination), file)
    }

    func testFindsTheLastOggPageBehindACapturePatternInTheAudio() {
        let audio = Data("OggS".utf8) + Data([0, 0x04])
        XCTAssertTrue(StreamRecorder.endsWithLastOggPage(firstPage + oggPage(flags: 0x04, body: audio)))
        XCTAssertFalse(StreamRecorder.endsWithLastOggPage(firstPage + oggPage(flags: 0, body: audio)))
        let longBody = Data(repeating: 7, count: 250)
        XCTAssertTrue(StreamRecorder.endsWithLastOggPage(oggPage(flags: 0x04, body: longBody)))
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
