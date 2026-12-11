import Foundation

#if canImport(UIKit)
import UIKit
#endif

struct MobileRuntimeContext {
    var deviceModelIdentifier: String
    var deviceModelName: String
    var osName: String
    var osVersion: String
    var appVersion: String
    var appBuild: String
    var distroName: String = ""
    var distroVersion: String = ""

    static let empty = MobileRuntimeContext(
        deviceModelIdentifier: "",
        deviceModelName: "",
        osName: "",
        osVersion: "",
        appVersion: "",
        appBuild: ""
    )

    static func current(bundle: Bundle = .main) -> MobileRuntimeContext {
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let appBuild = bundle.infoDictionary?["CFBundleVersion"] as? String ?? ""

        #if canImport(UIKit)
        let device = UIDevice.current
        return MobileRuntimeContext(
            deviceModelIdentifier: modelIdentifier(),
            deviceModelName: device.model,
            osName: device.systemName,
            osVersion: device.systemVersion,
            appVersion: appVersion,
            appBuild: appBuild
        )
        #else
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return MobileRuntimeContext(
            deviceModelIdentifier: "",
            deviceModelName: "",
            osName: "macOS",
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            appVersion: appVersion,
            appBuild: appBuild
        )
        #endif
    }

    func fillingAppDefaults(version: String?, build: String?) -> MobileRuntimeContext {
        var resolved = self
        if let version, !version.isEmpty {
            resolved.appVersion = version
        }
        if let build, !build.isEmpty {
            resolved.appBuild = build
        }
        return resolved
    }

    private static func modelIdentifier() -> String {
        #if canImport(UIKit)
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
            !simulated.isEmpty
        {
            return simulated
        }
        var systemInfo = utsname()
        guard uname(&systemInfo) == 0 else { return "" }
        return withUnsafeBytes(of: &systemInfo.machine) { bytes in
            guard let baseAddress = bytes.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: baseAddress)
        }
        #else
        return ""
        #endif
    }
}
