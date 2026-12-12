import Foundation

@MainActor
final class RemoteLocalRequest: NSObject, URLSessionTaskDelegate {
    let id: String
    private let request: URLRequest
    private let emit: @MainActor (RemoteLocalEvent) async throws -> Void
    private var session: URLSession?
    private var transfer: Task<Void, Never>?
    // v2 中继的每请求队列可容纳 4 条消息，预留 1 条给响应头。每个请求只有一个读取任务。
    private static let window = 3
    private var unacknowledged = 0
    private var waiting: CheckedContinuation<Void, Error>?

    init(id: String, request: URLRequest, emit: @escaping @MainActor (RemoteLocalEvent) async throws -> Void) {
        self.id = id
        self.request = request
        self.emit = emit
    }

    func start() {
        let session = URLSession(configuration: .ephemeral)
        self.session = session
        let request = self.request
        let emit = self.emit
        transfer = Task.detached { [weak self] in
            do {
                let (bytes, response) = try await session.bytes(for: request, delegate: self)
                guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                var headers: [String: String] = [:]
                for (key, value) in response.allHeaderFields {
                    if let key = key as? String, let value = value as? String { headers[key] = value }
                }
                try await emit(.headers(response.statusCode, headers))
                var chunk = Data()
                chunk.reserveCapacity(65536)
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count == 65536 {
                        try Task.checkCancellation()
                        try await emit(.data(chunk))
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty { try await emit(.data(chunk)) }
                try Task.checkCancellation()
                try await emit(.finished(nil))
            } catch {
                try? await emit(.finished(error))
            }
            session.finishTasksAndInvalidate()
            await self?.finish()
        }
    }

    func chunkSent() async throws {
        unacknowledged += 1
        if unacknowledged == Self.window { try await waitForAck() }
    }

    func waitForAcknowledgments() async throws {
        while unacknowledged > 0 { try await waitForAck() }
    }

    private func waitForAck() async throws {
        try await withCheckedThrowingContinuation { waiting = $0 }
        try Task.checkCancellation()
    }

    func acknowledge() {
        guard unacknowledged > 0 else { return }
        unacknowledged -= 1
        waiting?.resume()
        waiting = nil
    }

    private func finish() {
        transfer = nil
        session = nil
    }

    func cancel() {
        transfer?.cancel()
        waiting?.resume(throwing: CancellationError())
        waiting = nil
        session?.invalidateAndCancel()
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(RemoteRedirectPolicy.shouldFollow(response) ? request : nil)
    }
}
