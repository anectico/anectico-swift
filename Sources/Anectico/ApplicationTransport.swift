import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@_spi(Testing) public struct ApplicationRequest {
    public let url: URL
    public let projectID: String
    public let apiKey: String
    public let body: Data
}

@_spi(Testing) public enum ApplicationTransportResult {
    case response(status: Int, body: Data, retryAfterMs: Int64?)
    case failure(ApplicationFailure)
}

@_spi(Testing) public protocol ApplicationTransport: AnyObject {
    func post(_ request: ApplicationRequest, cancellation: ApplicationCancellation) async -> ApplicationTransportResult
}

@_spi(Testing) public final class ApplicationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var callbacks: [UUID: @Sendable () -> Void] = [:]
    init() {}
    public var isCancelled: Bool { locked(lock) { cancelled } }
    @discardableResult
    public func observe(_ action: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let run = locked(lock) { () -> Bool in
            if cancelled { return true }
            callbacks[id] = action; return false
        }
        if run { DispatchQueue.global().async { action() } }
        return id
    }
    public func remove(_ id: UUID) { _ = locked(lock) { callbacks.removeValue(forKey: id) } }
    public func cancel() {
        let actions = locked(lock) { () -> [@Sendable () -> Void] in
            cancelled = true
            let actions = Array(callbacks.values); callbacks.removeAll(); return actions
        }
        if !actions.isEmpty { DispatchQueue.global().async { actions.forEach { $0() } } }
    }
    func sleep(milliseconds: Int64) async -> Bool {
        guard !isCancelled else { return false }
        guard milliseconds > 0 else { return true }
        let sleeper = Task { try await Task.sleep(nanoseconds: UInt64(min(milliseconds, 3_600_000)) * 1_000_000) }
        let id = observe { sleeper.cancel() }
        defer { remove(id) }
        do { try await sleeper.value; return !isCancelled } catch { return false }
    }
}

func locked<T>(_ lock: NSLock, _ body: () throws -> T) rethrows -> T {
    lock.lock(); defer { lock.unlock() }; return try body()
}

struct ApplicationConfiguration {
    let endpoint: String
    let projectID: String
    let apiKey: String

    func request(path: String, body: Data) -> ApplicationRequest {
        ApplicationRequest(url: URL(string: endpoint + path)!, projectID: projectID, apiKey: apiKey, body: body)
    }
    static func validate(endpoint: String, projectID: String) throws {
        guard let u = URLComponents(string: endpoint), ["http", "https"].contains(u.scheme?.lowercased() ?? ""),
            u.host?.isEmpty == false, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil,
            u.port == nil || (1...65535).contains(u.port!),
            UUID(uuidString: projectID)?.uuidString.lowercased() == projectID,
            projectID != "00000000-0000-0000-0000-000000000000"
        else {
            throw AnecticoError.options("projectId must be a canonical lowercase project UUID")
        }
    }
}

@_spi(Testing) public final class HTTPApplicationTransport: ApplicationTransport {
    private let timeout: TimeInterval
    public init(timeout: TimeInterval = 10) { self.timeout = timeout.isFinite ? min(max(timeout, 0.05), 30) : 10 }
    public func post(
        _ request: ApplicationRequest, cancellation: ApplicationCancellation
    ) async -> ApplicationTransportResult {
        guard request.body.count <= 128 * 1024 else { return .failure(ApplicationFailure(.invalidRequest)) }
        if cancellation.isCancelled { return .failure(ApplicationFailure(.cancelled)) }
        return await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation { continuation in
                    let receiver = ApplicationResponseReceiver(cancellation: cancellation, continuation: continuation)
                    receiver.start(request, timeout: timeout)
                }
            }, onCancel: { cancellation.cancel() })
    }
}

private final class ApplicationResponseReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let cancellation: ApplicationCancellation
    private var continuation: CheckedContinuation<ApplicationTransportResult, Never>?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var session: URLSession?
    private var timeoutWork: DispatchWorkItem?
    private var observation: UUID?

    init(cancellation: ApplicationCancellation, continuation: CheckedContinuation<ApplicationTransportResult, Never>) {
        self.cancellation = cancellation; self.continuation = continuation
    }
    func start(_ request: ApplicationRequest, timeout: TimeInterval) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.urlCache = nil
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        var wire = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        wire.httpMethod = "POST"; wire.httpBody = request.body
        wire.setValue("application/json", forHTTPHeaderField: "Content-Type")
        wire.setValue(request.apiKey, forHTTPHeaderField: "X-API-Key")
        let task = session.dataTask(with: wire)
        let timer = DispatchWorkItem { [weak self] in self?.fail(.transportError) }
        timeoutWork = timer
        observation = cancellation.observe { [weak self] in self?.fail(.cancelled) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        if cancellation.isCancelled { fail(.cancelled) } else { task.resume() }
    }
    private func fail(_ kind: ApplicationFailure.Kind) {
        let status = locked(lock) { response?.statusCode }
        finish(.failure(ApplicationFailure(kind, status: status, retryable: kind != .cancelled)))
    }
    private func finish(_ result: ApplicationTransportResult) {
        let pending = locked(lock) { () -> CheckedContinuation<ApplicationTransportResult, Never>? in
            let pending = continuation; continuation = nil; return pending
        }
        guard let pending else { return }
        timeoutWork?.cancel()
        if let observation { cancellation.remove(observation) }
        session?.invalidateAndCancel()
        pending.resume(returning: result)
    }
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
        finish(.failure(ApplicationFailure(.refused, code: "redirect", status: response.statusCode)))
    }
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel); fail(.transportError); return
        }
        let accept = locked(lock) { () -> Bool in
            self.response = response
            return continuation != nil && response.expectedContentLength <= ApplicationWire.maxBytes
        }
        completionHandler(accept ? .allow : .cancel)
        if !accept { fail(.invalidResponse) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow = locked(lock) { () -> Bool in
            guard continuation != nil else { return false }
            if data.count > ApplicationWire.maxBytes - body.count { return true }
            body.append(data); return false
        }
        if overflow { fail(.invalidResponse) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: ApplicationTransportResult = locked(lock) {
            guard let response else { return .failure(ApplicationFailure(.transportError, retryable: true)) }
            let status = response.statusCode, hint = Self.retryAdvice(response)
            guard error == nil else {
                return .failure(
                    ApplicationFailure(.transportError, status: status, retryable: true, retryAfterMs: hint))
            }
            if response.value(forHTTPHeaderField: "Content-Encoding") == nil,
                response.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
                let length = response.value(forHTTPHeaderField: "Content-Length"), Int64(length) != Int64(body.count)
            {
                return .failure(
                    ApplicationFailure(.invalidResponse, status: status, retryable: true, retryAfterMs: hint))
            }
            if (try? ApplicationWire.object(body)) == nil {
                return .failure(
                    ApplicationFailure(.invalidResponse, status: status, retryable: true, retryAfterMs: hint))
            }
            return .response(status: status, body: body, retryAfterMs: hint)
        }
        finish(result)
    }
    private static func retryAdvice(_ response: HTTPURLResponse) -> Int64? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = Double(raw), seconds.isFinite { return Int64(min(max(seconds, 0), 3600) * 1000) }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return f.date(from: raw).map { Int64(min(max($0.timeIntervalSinceNow, 0), 3600) * 1000) }
    }
}
