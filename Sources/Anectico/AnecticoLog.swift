import Foundation

#if canImport(os)
import os.log
#endif

enum AnecticoLog {
    #if canImport(os)
    private static let log = OSLog(subsystem: "com.anectico.sdk", category: "Anectico")
    #endif

    nonisolated(unsafe) static var level: AnecticoLogLevel = .warn

    nonisolated(unsafe) static var listener: ((String, String) -> Void)?

    static func d(_ message: String) {
        guard level <= .debug else { return }
        listener?("D", message)
        #if canImport(os)
        os_log("%{public}@", log: log, type: .debug, message)
        #endif
    }

    static func w(_ message: String) {
        guard level <= .warn else { return }
        listener?("W", message)
        #if canImport(os)
        os_log("%{public}@", log: log, type: .default, message)
        #endif
    }

    static func e(_ message: String, _ error: Error? = nil) {
        guard level <= .error else { return }
        listener?("E", message)
        #if canImport(os)
        if let error {
            os_log("%{public}@: %{public}@", log: log, type: .error, message, String(describing: error))
        } else {
            os_log("%{public}@", log: log, type: .error, message)
        }
        #endif
    }
}
