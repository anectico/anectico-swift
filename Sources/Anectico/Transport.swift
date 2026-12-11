import Foundation

enum TransportResult: Equatable {
    case success
    case partialSuccess(rejected: Int64, warning: String)
    case unknown(reason: String)
    case retryable(retryAfterMs: Int64?)
    case dropped(status: Int)
}

enum CaptureTransportResult: Equatable {
    case response(status: Int, body: Data, retryAfterMs: Int64?)
    case retryable(retryAfterMs: Int64?)
}

protocol Transport {
    func sendCapture(_ bodyJson: String) -> CaptureTransportResult

    func sendOtlp(_ bodyJson: String) -> TransportResult
}
