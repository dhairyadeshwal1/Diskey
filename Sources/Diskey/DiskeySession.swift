import AppKit
import Combine
import Darwin

@MainActor
final class DiskeySession: ObservableObject {
    let coordinator: ScanCoordinator
    let search: FileSearchModel
    let storage: StorageReviewModel
    let cleanup: EngineReviewModel
    let explorer: ScanModel
    let applications: ApplicationsModel
    let duplicates: DuplicatesModel
    private var observers: [NSObjectProtocol] = []
    private var accessState: [Bool] = []

    init() {
        let coordinator = ScanCoordinator()
        self.coordinator = coordinator
        search = FileSearchModel(coordinator: coordinator)
        storage = StorageReviewModel(coordinator: coordinator)
        cleanup = EngineReviewModel(coordinator: coordinator)
        explorer = ScanModel(coordinator: coordinator)
        applications = ApplicationsModel(coordinator: coordinator)
        duplicates = DuplicatesModel(coordinator: coordinator)
        duplicates.didMutate = { [weak self] in self?.filesChanged($0) }
        applications.didMutate = { [weak self] in self?.filesChanged($0) }
        search.didMutate = { [weak self] in self?.filesChanged($0) }
        cleanup.didMutate = { [weak self] in self?.filesChanged($0) }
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
    }

    func filesChanged(_ paths: [String]) {
        applications.invalidate()
        duplicates.invalidate()
        storage.invalidate(discard: true)
        explorer.invalidateResults()
        // Full report invalidation avoids retaining affected ancestor totals or selections.
        cleanup.invalidate(clear: true)
        search.invalidate(paths: paths)
    }

    private func environmentChanged() {
        applications.invalidate()
        duplicates.invalidate()
        storage.invalidate(discard: true)
        explorer.invalidateResults()
        cleanup.stop()
        cleanup.invalidate(clear: true)
        search.invalidate(paths: [])
        if !search.direct { search.submit() }
    }

    private func accessFingerprint() -> [Bool] {
        ["Library", "Library/Mail", "Library/Safari", "Library/Containers"].map {
            access(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0).path, R_OK) == 0
        }
    }

    func shutdown() {
        search.shutdown()
        storage.cancel()
        explorer.cancel()
        cleanup.stop()
        applications.stop()
        duplicates.shutdown()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers = []
    }
}
