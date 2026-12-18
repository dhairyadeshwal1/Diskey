import DiskeyCore
import Foundation

enum SavedResults {
    static let key = "keepScanResults"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    static func clear() { SnapshotStore.standard().removeAll() }
}

struct SavedApplications: Codable {
    let apps: [EngineApplication]
    let issues: [String]
}

// Writes snapshots off the main thread. Only the newest request for each name is written.
final class SnapshotSaver: @unchecked Sendable {
    private let store: SnapshotStore
    private let enabled: @Sendable () -> Bool
    private let queue = DispatchQueue(label: "Diskey.snapshots", qos: .utility)
    private let lock = NSLock()
    private var tickets: [String: Int] = [:]

    init(store: SnapshotStore, enabled: @escaping @Sendable () -> Bool) {
        self.store = store
        self.enabled = enabled
    }

    func save(_ name: String, header: SnapshotHeader, payload: @escaping @Sendable () throws -> Data) {
        let ticket = next(name)
        queue.async { [self] in
            guard enabled(), current(name) == ticket else { return }
            do { try store.save(try payload(), header: header, as: name) }
            catch { store.remove(name) }
        }
    }

    func remove(_ name: String) {
        let ticket = next(name)
        queue.async { [self] in
            if current(name) == ticket { store.remove(name) }
        }
    }

    func removeAll() {
        lock.lock()
        for name in tickets.keys { tickets[name, default: 0] += 1 }
        lock.unlock()
        queue.async { [self] in store.removeAll() }
    }

    func finish() { queue.sync {} }

    private func next(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        tickets[name, default: 0] += 1
        return tickets[name, default: 0]
    }

    private func current(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return tickets[name, default: 0]
    }
}
