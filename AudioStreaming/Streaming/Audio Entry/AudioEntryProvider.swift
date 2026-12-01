//
//  Created by Dimitrios Chatzieleftheriou on 11/11/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation

protocol AudioEntryProviding {
    func provideAudioEntry(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> AudioEntry
    func provideAudioEntry(url: URL, headers: [String: String]) -> AudioEntry
    func provideAudioEntry(url: URL) -> AudioEntry
    func provideAudioEntry(url: URL, headers: [String: String], recordingURL: URL,
                           recordingEnded: ((Bool) -> Void)?) -> AudioEntry
}

final class AudioEntryProvider: AudioEntryProviding {
    /// Each source gets its own client, so closing one source can drop its connection
    private let makeNetworkingClient: () -> NetworkingClient
    private let underlyingQueue: DispatchQueue
    private let outputAudioFormat: AVAudioFormat

    init(makeNetworkingClient: @escaping () -> NetworkingClient,
         underlyingQueue: DispatchQueue,
         outputAudioFormat: AVAudioFormat)
    {
        self.makeNetworkingClient = makeNetworkingClient
        self.underlyingQueue = underlyingQueue
        self.outputAudioFormat = outputAudioFormat
    }

    func provideAudioEntry(url: URL, headers: [String: String]) -> AudioEntry {
        let source = self.source(for: url, httpMethod: nil, httpBody: nil, headers: headers)
        return AudioEntry(source: source,
                          entryId: AudioEntryId(id: url.absoluteString),
                          outputAudioFormat: outputAudioFormat)
    }
    
    func provideAudioEntry(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> AudioEntry {
        let source = self.source(for: url, httpMethod: httpMethod, httpBody: httpBody, headers: headers)
        return AudioEntry(source: source,
                          entryId: AudioEntryId(id: url.absoluteString),
                          outputAudioFormat: outputAudioFormat)
    }

    func provideAudioEntry(url: URL) -> AudioEntry {
        provideAudioEntry(url: url, headers: [:])
    }

    func provideAudioEntry(url: URL, headers: [String: String], recordingURL: URL,
                           recordingEnded: ((Bool) -> Void)?) -> AudioEntry {
        let source = url.isFileURL
            ? provideFileAudioSource(url: url)
            : provideAudioSource(url: url, httpMethod: nil, httpBody: nil, headers: headers,
                                 recordingURL: recordingURL, recordingEnded: recordingEnded)
        return AudioEntry(source: source,
                          entryId: AudioEntryId(id: url.absoluteString),
                          outputAudioFormat: outputAudioFormat)
    }
    
    func provideAudioSource(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String],
                            recordingURL: URL? = nil,
                            recordingEnded: ((Bool) -> Void)? = nil) -> CoreAudioStreamSource {
        RemoteAudioSource(networking: makeNetworkingClient(),
                          url: url,
                          httpMethod: httpMethod,
                          httpBody: httpBody,
                          underlyingQueue: underlyingQueue,
                          httpHeaders: headers,
                          recordingURL: recordingURL,
                          recordingEnded: recordingEnded)
    }

    func provideFileAudioSource(url: URL) -> CoreAudioStreamSource {
        FileAudioSource(url: url, underlyingQueue: underlyingQueue)
    }

    func source(for url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> CoreAudioStreamSource {
        guard !url.isFileURL else {
            return provideFileAudioSource(url: url)
        }
        return provideAudioSource(url: url, httpMethod: httpMethod, httpBody: httpBody, headers: headers)
    }
}
