import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class HttpTransport: Transport {
    static let maxRetryAfterSeconds: Int64 = 3600

    private let endpoint: String
    private let apiKey: String
    private let captureApiKey: String?
    private let session: URLSession
    private let timeout: TimeInterval

    init(
        endpoint: String,
        apiKey: String,
        session: URLSession = HttpTransport.defaultSession(),
        timeout: TimeInterval = 15,
        captureApiKey: String? = nil
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.captureApiKey = captureApiKey
        self.session = session
        self.timeout = timeout
    }

    static func defaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        #if !os(Linux)
        configuration.waitsForConnectivity = false
        #endif
        return URLSession(configuration: configuration)
    }

    func sendCapture(_ bodyJson: String) -> CaptureTransportResult {
        guard let captureApiKey else {
            return .response(status: 401, body: Data(), retryAfterMs: nil)
        }
        guard let url = URL(string: endpoint + "/api/v1/capture") else { return .retryable(retryAfterMs: nil) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(captureApiKey, forHTTPHeaderField: "X-API-Key")
        request.httpBody = Data(bodyJson.utf8)
        let receiver = CaptureResponseReceiver()
        #if canImport(FoundationNetworking)
        let requestSession = URLSession(configuration: session.configuration, delegate: receiver, delegateQueue: nil)
        defer { requestSession.invalidateAndCancel() }
        let task = requestSession.dataTask(with: request)
        #else
        let task = session.dataTask(with: request)
        task.delegate = receiver
        #endif
        task.resume()
        guard receiver.finished.wait(timeout: .now() + timeout) == .success else {
            task.cancel()
            return .retryable(retryAfterMs: nil)
        }
        return receiver.result
    }

    func sendOtlp(_ bodyJson: String) -> TransportResult {
        post(path: "/v1/traces", body: bodyJson, authHeader: "x-anectico-api-key")
    }

    private func post(path: String, body: String, authHeader: String) -> TransportResult {
        guard let url = URL(string: endpoint + path) else {
            AnecticoLog.d("transport: malformed URL for \(endpoint + path)")
            return .retryable(retryAfterMs: nil)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: authHeader)
        request.httpBody = Data(body.utf8)

        let receiver = ResponseReceiver()
        #if canImport(FoundationNetworking)
        let requestSession = URLSession(configuration: session.configuration, delegate: receiver, delegateQueue: nil)
        defer { requestSession.invalidateAndCancel() }
        let task = requestSession.dataTask(with: request)
        #else
        let task = session.dataTask(with: request)
        task.delegate = receiver
        #endif
        task.resume()
        guard receiver.finished.wait(timeout: .now() + timeout) == .success else {
            receiver.timedOut()
            task.cancel()
            return receiver.result
        }
        return receiver.result
    }

    private final class CaptureResponseReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let finished = DispatchSemaphore(value: 0)
        private(set) var result: CaptureTransportResult = .retryable(retryAfterMs: nil)
        private var response: HTTPURLResponse?
        private var body = Data()
        private var completed = false

        private func finish(_ result: CaptureTransportResult) {
            guard !completed else { return }
            self.result = result
            completed = true
            finished.signal()
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            finish(.retryable(retryAfterMs: nil))
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard !completed, let http = response as? HTTPURLResponse,
                response.expectedContentLength <= Int64(CaptureAcknowledgement.maxBytes)
            else {
                finish(.retryable(retryAfterMs: nil))
                completionHandler(.cancel)
                return
            }
            self.response = http
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !completed else { return }
            guard data.count <= CaptureAcknowledgement.maxBytes - body.count else {
                finish(.retryable(retryAfterMs: nil))
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard !completed else { return }
            guard error == nil, let response else {
                finish(.retryable(retryAfterMs: nil))
                return
            }
            if response.value(forHTTPHeaderField: "Content-Encoding") == nil,
                response.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
                let length = response.value(forHTTPHeaderField: "Content-Length"),
                Int64(length) != Int64(body.count)
            {
                finish(.retryable(retryAfterMs: nil))
                return
            }
            finish(
                .response(status: response.statusCode, body: body, retryAfterMs: HttpTransport.retryAfterMs(response)))
        }
    }

    private final class ResponseReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let finished = DispatchSemaphore(value: 0)
        private(set) var result: TransportResult = .retryable(retryAfterMs: nil)
        private let lock = NSLock()
        private var response: HTTPURLResponse?
        private var body = Data()
        private var completed = false

        private func finish(_ result: TransportResult) {
            guard !completed else { return }
            self.result = result
            completed = true
            finished.signal()
        }

        func timedOut() {
            lock.lock()
            defer { lock.unlock() }
            finish(response == nil ? .retryable(retryAfterMs: nil) : .unknown(reason: "incomplete_otlp_receipt"))
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            defer { lock.unlock() }
            finish(.dropped(status: response.statusCode))
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            defer { lock.unlock() }
            guard !completed, let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            self.response = http
            guard (200...299).contains(http.statusCode) else {
                finish(HttpTransport.classify(status: http.statusCode, response: http))
                completionHandler(.cancel)
                return
            }
            guard response.expectedContentLength <= Int64(OtlpAcknowledgement.maxBytes) else {
                finish(.unknown(reason: "oversized_otlp_receipt"))
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            defer { lock.unlock() }
            guard !completed else { return }
            guard data.count <= OtlpAcknowledgement.maxBytes - body.count else {
                finish(.unknown(reason: "oversized_otlp_receipt"))
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            defer { lock.unlock() }
            guard !completed else { return }
            guard let response else { finish(.retryable(retryAfterMs: nil)); return }
            guard error == nil else { finish(.unknown(reason: "incomplete_otlp_receipt")); return }
            if response.value(forHTTPHeaderField: "Content-Encoding") == nil,
                response.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
                let length = response.value(forHTTPHeaderField: "Content-Length"), Int64(length) != Int64(body.count)
            {
                finish(.unknown(reason: "incomplete_otlp_receipt")); return
            }
            finish(OtlpAcknowledgement.parse(body))
        }
    }

    static func classify(status: Int, response: HTTPURLResponse) -> TransportResult {
        switch status {
        case 429:
            return .retryable(retryAfterMs: retryAfterMs(response))
        case 500...:
            return .retryable(retryAfterMs: nil)
        default:
            return .dropped(status: status)
        }
    }

    private static func retryAfterMs(_ response: HTTPURLResponse) -> Int64? {
        guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        if let seconds = Int64(trimmed) {
            return min(max(seconds, 0), HttpTransport.maxRetryAfterSeconds) * 1000
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        guard let date = formatter.date(from: trimmed) else { return nil }
        let seconds = min(max(date.timeIntervalSinceNow.rounded(.up), 0), Double(HttpTransport.maxRetryAfterSeconds))
        return Int64(seconds) * 1000
    }
}
