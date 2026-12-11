import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@_spi(Testing) public struct NativeReplayRequest {
    public let url: URL
    public let method: String
    public let apiKey: String
    public let body: Data?
    public init(url: URL, method: String, apiKey: String, body: Data?) {
        self.url = url; self.method = method; self.apiKey = apiKey; self.body = body
    }
}
@_spi(Testing) public protocol NativeReplayTransport: AnyObject {
    func send(_ request: NativeReplayRequest, cancellation: ApplicationCancellation) async -> ApplicationTransportResult
}

@_spi(Testing) public final class HTTPNativeReplayTransport: NativeReplayTransport {
    private let timeout: TimeInterval
    public init(timeout: TimeInterval = 2) { self.timeout = timeout.isFinite ? min(max(timeout, 0.05), 2) : 2 }
    public func send(
        _ request: NativeReplayRequest, cancellation: ApplicationCancellation
    ) async -> ApplicationTransportResult {
        guard request.body?.count ?? 0 <= 266_240 else { return .failure(ApplicationFailure(.invalidRequest)) }
        if cancellation.isCancelled { return .failure(ApplicationFailure(.cancelled)) }
        return await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation { continuation in
                    NativeReplayResponse(cancellation: cancellation, continuation: continuation).start(
                        request, timeout: timeout)
                }
            }, onCancel: { cancellation.cancel() })
    }
}
private final class NativeReplayResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let cancellation: ApplicationCancellation
    private var continuation: CheckedContinuation<ApplicationTransportResult, Never>?
    private var response: HTTPURLResponse?, session: URLSession?
    private var body = Data(), maximum = 16_384
    private var observation: UUID?, timer: DispatchWorkItem?
    init(cancellation: ApplicationCancellation, continuation: CheckedContinuation<ApplicationTransportResult, Never>) {
        self.cancellation = cancellation; self.continuation = continuation
    }
    func start(_ request: NativeReplayRequest, timeout: TimeInterval) {
        maximum = request.method == "GET" ? 262_144 : 16_384
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.urlCache = nil
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil); self.session = session
        var wire = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        wire.httpMethod = request.method; wire.httpBody = request.body
        wire.setValue("application/json", forHTTPHeaderField: "Accept")
        wire.setValue("application/json", forHTTPHeaderField: "Content-Type")
        wire.setValue(request.apiKey, forHTTPHeaderField: "X-API-Key")
        let task = session.dataTask(with: wire)
        let timer = DispatchWorkItem { [weak self] in
            self?.finish(.failure(ApplicationFailure(.transportError, retryable: true)))
        }
        self.timer = timer
        observation = cancellation.observe { [weak self] in self?.finish(.failure(ApplicationFailure(.cancelled))) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        if cancellation.isCancelled { finish(.failure(ApplicationFailure(.cancelled))) } else { task.resume() }
    }
    private func finish(_ result: ApplicationTransportResult) {
        let pending = locked(lock) { () -> CheckedContinuation<ApplicationTransportResult, Never>? in
            let pending = continuation; continuation = nil; return pending
        }
        guard let pending else { return }
        timer?.cancel(); if let observation { cancellation.remove(observation) }
        session?.invalidateAndCancel(); pending.resume(returning: result)
    }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil);
        finish(.failure(ApplicationFailure(.refused, code: "redirect", status: response.statusCode)))
    }
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(ApplicationFailure(.invalidResponse, retryable: true))); return
        }
        let accept = locked(lock) { () -> Bool in
            self.response = response; return continuation != nil && response.expectedContentLength <= maximum
        }
        completionHandler(accept ? .allow : .cancel)
        if !accept { finish(.failure(ApplicationFailure(.invalidResponse, retryable: true))) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow = locked(lock) { () -> Bool in
            guard continuation != nil else { return false }
            guard data.count <= maximum - body.count else { return true }; body.append(data); return false
        }
        if overflow { finish(.failure(ApplicationFailure(.invalidResponse, retryable: true))) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: ApplicationTransportResult = locked(lock) {
            guard let response else { return .failure(ApplicationFailure(.transportError, retryable: true)) }
            let advice = Self.retryAdvice(response)
            guard error == nil else {
                return .failure(
                    ApplicationFailure(
                        .transportError, status: response.statusCode, retryable: true, retryAfterMs: advice))
            }
            if response.value(forHTTPHeaderField: "Content-Encoding") == nil,
                response.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
                let raw = response.value(forHTTPHeaderField: "Content-Length"), Int(raw) != body.count
            {
                return .failure(ApplicationFailure(.invalidResponse, retryable: true, retryAfterMs: advice))
            }
            return .response(status: response.statusCode, body: body, retryAfterMs: advice)
        }
        finish(result)
    }
    private static func retryAdvice(_ response: HTTPURLResponse) -> Int64? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = Double(raw), seconds.isFinite { return Int64(min(max(seconds, 0), 3600) * 1000) }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX");
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: raw).map { Int64(min(max($0.timeIntervalSinceNow, 0), 3600) * 1000) }
    }
}
