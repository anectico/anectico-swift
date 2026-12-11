import Foundation

public struct CaptureOptions: Sendable {
    public var messageId: String?

    public init(messageId: String? = nil) {
        self.messageId = messageId
    }
}

public struct CaptureLevel: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let debug = CaptureLevel(rawValue: "debug")
    public static let info = CaptureLevel(rawValue: "info")
    public static let warning = CaptureLevel(rawValue: "warning")
    public static let error = CaptureLevel(rawValue: "error")
    public static let fatal = CaptureLevel(rawValue: "fatal")
}

public struct AnecticoUser: Equatable, Sendable {
    public var id: String?
    public var email: String?
    public var username: String?
    public var ipAddress: String?
    public var segment: String?

    public init(
        id: String? = nil,
        email: String? = nil,
        username: String? = nil,
        ipAddress: String? = nil,
        segment: String? = nil
    ) {
        self.id = id
        self.email = email
        self.username = username
        self.ipAddress = ipAddress
        self.segment = segment
    }
}

public struct ErrorCaptureOptions {
    public var tags: [String: String]
    public var extra: [String: Any]
    public var user: AnecticoUser?
    public var level: CaptureLevel?
    public var fingerprint: [String]?

    public init(
        tags: [String: String] = [:],
        extra: [String: Any] = [:],
        user: AnecticoUser? = nil,
        level: CaptureLevel? = nil,
        fingerprint: [String]? = nil
    ) {
        self.tags = tags
        self.extra = extra
        self.user = user
        self.level = level
        self.fingerprint = fingerprint
    }
}
