//
//  OggFileModeTests.swift
//  AudioStreamingTests
//

import AVFoundation
import XCTest

@testable import AudioStreaming

/// `openFile` reads a local file with random access: the duration is exact and a seek lands on the
/// requested sample.
final class OggFileModeTests: XCTestCase {
    private func fixturePath(_ name: String, _ ext: String) throws -> String {
        try XCTUnwrap(
            Bundle.module.url(forResource: "ogg-fixtures/\(name)", withExtension: ext),
            "missing fixture \(name).\(ext)"
        ).path
    }

    private func framesToEnd(_ decoder: any OggAudioDecoder) throws -> Int64 {
        let format = try XCTUnwrap(decoder.processingFormat)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        var total: Int64 = 0
        while true {
            let read = decoder.readFrames(into: buffer, frameCount: 4096)
            XCTAssertGreaterThanOrEqual(read, 0, "decode error")
            guard read > 0 else { return total }
            total += Int64(read)
        }
    }

    private func assertExactDurationAndSeek(_ decoder: any OggAudioDecoder, path: String) throws {
        try decoder.openFile(path: path)
        let total = decoder.totalPcmSamples
        XCTAssertGreaterThan(total, 0)
        XCTAssertEqual(try framesToEnd(decoder), total)

        let seconds = Double(total) / Double(decoder.sampleRate) / 2
        let position = try XCTUnwrap(decoder.seek(toSeconds: seconds))
        XCTAssertGreaterThan(position, 0)
        XCTAssertEqual(decoder.rawPosition, position)
        let target = seconds * Double(decoder.sampleRate)
        XCTAssertEqual(Double(try framesToEnd(decoder)), Double(total) - target, accuracy: 1)
    }

    func testOpusFileHasExactDurationAndSeeks() throws {
        try assertExactDurationAndSeek(OpusFileDecoder(), path: fixturePath("opus-tone-stereo-48k", "opus"))
    }

    func testVorbisFileHasExactDurationAndSeeks() throws {
        try assertExactDurationAndSeek(VorbisFileDecoder(), path: fixturePath("vorbis-tone-stereo-44k", "ogg"))
    }

    func testOpenFileFailsForAMissingFile() {
        XCTAssertThrowsError(try OpusFileDecoder().openFile(path: "/nonexistent/song.opus"))
        XCTAssertThrowsError(try VorbisFileDecoder().openFile(path: "/nonexistent/song.ogg"))
    }

    func testStreamDecoderCantSeek() throws {
        let decoder = OpusFileDecoder()
        decoder.create(capacityBytes: 2 * 1024 * 1024)
        let path = try fixturePath("opus-tone-stereo-48k", "opus")
        decoder.push(try Data(contentsOf: URL(fileURLWithPath: path)))
        decoder.markEOF()
        try decoder.openIfNeeded()
        XCTAssertNil(decoder.seek(toSeconds: 0.5))
    }
}
