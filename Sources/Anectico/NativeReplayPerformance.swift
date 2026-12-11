import Foundation

#if ANECTICO_REPLAY_PROFILE
import Darwin
import os
#endif

final class NativeReplayPerformance {
    #if ANECTICO_REPLAY_PROFILE
    private var totals: [String: Double] = [:]
    private let totalsLock = NSLock()
    private let log = OSLog(subsystem: "com.anectico.native-replay", category: .pointsOfInterest)
    static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    func counters() -> [String: Double] {
        totalsLock.lock(); defer { totalsLock.unlock() }
        return totals
    }
    #endif
    @inline(__always)
    func measure<T>(_ phase: StaticString, _ body: () throws -> T) rethrows -> T {
        #if ANECTICO_REPLAY_PROFILE
        let start = Self.cpu(), id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: phase, signpostID: id)
        defer {
            os_signpost(.end, log: log, name: phase, signpostID: id)
            let delta = Self.cpu() - start
            totalsLock.lock(); totals[phase.description, default: 0] += delta; totalsLock.unlock()
        }
        #endif
        return try body()
    }
}
