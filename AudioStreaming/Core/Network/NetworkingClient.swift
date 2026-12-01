//
//  Created by Dimitrios Chatzieleftheriou on 26/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

enum DataStreamError: Error {
    case unknown
    case sessionDeinit
}

public enum NetworkError: Error, Equatable {
    case failure(Error)
    case serverError
    case missingData
    public static func == (lhs: NetworkError, rhs: NetworkError) -> Bool {
        switch (lhs, rhs) {
        case (.failure, failure):
            return true
        case (.serverError, .serverError):
            return true
        case (.missingData, .missingData):
            return true
        default:
            return false
        }
    }
}

protocol StreamTaskProvider: AnyObject {
    func dataStream(for request: URLSessionTask) -> NetworkDataStream?
}

extension URLSessionConfiguration {
    static var networkingConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .avStreaming
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.shouldUseExtendedBackgroundIdleMode = true
        return configuration
    }
}

final class NetworkingClient {
    private(set) var session: URLSession
    weak var delegate: NetworkSessionDelegate?
    let networkQueue: DispatchQueue
    private let configuration: URLSessionConfiguration
    private let delegateQueue: OperationQueue

    var tasksLock = UnfairLock()
    var tasks = BiMap<URLSessionTask, NetworkDataStream>()

    init(configuration: URLSessionConfiguration = .networkingConfiguration,
         delegate: NetworkSessionDelegate = NetworkSessionDelegate(),
         networkQueue: DispatchQueue = DispatchQueue(label: "audio.streaming.session.network.queue"),
         clientCertificateProvider: ClientCertificateProvider? = nil)
    {
        delegate.clientCertificateProvider = clientCertificateProvider
        let delegateQueue = operationQueue(underlyingQueue: networkQueue)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
        self.session = session
        self.delegate = delegate
        self.networkQueue = networkQueue
        self.configuration = configuration
        self.delegateQueue = delegateQueue
        delegate.taskProvider = self
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Cancels every request and continues with a new connection.
    ///
    /// Over HTTP/2 all requests share one connection, and the data a server has already sent for a
    /// cancelled request still arrives ahead of the next response. On a slow link a skipped song
    /// delays the next one by tens of seconds. A new connection leaves that data behind.
    func reset() {
        tasksLock.withLock {
            guard let delegate else { return }
            session.invalidateAndCancel()
            session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
        }
    }

    /// Creates a data stream for the given `URLRequest`
    /// - parameter request: A `URLRequest` to be used for the data stream
    func stream(request: URLRequest) -> NetworkDataStream {
        let stream = NetworkDataStream(id: UUID(), underlyingQueue: networkQueue)
        setupRequest(stream, request: request)
        return stream
    }

    func remove(task: NetworkDataStream) {
        tasksLock.withLock {
            if !tasks.isEmpty {
                tasks[task] = nil
            }
        }
    }

    @discardableResult
    func task(request: URLRequest, completion: @escaping (Result<Data, Error>) -> Void) -> URLSessionDataTask {
        let task = tasksLock.withLock { session }.dataTask(with: request) { data, _, error in
            if let error {
                completion(Result<Data, Error>.failure(error))
                return
            }
            if let data {
                completion(Result<Data, Error>.success(data))
            }
        }
        task.resume()
        return task
    }

    // MARK: Private

    /// Schedules the given `NetworkDataStream` to be performed immediately
    /// - parameter stream: The `NetworkDataStream` object to be performed
    /// - parameter request: The `URLRequest` for the `stream`
    private func setupRequest(_ stream: NetworkDataStream, request: URLRequest) {
        tasksLock.lock(); defer { tasksLock.unlock() }
        guard !stream.isCancelled else { return }
        let task = stream.task(for: request, using: session)
        tasks[stream] = task
    }
}

// MARK: StreamTaskProvider conformance

extension NetworkingClient: StreamTaskProvider {
    func dataStream(for request: URLSessionTask) -> NetworkDataStream? {
        tasksLock.withLock {
            tasks[request] ?? nil
        }
    }

    func sessionTask(for stream: NetworkDataStream) -> URLSessionTask? {
        tasksLock.withLock {
            tasks[stream] ?? nil
        }
    }
}

// MARK: Helper

private func operationQueue(underlyingQueue: DispatchQueue) -> OperationQueue {
    let delegateQueue = OperationQueue()
    delegateQueue.qualityOfService = .default
    delegateQueue.maxConcurrentOperationCount = 1
    delegateQueue.underlyingQueue = underlyingQueue
    delegateQueue.name = "com.decimal.session.delegate.queue"
    return delegateQueue
}
