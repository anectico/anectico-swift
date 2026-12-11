import Foundation

#if canImport(UIKit)
import UIKit
#endif

typealias BackgroundTaskStarter = (_ name: String, _ expiration: @escaping () -> Void) -> (() -> Void)?

final class AnecticoLifecycle {
    static let eventAppOpened = "$app_opened"
    static let eventAppBackgrounded = "$app_backgrounded"
    static let backgroundFlushTaskName = "anectico.background-flush"

    private let analytics: AnalyticsClient
    private let context: LifecycleContext
    private let onForeground: () -> Void
    private let onBackground: () -> Void
    private let beginBackgroundTask: BackgroundTaskStarter
    private let lock = NSLock()
    private var isActive = false

    init(
        analytics: AnalyticsClient,
        context: LifecycleContext = .empty,
        onForeground: @escaping () -> Void = {},
        onBackground: @escaping () -> Void = {},
        beginBackgroundTask: @escaping BackgroundTaskStarter = AnecticoLifecycle.systemBackgroundTask
    ) {
        self.analytics = analytics
        self.context = context
        self.onForeground = onForeground
        self.onBackground = onBackground
        self.beginBackgroundTask = beginBackgroundTask
    }

    static func systemBackgroundTask(name: String, expiration: @escaping () -> Void) -> (() -> Void)? {
        #if canImport(UIKit)
        guard Bundle.main.bundleURL.pathExtension != "appex" else { return nil }
        let application = UIApplication.shared
        let identifier = application.beginBackgroundTask(withName: name, expirationHandler: expiration)
        guard identifier != .invalid else { return nil }
        return { application.endBackgroundTask(identifier) }
        #else
        return nil
        #endif
    }

    #if canImport(UIKit)
    func register(center: NotificationCenter = .default) {
        center.addObserver(
            self,
            selector: #selector(didBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(didEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        let catchUp = { [weak self] in
            guard let self else { return }
            self.handleInitialApplicationState(
                isActive: UIApplication.shared.applicationState == .active
            )
        }
        if Thread.isMainThread {
            catchUp()
        } else {
            DispatchQueue.main.async(execute: catchUp)
        }
    }

    func unregister(center: NotificationCenter = .default) {
        center.removeObserver(self)
    }

    @objc private func didBecomeActive() {
        handleBecameActive()
    }

    @objc private func didEnterBackground() {
        handleEnteredBackground()
    }
    #else
    func register(center: NotificationCenter = .default) {
    }

    func unregister(center: NotificationCenter = .default) {}
    #endif

    func handleBecameActive() {
        lock.lock()
        let transitioned = !isActive
        isActive = true
        lock.unlock()
        if transitioned {
            onForeground()
            analytics.captureSDKOwned(
                AnecticoLifecycle.eventAppOpened,
                ownedProperties: context.appOpenedProperties
            )
        }
    }

    func handleEnteredBackground() {
        lock.lock()
        let transitioned = isActive
        isActive = false
        lock.unlock()
        if transitioned {
            onBackground()
            analytics.capture(AnecticoLifecycle.eventAppBackgrounded)
            let assertion = BackgroundAssertion()
            assertion.attach(beginBackgroundTask(AnecticoLifecycle.backgroundFlushTaskName) { assertion.finish() })
            analytics.flushAsync { _ in assertion.finish() }
        }
    }

    func handleInitialApplicationState(isActive: Bool) {
        if isActive {
            handleBecameActive()
        } else {
            lock.lock()
            let alreadyActive = self.isActive
            lock.unlock()
            if !alreadyActive {
                onBackground()
            }
        }
    }
}

private final class BackgroundAssertion {
    private let lock = NSLock()
    private var end: (() -> Void)?
    private var finished = false

    func attach(_ end: (() -> Void)?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            end?()
            return
        }
        self.end = end
        lock.unlock()
    }

    func finish() {
        lock.lock()
        finished = true
        let end = self.end
        self.end = nil
        lock.unlock()
        end?()
    }
}

struct LifecycleContext {
    let release: String
    let appVersion: String
    let appBuild: String
    let platform: String
    let osName: String
    let osVersion: String
    let deviceFamily: String

    static let empty = LifecycleContext(
        release: "",
        appVersion: "",
        appBuild: "",
        platform: "ios",
        osName: "iOS",
        osVersion: "",
        deviceFamily: ""
    )

    var appOpenedProperties: [String: String] {
        [
            "$anectico_lifecycle": "app_opened_v1",
            "$release": release,
            "$app_version": appVersion,
            "$app_build": appBuild,
            "$platform": platform,
            "$os_name": osName,
            "$os_version": osVersion,
            "$device_family": deviceFamily,
        ]
    }
}
