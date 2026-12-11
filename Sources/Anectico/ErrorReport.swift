import Foundation

struct ErrorReport {
    let traceId: String
    let spanId: String
    let errorId: String
    let startNanos: Int64
    let endNanos: Int64
    let exceptionNanos: Int64
    let errorType: String
    let message: String
    let stackTrace: String
    let framesJson: String?
    let distinctId: String?
    let sessionId: String?
    let release: String?
    let dist: String?
    let fingerprint: String?
    var userId: String?
    var userEmail: String?
    var username: String?
    var userIpAddress: String?
    var userSegment: String?
    var tags: [(String, String)]
    var extra: [(String, String)]
    let breadcrumbsJson: String?
    let resource: ResourceAttributes
    var spanName: String
    var statusCode: Int
    var messageEventLevel: String?

    init(
        traceId: String,
        spanId: String,
        errorId: String,
        startNanos: Int64,
        endNanos: Int64,
        exceptionNanos: Int64,
        errorType: String,
        message: String,
        stackTrace: String,
        framesJson: String?,
        distinctId: String?,
        sessionId: String?,
        release: String?,
        dist: String?,
        fingerprint: String?,
        userId: String? = nil,
        userEmail: String? = nil,
        username: String? = nil,
        userIpAddress: String? = nil,
        userSegment: String? = nil,
        tags: [(String, String)] = [],
        extra: [(String, String)] = [],
        breadcrumbsJson: String?,
        resource: ResourceAttributes,
        spanName: String = OtlpErrorSerializer.spanName,
        statusCode: Int = OtlpErrorSerializer.statusCodeError,
        messageEventLevel: String? = nil
    ) {
        self.traceId = traceId
        self.spanId = spanId
        self.errorId = errorId
        self.startNanos = startNanos
        self.endNanos = endNanos
        self.exceptionNanos = exceptionNanos
        self.errorType = errorType
        self.message = message
        self.stackTrace = stackTrace
        self.framesJson = framesJson
        self.distinctId = distinctId
        self.sessionId = sessionId
        self.release = release
        self.dist = dist
        self.fingerprint = fingerprint
        self.userId = userId
        self.userEmail = userEmail
        self.username = username
        self.userIpAddress = userIpAddress
        self.userSegment = userSegment
        self.tags = tags
        self.extra = extra
        self.breadcrumbsJson = breadcrumbsJson
        self.resource = resource
        self.spanName = spanName
        self.statusCode = statusCode
        self.messageEventLevel = messageEventLevel
    }
}
