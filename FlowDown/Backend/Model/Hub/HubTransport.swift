import Foundation

enum HubTransportError: Error, Equatable {
    /// The server answered with a non-success status; the body was not written.
    case httpStatus(Int)
    /// Writing to disk failed (`underlying` keeps the POSIX/Cocoa code for classification).
    case write(domain: String, code: Int)
}

/// Network seam for model hubs: plain requests for metadata and a streamed,
/// resumable body writer for model files.
protocol HubTransport: AnyObject {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Streams the response body into `fileURL`. When `offset > 0` a `Range` request is sent and
    /// bytes are appended after `offset` if the server answers `206`; a plain `200` rewrites the file
    /// from the start. `onLength` reports the file length on disk as it grows.
    func download(_ request: URLRequest, to fileURL: URL, resumingFrom offset: Int64, onLength: @escaping (Int64) -> Void) async throws
}

extension HubTransport {
    static func rangeRequest(_ request: URLRequest, offset: Int64) -> URLRequest {
        var request = request
        request.timeoutInterval = 60
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        return request
    }
}

/// `URLSession` backed transport. Each body chunk is appended to the partial file as it
/// arrives, so an interrupted transfer (network loss, suspension, app termination) keeps
/// everything received so far and the next attempt resumes with `Range`.
final class URLSessionHubTransport: NSObject, HubTransport, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = URLSessionHubTransport()

    private final class Transfer {
        let fileURL: URL
        let requestedOffset: Int64
        let onLength: (Int64) -> Void
        var continuation: CheckedContinuation<Void, Error>?
        var handle: FileHandle?
        var length: Int64 = 0
        var failure: Error?

        init(fileURL: URL, requestedOffset: Int64, onLength: @escaping (Int64) -> Void, continuation: CheckedContinuation<Void, Error>) {
            self.fileURL = fileURL
            self.requestedOffset = requestedOffset
            self.onLength = onLength
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "wiki.qaq.flowdown.hub-transport"
        return queue
    }()

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }()

    private let metadataSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await metadataSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    func download(_ request: URLRequest, to fileURL: URL, resumingFrom offset: Int64, onLength: @escaping (Int64) -> Void) async throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) { FileManager.default.createFile(atPath: fileURL.path, contents: nil) }
        let task = session.dataTask(with: Self.rangeRequest(request, offset: offset))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    transfers[task.taskIdentifier] = Transfer(fileURL: fileURL, requestedOffset: offset, onLength: onLength, continuation: continuation)
                }
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func transfer(for task: URLSessionTask) -> Transfer? { lock.withLock { transfers[task.taskIdentifier] } }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = transfer(for: dataTask) else { return completionHandler(.cancel) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else {
            transfer.failure = HubTransportError.httpStatus(status)
            return completionHandler(.cancel)
        }
        do {
            let handle = try FileHandle(forWritingTo: transfer.fileURL)
            let start: Int64 = status == 206 ? transfer.requestedOffset : 0
            try handle.truncate(atOffset: UInt64(start))
            try handle.seek(toOffset: UInt64(start))
            transfer.handle = handle
            transfer.length = start
            transfer.onLength(start)
            completionHandler(.allow)
        } catch {
            transfer.failure = Self.writeError(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask), let handle = transfer.handle else { return }
        do {
            try handle.write(contentsOf: data)
            transfer.length += Int64(data.count)
            transfer.onLength(transfer.length)
        } catch {
            transfer.failure = Self.writeError(error)
            dataTask.cancel()
        }
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        try? transfer.handle?.synchronize()
        try? transfer.handle?.close()
        let continuation = transfer.continuation
        transfer.continuation = nil
        if let failure = transfer.failure {
            continuation?.resume(throwing: failure)
        } else if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }

    private static func writeError(_ error: Error) -> HubTransportError {
        let nsError = error as NSError
        return .write(domain: nsError.domain, code: nsError.code)
    }
}
