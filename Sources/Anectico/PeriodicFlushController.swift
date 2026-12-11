import Foundation

final class PeriodicFlushController {
    typealias Schedule = (@escaping () -> Void, Int) -> () -> Void

    private let intervalMs: Int
    private let schedule: Schedule
    private let flush: () -> Void
    private let lock = NSLock()
    private var cancelTimer: (() -> Void)?
    private var started = false
    private var foreground = true
    private var isShutdown = false
    private var generation: UInt64 = 0

    init(
        intervalMs: Int,
        initiallyForeground: Bool = true,
        schedule: @escaping Schedule,
        flush: @escaping () -> Void
    ) {
        self.intervalMs = intervalMs
        foreground = initiallyForeground
        self.schedule = schedule
        self.flush = flush
    }

    convenience init(
        intervalMs: Int,
        initiallyForeground: Bool = true,
        queue: DispatchQueue,
        flush: @escaping () -> Void
    ) {
        self.init(
            intervalMs: intervalMs,
            initiallyForeground: initiallyForeground,
            schedule: { handler, intervalMs in
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let interval = DispatchTimeInterval.milliseconds(intervalMs)
                timer.schedule(deadline: .now() + interval, repeating: interval)
                timer.setEventHandler(handler: handler)
                timer.activate()
                return {
                    timer.setEventHandler {}
                    timer.cancel()
                }
            },
            flush: flush
        )
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutdown, !started else { return }
        started = true
        scheduleLocked()
    }

    func enteredForeground() {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutdown else { return }
        foreground = true
        scheduleLocked()
    }

    func enteredBackground() {
        lock.lock()
        foreground = false
        generation &+= 1
        let cancel = cancelTimer
        cancelTimer = nil
        lock.unlock()
        cancel?()
    }

    func shutdown() {
        lock.lock()
        guard !isShutdown else {
            lock.unlock()
            return
        }
        isShutdown = true
        foreground = false
        generation &+= 1
        let cancel = cancelTimer
        cancelTimer = nil
        lock.unlock()
        cancel?()
    }

    private func scheduleLocked() {
        guard started, foreground, !isShutdown, intervalMs > 0, cancelTimer == nil else { return }
        let timerGeneration = generation
        cancelTimer = schedule(
            { [weak self] in self?.runScheduledFlush(generation: timerGeneration) },
            intervalMs
        )
    }

    private func runScheduledFlush(generation timerGeneration: UInt64) {
        lock.lock()
        let canFlush = started && foreground && !isShutdown && generation == timerGeneration
        lock.unlock()
        guard canFlush else { return }
        flush()
    }
}
