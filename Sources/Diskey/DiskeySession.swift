import AppKit
import Combine
import Darwin
import DiskeyCore

enum Tool {
    case search, cleanup, applications, duplicates, leftovers, projects, largeItems
}

@MainActor
final class DiskeySession: ObservableObject {
    let coordinator: ScanCoordinator
    let search: FileSearchModel
    let storage: StorageReviewModel
    let cleanup: EngineReviewModel
    let explorer: ScanModel
    let applications: ApplicationsModel
    let duplicates: DuplicatesModel
    let leftovers: LeftoversModel
    let projects: ProjectsModel
    let largeItems: LargeItemsModel
    private let monitor: any ChangeMonitoring
    private let store: SnapshotStore?
    private let saver: SnapshotSaver?
    private var observers: [NSObjectProtocol] = []
    private var accessState: [Bool] = []
    private var resumePoint: UInt64 = 0
    private var restoring: Task<Void, Never>?

    convenience init() {
        let coordinator = ScanCoordinator()
        self.init(coordinator: coordinator, search: FileSearchModel(coordinator: coordinator),
                  storage: StorageReviewModel(coordinator: coordinator), cleanup: EngineReviewModel(coordinator: coordinator),
                  explorer: ScanModel(coordinator: coordinator), applications: ApplicationsModel(coordinator: coordinator),
                  duplicates: DuplicatesModel(coordinator: coordinator),
                  monitor: FileEventMonitor(), store: .standard(), keepsResults: { SavedResults.enabled })
    }

