import Foundation

struct SessionState {
    let id: String
    let startMs: Int64
    let lastMs: Int64
}

struct SessionDecision {
    let state: SessionState
    let rotated: Bool
}

func decideSession(
    stored: SessionState?,
    nowMs: Int64,
    idleMs: Int64,
    maxMs: Int64,
    newId: () -> String
) -> SessionDecision {
    guard let stored, stored.startMs >= 0, stored.lastMs >= stored.startMs,
        nowMs >= stored.lastMs, nowMs - stored.lastMs < idleMs, nowMs - stored.startMs < maxMs
    else {
        return SessionDecision(state: SessionState(id: newId(), startMs: nowMs, lastMs: nowMs), rotated: true)
    }
    return SessionDecision(
        state: SessionState(id: stored.id, startMs: stored.startMs, lastMs: nowMs),
        rotated: false
    )
}

final class SessionManager {
    static let idKey = "anectico_session_id"
    static let startKey = "anectico_session_start"
    static let lastKey = "anectico_session_last"
    static let idleMs: Int64 = 30 * 60 * 1000
    static let maxMs: Int64 = 24 * 60 * 60 * 1000

    private let store: KeyValueStore
    private let idleMs: Int64
    private let maxMs: Int64
    private let newId: () -> String
    private let now: () -> Int64
    private let lock = NSLock()
    private var current: SessionState?

    init(
        store: KeyValueStore,
        idleMs: Int64 = SessionManager.idleMs,
        maxMs: Int64 = SessionManager.maxMs,
        newId: @escaping () -> String = Ids.uuid,
        now: @escaping () -> Int64 = nowMillis
    ) {
        self.store = store
        self.idleMs = idleMs
        self.maxMs = maxMs
        self.newId = newId
        self.now = now
        current = read()
    }

    func getSessionId() -> String {
        lock.lock()
        defer { lock.unlock() }
        let decision = decideSession(stored: current, nowMs: now(), idleMs: idleMs, maxMs: maxMs, newId: newId)
        write(decision.state)
        return decision.state.id
    }

    func peekSessionId() -> String {
        lock.lock()
        defer { lock.unlock() }
        let decision = decideSession(stored: current, nowMs: now(), idleMs: idleMs, maxMs: maxMs, newId: newId)
        if decision.rotated {
            write(decision.state)
        }
        return decision.state.id
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        current = nil
        store.remove(SessionManager.idKey)
        store.remove(SessionManager.startKey)
        store.remove(SessionManager.lastKey)
    }

    private func read() -> SessionState? {
        guard let id = store.getString(SessionManager.idKey), !id.isEmpty,
            let start = store.getString(SessionManager.startKey).flatMap(Int64.init), start != 0,
            let last = store.getString(SessionManager.lastKey).flatMap(Int64.init), last != 0
        else {
            return nil
        }
        return SessionState(id: id, startMs: start, lastMs: last)
    }

    private func write(_ state: SessionState) {
        current = state
        store.putString(SessionManager.idKey, state.id)
        store.putString(SessionManager.startKey, String(state.startMs))
        store.putString(SessionManager.lastKey, String(state.lastMs))
    }
}
