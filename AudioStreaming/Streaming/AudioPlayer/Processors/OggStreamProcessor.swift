//
//  OggStreamProcessor.swift
//  AudioStreaming
//
//  Created on 25/10/2025.
//

import Foundation
import AVFoundation
import CoreAudio
import OSLog

/// A processor for Ogg audio streams.
///
/// Ogg is a container, so the renderer plumbing here is codec-agnostic: it
/// drives whatever `OggAudioDecoder` it was handed. `VorbisFileDecoder` wraps
/// libvorbisfile and `OpusFileDecoder` wraps libopusfile.
///
/// Previously named `OggVorbisStreamProcessor`, when Vorbis was the only Ogg
/// codec supported.
final class OggStreamProcessor {
    /// The callback to notify when processing is complete or an error occurs
    var processorCallback: ((FileStreamProcessorEffect) -> Void)?
    
    // MARK: - Constants
    
    /// Correction factor for Ogg container overhead in bitrate-based duration calculation.
    /// Ogg containers add 3-4% overhead (page headers, packet headers, metadata).
    /// The nominal bitrate only accounts for audio data, not container overhead.
    /// By reducing the bitrate slightly, we increase the calculated duration to match reality.
    private let oggContainerOverheadFactor: Double = 0.96  // 4% overhead
    
    // Fallback bitrate estimates now come from the decoder, since sensible
    // values differ per codec (Vorbis 160/96 kbps, Opus 128/64 kbps).
    
    // MARK: - Properties
    
    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription
    
    private let decoder: any OggAudioDecoder
    private var isInitialized = false
    
    // Audio converter for format conversion
    private var audioConverter: AVAudioConverter?
    
    // Buffer for PCM conversion
    private var pcmBuffer: AVAudioPCMBuffer?
    private let frameCount = 1024
    
    /// A local file is decoded from the file itself, with random access, so the duration is exact
    /// and seeking works. The source still reads the file and paces the decoding: the decoder
    /// doesn't read past the bytes the source has delivered, as with a stream.
    private var isFileMode = false
    /// Byte offset in the file up to which the source has delivered data
    private var sourcePosition: Int64 = 0

    // Debug logging
    private var totalFramesProcessed = 0
    private var dataChunkCount = 0
    
    // MARK: - Initialization
    
