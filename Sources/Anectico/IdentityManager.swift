import Foundation

final class IdentityManager {
    static let anonKey = "anectico_anon_id"

    private let store: KeyValueStore
    private let newId: () -> String
    private let lock = NSLock()

    private var anonId: String
    private var distinctId: String
    private var groups: [(String, String)] = []

    init(store: KeyValueStore, newId: @escaping () -> String = Ids.uuid) {
        self.store = store
        self.newId = newId
        let loaded = IdentityManager.loadOrCreateAnonId(store: store, newId: newId)
        anonId = loaded
        distinctId = loaded
    }

    func getDistinctId() -> String {
        lock.lock()
        defer { lock.unlock() }
        return distinctId
    }

    func getAnonId() -> String {
        lock.lock()
        defer { lock.unlock() }
        return anonId
    }

    func identify(_ distinctId: String) {
        guard !distinctId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if !distinctId.utf8.elementsEqual(self.distinctId.utf8) { groups.removeAll() }
        self.distinctId = distinctId
    }

    func group(_ groupType: String, _ groupKey: String) {
        guard !groupType.isEmpty, !groupKey.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if let index = groups.firstIndex(where: { $0.0 == groupType }) {
            groups[index] = (groupType, groupKey)
        } else {
            groups.append((groupType, groupKey))
        }
    }

    func getGroups() -> [(String, String)] {
        lock.lock()
        defer { lock.unlock() }
        return groups
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        let fresh = newId()
        store.putString(IdentityManager.anonKey, fresh)
        anonId = fresh
        distinctId = fresh
        groups.removeAll()
    }

    private static func loadOrCreateAnonId(store: KeyValueStore, newId: () -> String) -> String {
        if let existing = store.getString(anonKey), !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return existing
        }
        let id = newId()
        store.putString(anonKey, id)
        return id
    }
}