    init(coordinator: ScanCoordinator, search: FileSearchModel, storage: StorageReviewModel, cleanup: EngineReviewModel,
         explorer: ScanModel, applications: ApplicationsModel, duplicates: DuplicatesModel? = nil, leftovers: LeftoversModel? = nil, monitor: any ChangeMonitoring, store: SnapshotStore?,
         keepsResults: @escaping @Sendable () -> Bool = { true }) {
        self.coordinator = coordinator
        self.search = search
        self.storage = storage
        self.cleanup = cleanup
        self.explorer = explorer
        self.applications = applications
        self.duplicates = duplicates ?? DuplicatesModel(coordinator: coordinator)
        self.leftovers = leftovers ?? LeftoversModel(coordinator: coordinator)
        projects = ProjectsModel(coordinator: coordinator)
        largeItems = LargeItemsModel(coordinator: coordinator)
        self.monitor = monitor
        self.store = store
        saver = store.map { SnapshotSaver(store: $0, enabled: keepsResults) }
        self.duplicates.didMutate = { [weak self] in self?.filesChanged($0, from: .duplicates) }
        projects.didMutate = { [weak self] in self?.filesChanged($0, from: .projects) }
        largeItems.didMutate = { [weak self] in self?.filesChanged($0, from: .largeItems) }
        self.leftovers.didMutate = { [weak self] in self?.filesChanged($0, from: .leftovers) }
        applications.didMutate = { [weak self] in self?.filesChanged($0, from: .applications) }
        search.didMutate = { [weak self] in self?.filesChanged($0, from: .search) }
        cleanup.didMutate = { [weak self] in self?.filesChanged($0, from: .cleanup) }
        explorer.currentEventID = { [weak self] in self?.eventID() ?? 0 }
        search.currentEventID = { [weak self] in self?.eventID() ?? 0 }
        explorer.scopeChanged = { [weak self] in self?.rewatch() }
        search.scopeChanged = { [weak self] in self?.rewatch() }
        keepResults()
        accessState = accessFingerprint()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.environmentChanged() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let current = self.accessFingerprint()
                if current != self.accessState {
                    self.accessState = current
                    self.environmentChanged()
                }
            }
        })
        if let store, keepsResults() {
            // The explorer tree and folder index can be large, so they load when their tool is first used.
            explorer.restoreSaved = { [weak self] in self?.restoreExplorer(from: store) }
            search.restoreSaved = { [weak self] folder, done in
                guard let self else { done(); return }
                self.restoreSearch(folder, from: store, then: done)
            }
            restoring = Task { [weak self] in
                let saved = await Task.detached(priority: .userInitiated) { SavedSession(store) }.value
                guard let self, !Task.isCancelled else { return }
                self.restore(saved)
            }
        }
    }

    // An empty list means the change is unknown, so every tool starts over. Otherwise the tool that
    // made the change resets itself and the others only react when the paths touch what they show.
    func filesChanged(_ paths: [String], from source: Tool? = nil) {
        // Any change can create or break a duplicate group, so its results always start over.
        duplicates.invalidate()
        if source != .leftovers { leftovers.filesChanged(paths) }
        guard !paths.isEmpty else {
            applications.invalidate()
            storage.invalidate(discard: true)
            explorer.invalidateResults()
            cleanup.invalidate(clear: true)
            search.invalidate(paths: [])
            saver?.removeAll()
            return
        }
        if source == .applications { applications.invalidate() } else { applications.filesChanged(paths) }
        if source == .cleanup { cleanup.invalidate(clear: true) } else { cleanup.filesChanged(paths) }
        if storage.isAffected(by: paths) {
            storage.refreshOnReturn()
            saver?.remove("storage")
        }
        explorer.record(mutations: paths)
        search.invalidate(paths: paths)
    }

    func finishSaving() { saver?.finish() }

    func scanEverything() {
        if !storage.scanning { storage.refresh(storage.includeOtherStorage) }
        cleanup.rescan()
        applications.ensure()
        leftovers.ensure()
    }

    private func environmentChanged() {
        applications.invalidate()
        leftovers.invalidate()
        duplicates.invalidate()
        storage.invalidate(discard: true)
        explorer.invalidateResults()
        cleanup.stop()
        cleanup.invalidate(clear: true)
        search.invalidate(paths: [])
        saver?.removeAll()
        if !search.direct { search.submit() }
    }

    private func keepResults() {
        explorer.didStore = { [weak self] scope, tree, date in
            guard let self else { return }
            self.saver?.save("explorer", header: self.header(scope.path, date, self.explorer.ledger.watermark)) { try tree.snapshot() }
        }
        search.deep.didStore = { [weak self] scope, index, date in
            guard let self else { return }
            self.saver?.save("search", header: self.header(scope.path, date, self.search.ledger.watermark)) { try index.snapshot() }
        }
        storage.didStore = { [weak self] includeOtherStorage, report, date in
            guard let data = try? JSONEncoder().encode(report) else { return }
            self?.saver?.save("storage", header: SnapshotHeader(scope: includeOtherStorage ? "all" : "default", scannedAt: date)) { data }
        }
        cleanup.didStore = { [weak self] report, date in
            guard let report, let date, let data = try? JSONEncoder().encode(report) else { self?.saver?.remove("cleanup"); return }
            self?.saver?.save("cleanup", header: SnapshotHeader(scope: "", scannedAt: date)) { data }
        }
        applications.didStore = { [weak self] apps, issues in
            guard let data = try? JSONEncoder().encode(SavedApplications(apps: apps, issues: issues)) else { return }
            self?.saver?.save("applications", header: SnapshotHeader(scope: "", scannedAt: Date())) { data }
        }
    }

    private func header(_ scope: String, _ date: Date, _ eventID: UInt64?) -> SnapshotHeader {
        SnapshotHeader(scope: scope, scannedAt: date, eventID: eventID, volume: monitor.historyID(for: scope))
    }

    private func restore(_ saved: SavedSession) {
        if let (header, report) = saved.storage {
            storage.restore(report, includeOtherStorage: header.scope == "all", scannedAt: header.scannedAt)
        }
        if let (header, report) = saved.cleanup { cleanup.restore(report, scannedAt: header.scannedAt) }
        if let list = saved.applications { applications.restore(apps: list.apps, issues: list.issues) }
    }

    private func restoreExplorer(from store: SnapshotStore) {
        Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) {
                SavedSession.read("explorer", from: store) { try ScanItem(snapshot: $0) }
            }.value
            guard let self, let (header, tree) = saved,
                  self.explorer.restore(tree, scope: URL(fileURLWithPath: header.scope), scannedAt: header.scannedAt,
                                        eventID: header.eventID, trusted: self.replayable(header)) else { return }
            self.rewatch()
            self.explorer.resume()
        }
    }

    private func restoreSearch(_ folder: URL, from store: SnapshotStore, then done: @escaping () -> Void) {
        Task { [weak self] in
            let saved = await Task.detached(priority: .userInitiated) { () -> (SnapshotHeader, MacIndex)? in
                guard store.header("search")?.scope == folder.path else { return nil }
                return SavedSession.read("search", from: store) { try MacIndex(snapshot: $0) }
            }.value
            if let self, let (header, index) = saved,
               self.search.restore(index, scope: folder, scannedAt: header.scannedAt, eventID: header.eventID, trusted: self.replayable(header)) {
                self.rewatch()
            }
            done()
        }
    }

    private func replayable(_ header: SnapshotHeader) -> Bool {
        header.volume != nil && header.volume == monitor.historyID(for: header.scope)
    }

    private func eventID() -> UInt64 {
        let id = monitor.currentEventID
        if resumePoint == 0 { resumePoint = id }
        return id
    }

    private func rewatch() {
        let paths = [explorer.scope?.path, search.deep.scope?.path].compactMap { $0 }.map(PathScope.canonical)
        let replay = [explorer.awaitingHistory ? explorer.ledger.watermark : nil,
                      search.awaitingHistory ? search.ledger.watermark : nil].compactMap { $0 }.min()
        let started = monitor.watch(paths, since: replay ?? (resumePoint > 0 ? resumePoint : nil)) { [weak self] in self?.received($0) }
        if !started {
            explorer.historyUnreliable()
            search.historyUnreliable()
        }
    }

    private func received(_ batch: ChangeBatch) {
        switch batch {
        case .changes(let changes):
            resumePoint = max(resumePoint, changes.map(\.id).max() ?? 0)
            // Diskey's own snapshot writes would otherwise mark a home-wide scan as changed.
            let own = store?.directory.path
            let relevant = changes.filter { change in own.map { !PathScope.contains($0, change.path) } ?? true }
            explorer.record(relevant)
            search.record(relevant)
        case .historyDone:
            explorer.historyDone()
            search.historyDone()
        case .unreliable:
            explorer.historyUnreliable()
            search.historyUnreliable()
        }
    }

    private func accessFingerprint() -> [Bool] {
        ["Library", "Library/Mail", "Library/Safari", "Library/Containers"].map {
            access(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0).path, R_OK) == 0
        }
    }

    func shutdown() {
        restoring?.cancel()
        monitor.stop()
        search.shutdown()
        storage.cancel()
        explorer.cancel()
        cleanup.stop()
        applications.stop()
        leftovers.stop()
        projects.shutdown()
        largeItems.shutdown()
        duplicates.shutdown()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers = []
    }
}

private struct SavedSession: @unchecked Sendable {
    var storage: (SnapshotHeader, EngineStorageReport)?
    var cleanup: (SnapshotHeader, EngineReport)?
    var applications: SavedApplications?

    init(_ store: SnapshotStore) {
        storage = Self.read("storage", from: store) { try JSONDecoder().decode(EngineStorageReport.self, from: $0) }
        cleanup = Self.read("cleanup", from: store) { try JSONDecoder().decode(EngineReport.self, from: $0) }
        applications = Self.read("applications", from: store) { try JSONDecoder().decode(SavedApplications.self, from: $0) }?.1
    }

    static func read<Value>(_ name: String, from store: SnapshotStore, decode: (Data) throws -> Value) -> (SnapshotHeader, Value)? {
        guard let file = store.load(name) else { return nil }
        guard let value = try? decode(file.payload) else { store.remove(name); return nil }
        return (file.header, value)
    }
}