    /// Initialize the OggStreamProcessor
    /// - Parameters:
    ///   - playerContext: The audio player context
    ///   - rendererContext: The audio renderer context
    ///   - outputAudioFormat: The output audio format
    ///   - decoder: The codec-specific decoder to drive
    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription,
         decoder: any OggAudioDecoder) {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
        self.decoder = decoder
    }
    
    deinit {
        cleanup()
    }
    
    /// Clean up all resources and reset state
    func cleanup() {
        cleanupBuffers()
        
        audioConverter = nil
        
        // Destroy and reset the decoder
        decoder.destroy()
        isInitialized = false
        totalFramesProcessed = 0
    }
    
    // MARK: - Data Processing
    
    /// Parse Ogg data
    /// - Parameter data: The Ogg data to parse
    /// - Returns: An OSStatus indicating success or failure
    func parseOggData(data: Data) -> OSStatus {
        guard let entry = playerContext.audioReadingEntry else { return 0 }
        
        dataChunkCount += 1
        
        if !isInitialized {
            if let path = entry.localFilePath, (try? decoder.openFile(path: path)) != nil {
                isFileMode = true
            } else {
                decoder.create(capacityBytes: 2_097_152)
            }
            isInitialized = true
            totalFramesProcessed = 0
        }

        if isFileMode {
            sourcePosition += Int64(data.count)
        } else {
            decoder.push(data)
        }

        if !entry.audioStreamState.processedDataFormat {
            guard isFileMode || decoder.availableBytes() >= 16384 else { return noErr }
            openDecoder()
        }

        guard entry.audioStreamState.processedDataFormat else {
            return noErr
        }
        
        // Handle seek requests
        if let playingEntry = playerContext.audioPlayingEntry,
           playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0 {
            // This is the correct usage of .processSource - only for seek requests
            processorCallback?(.processSource)
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
            return noErr
        }
        
        // Decode frames continuously - matching AudioFileStreamProcessor behavior
        // Wait for renderer buffer space if needed, just like regular audio processing
        var consecutiveNoFrames = 0
        var totalDecoded = 0
        
        decodeLoop: while true {
            // Check player state
            if playerContext.internalState == .disposed
                || playerContext.internalState == .pendingNext
                || playerContext.internalState == .stopped {
                break
            }
            
            // Check if there's space in the buffer
            rendererContext.lock.lock()
            let totalFrames = rendererContext.bufferContext.totalFrameCount
            let usedFrames = rendererContext.bufferContext.frameUsedCount
            rendererContext.lock.unlock()
            
            guard usedFrames <= totalFrames else {
                break decodeLoop
            }
            
            var framesLeft = totalFrames - usedFrames
            
            if framesLeft == 0 {
                while true {
                    rendererContext.lock.lock()
                    let totalFrames = rendererContext.bufferContext.totalFrameCount
                    let usedFrames = rendererContext.bufferContext.frameUsedCount
                    rendererContext.lock.unlock()
                    
                    if usedFrames > totalFrames {
                        break decodeLoop
                    }
                    
                    framesLeft = totalFrames - usedFrames
                    
                    if framesLeft > 0 {
                        break
                    }
                    
                    if playerContext.internalState == .disposed
                        || playerContext.internalState == .pendingNext
                        || playerContext.internalState == .stopped {
                        break decodeLoop
                    }
                    
                    if let playingEntry = playerContext.audioPlayingEntry,
                       playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0 {
                        processorCallback?(.processSource)
                        if rendererContext.waiting.value {
                            rendererContext.packetsSemaphore.signal()
                        }
                        break decodeLoop
                    }
                    
                    rendererContext.waiting.write { $0 = true }
                    rendererContext.packetsSemaphore.wait()
                    rendererContext.waiting.write { $0 = false }
                }
            }
            
            if isFileMode {
                if decoder.rawPosition >= sourcePosition {
                    break decodeLoop
                }
            } else if decoder.availableBytes() < 4096 {
                consecutiveNoFrames += 1
                if consecutiveNoFrames >= 3 {
                    break decodeLoop
                }
                continue
            }
            
            let status = decodeAndFillBuffer()
            if status != noErr {
                consecutiveNoFrames += 1
                if consecutiveNoFrames >= 3 {
                    break decodeLoop
                }
            } else {
                consecutiveNoFrames = 0
                totalDecoded += 1
            }
        }
        
        if totalDecoded > 0 && rendererContext.waiting.value {
            rendererContext.packetsSemaphore.signal()
        }
        
        return noErr
    }

    /// Plays what is left at the end of the stream: the decode loop stops while less than 4 KB
    /// are buffered, a stream shorter than 16 KB never opened the decoder, and the resampler
    /// holds back a few frames.
    func flushAtEndOfStream() {
        guard isInitialized, let entry = playerContext.audioReadingEntry else { return }
        decoder.markEOF()
        if !entry.audioStreamState.processedDataFormat {
            openDecoder()
        }
        guard entry.audioStreamState.processedDataFormat else { return }
        while decodeAndFillBuffer() == noErr {}
        flushConverter()
    }

    /// A failure is normal while the headers are still arriving.
    private func openDecoder() {
        do {
            try decoder.openIfNeeded()
        } catch {
            return
        }
        guard decoder.sampleRate > 0, decoder.channels > 0 else { return }
        setupAudioFormat()
        if pcmBuffer == nil, let processingFormat = decoder.processingFormat {
            pcmBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: UInt32(frameCount))
        }
    }

    /// Decode audio and fill the renderer buffer
    /// - Returns: noErr if frames were decoded and queued, otherwise an error/no-data status
    private func decodeAndFillBuffer() -> OSStatus {
        guard let pcmBuffer = pcmBuffer else {
            return OSStatus(-1)
        }

        let framesRead = decoder.readFrames(into: pcmBuffer, frameCount: frameCount)

        if framesRead <= 0 {
            return OSStatus(-1)
        }

        pcmBuffer.frameLength = UInt32(framesRead)
        guard processDecodedAudio(pcmBuffer: pcmBuffer, framesRead: framesRead) else {
            return OSStatus(-1)
        }
        totalFramesProcessed += framesRead

        return noErr
    }
    
    // MARK: - Audio Format Setup
    
    // Setup audio format using the processingFormat from the decoder
    private func setupAudioFormat() {
        guard let entry = playerContext.audioReadingEntry, 
              let processingFormat = decoder.processingFormat else { return }
        
        entry.lock.lock()
        
        // Use the decoder's deinterleaved format directly
        var asbd = processingFormat.streamDescription.pointee
        
        // Store the format in the entry
        entry.audioStreamFormat = asbd
        entry.sampleRate = Float(decoder.sampleRate)
        entry.packetDuration = Double(1) / Double(decoder.sampleRate)
        
        // For streaming Ogg files, totalPcmSamples may not be available (returns error code)
        // In that case, use bitrate-based duration calculation with container overhead correction
        if decoder.totalPcmSamples > 0 {
            // We have total samples - use packet offset for accurate duration
            entry.audioStreamState.dataPacketOffset = UInt64(decoder.totalPcmSamples)
        } else {
            // Streaming - use bitrate for duration estimation
            if decoder.nominalBitrate > 0 {
                entry.audioStreamState.bitRate = Double(decoder.nominalBitrate) * oggContainerOverheadFactor
            } else {
                // Fallback: use typical bitrates for this codec
                let estimatedBitrate = decoder.channels == 2 ? decoder.fallbackBitrateStereo : decoder.fallbackBitrateMono
                entry.audioStreamState.bitRate = estimatedBitrate * oggContainerOverheadFactor
            }
        }
        entry.audioStreamState.processedDataFormat = true
        entry.audioStreamState.readyForDecoding = true
        entry.isOggSeekable = isFileMode
        entry.lock.unlock()
        
        // Create audio converter from decoder format to output format
        createAudioConverter(from: processingFormat, to: outputAudioFormat)
    }
    
    /// Create audio converter from decoder format to output format
    private func createAudioConverter(from sourceFormat: AVAudioFormat, to destFormat: AudioStreamBasicDescription) {
        audioConverter = nil
        
        var dest = destFormat
        
        guard let destAVFormat = AVAudioFormat(streamDescription: &dest) else {
            Logger.error("Failed to create output AVAudioFormat", category: .audioRendering)
            return
        }
        
        guard let converter = AVAudioConverter(from: sourceFormat, to: destAVFormat) else {
            Logger.error("Failed to create AVAudioConverter", category: .audioRendering)
            return
        }
        
        audioConverter = converter
    }
    
    // MARK: - Audio Processing
    
    /// Process decoded audio using AVAudioConverter
    /// - Parameters:
    ///   - pcmBuffer: The PCM buffer containing decoded audio
    ///   - framesRead: Number of frames read
    /// - Returns: false if the player stopped or a seek was requested before the audio was queued
    private func processDecodedAudio(pcmBuffer: AVAudioPCMBuffer, framesRead: Int) -> Bool {
        guard playerContext.audioReadingEntry != nil,
              let converter = audioConverter else { return false }
        
        // Set the input buffer's frame length
        pcmBuffer.frameLength = UInt32(framesRead)
        
        // Create output buffer with converter's output format
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: UInt32(framesRead)
        ) else { return false }
        
        var error: NSError?
        var inputConsumed = false
        
        let status = converter.convert(to: outputBuffer, error: &error) { inNumPackets, outStatus in
            if inputConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return pcmBuffer
        }
        
        guard status != .error else { return false }
        return copyToRenderer(outputBuffer)
    }

    /// The resampler holds back a few frames until it is told that no more input follows.
    private func flushConverter() {
        guard let converter = audioConverter,
              let outputBuffer = AVAudioPCMBuffer(
                  pcmFormat: converter.outputFormat,
                  frameCapacity: UInt32(frameCount)
              ) else { return }
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error else { return }
        copyToRenderer(outputBuffer)
    }

    /// Copies all frames of `outputBuffer` to the renderer's ring buffer, waiting for space first:
    /// copying only what fits would drop the rest, an audible gap.
    /// - Returns: false if the player stopped or a seek was requested while waiting
    @discardableResult
    private func copyToRenderer(_ outputBuffer: AVAudioPCMBuffer) -> Bool {
        let framesToCopy = outputBuffer.frameLength
        guard framesToCopy > 0 else { return true }
        guard waitForRendererSpace(frames: framesToCopy) else { return false }
        
        rendererContext.lock.lock()
        let start = rendererContext.bufferContext.frameStartIndex
        let currentEnd = (rendererContext.bufferContext.frameStartIndex + rendererContext.bufferContext.frameUsedCount) % rendererContext.bufferContext.totalFrameCount
        let totalFrameCount = rendererContext.bufferContext.totalFrameCount
        rendererContext.lock.unlock()
        
        guard let sourceData = outputBuffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: UInt8.self) else { return false }
        let bytesPerFrame = Int(rendererContext.bufferContext.sizeInBytes)
        let destData = rendererContext.audioBuffer.mData?.assumingMemoryBound(to: UInt8.self)
        
        if currentEnd >= start {
            // Ring buffer wraps
            let framesToEnd = totalFrameCount - currentEnd
            let firstChunkFrames = min(framesToCopy, framesToEnd)
            let firstChunkBytes = Int(firstChunkFrames) * bytesPerFrame
            let firstChunkOffset = Int(currentEnd) * bytesPerFrame
            
            // Copy first chunk to end of buffer
            memcpy(destData?.advanced(by: firstChunkOffset), sourceData, firstChunkBytes)
            
            // Copy second chunk to start of buffer if needed
            if firstChunkFrames < framesToCopy {
                let secondChunkFrames = framesToCopy - firstChunkFrames
                let secondChunkBytes = Int(secondChunkFrames) * bytesPerFrame
                memcpy(destData, sourceData.advanced(by: firstChunkBytes), secondChunkBytes)
            }
        } else {
            // No wrap
            let chunkBytes = Int(framesToCopy) * bytesPerFrame
            let offset = Int(currentEnd) * bytesPerFrame
            memcpy(destData?.advanced(by: offset), sourceData, chunkBytes)
        }
        
        fillUsedFrames(framesCount: framesToCopy)
        updateProcessedPackets(inNumberPackets: framesToCopy)
        return true
    }

    /// - Returns: false if the player stopped or a seek was requested
    private func waitForRendererSpace(frames: UInt32) -> Bool {
        while true {
            rendererContext.lock.lock()
            let used = rendererContext.bufferContext.frameUsedCount
            let total = rendererContext.bufferContext.totalFrameCount
            rendererContext.lock.unlock()
            
            if used > total {
                return false
            }
            if total - used >= frames {
                return true
            }
            
            if playerContext.internalState == .disposed
                || playerContext.internalState == .pendingNext
                || playerContext.internalState == .stopped {
                return false
            }
            
            if let playingEntry = playerContext.audioPlayingEntry,
               playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0 {
                processorCallback?(.processSource)
                if rendererContext.waiting.value {
                    rendererContext.packetsSemaphore.signal()
                }
                return false
            }
            
            rendererContext.waiting.write { $0 = true }
            rendererContext.packetsSemaphore.wait()
            rendererContext.waiting.write { $0 = false }
        }
    }
    
    /// Seeks a local file, see `isFileMode`. An Ogg stream can't seek: finding the page for a time
    /// needs random access, and the decoder needs the headers from the start of the stream.
    func processSeek() {
        guard isFileMode, let readingEntry = playerContext.audioReadingEntry else { return }
        let time = readingEntry.seekRequest.time
        guard let bytePosition = decoder.seek(toSeconds: time) else { return }

        audioConverter?.reset()
        readingEntry.lock.lock()
        readingEntry.seekTime = time
        readingEntry.lock.unlock()
        readingEntry.reset()
        // The source delivers data from where the decoder reads on, to pace it
        sourcePosition = bytePosition
        readingEntry.seek(at: Int(bytePosition))
        rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
        playerContext.setInternalState(to: .waitingForDataAfterSeek)
        rendererContext.resetBuffers()
    }
    
    // MARK: - Helper Methods
    
    /// Update the processed packets information
    /// - Parameter inNumberPackets: The number of packets processed
    private func updateProcessedPackets(inNumberPackets: UInt32) {
        guard let readingEntry = playerContext.audioReadingEntry else { return }
        let processedPackCount = readingEntry.processedPacketsState.count
        let maxPackets = 4096
        
        if processedPackCount < maxPackets {
            let count = min(Int(inNumberPackets), maxPackets - Int(processedPackCount))
            let packetSize: UInt32 = UInt32(readingEntry.audioStreamFormat.mBytesPerFrame)
            
            readingEntry.lock.lock()
            readingEntry.processedPacketsState.sizeTotal += (packetSize * UInt32(count))
            readingEntry.processedPacketsState.count += UInt32(count)
            readingEntry.lock.unlock()
        }
    }
    
    /// Advances the processed frames for buffer and reading entry
    /// - Parameter frameCount: The number of frames to advance
    @inline(__always)
    private func fillUsedFrames(framesCount: UInt32) {
        rendererContext.lock.lock()
        rendererContext.bufferContext.frameUsedCount += framesCount
        rendererContext.lock.unlock()
        
        playerContext.audioReadingEntry?.lock.lock()
        playerContext.audioReadingEntry?.framesState.queued += Int(framesCount)
        playerContext.audioReadingEntry?.lock.unlock()
    }
    
    /// Clean up allocated buffers
    private func cleanupBuffers() {
        pcmBuffer = nil
    }
}
