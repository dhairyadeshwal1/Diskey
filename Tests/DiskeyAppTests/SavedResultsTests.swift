import XCTest
import DiskeyCore
@testable import Diskey

@MainActor
final class SavedResultsTests: XCTestCase {
    private let files = FileManager.default

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }

    private func fixture() throws -> URL {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data(count: 10).write(to: root.appendingPathComponent("Folder/a.bin"))
        return root
    }

    private func storageReport() throws -> EngineStorageReport {
        try JSONDecoder().decode(EngineStorageReport.self, from: Data("""
        {"schemaVersion":1,"readOnly":true,"caches":[],"storageDetails":[],"findings":[],"issues":[],"omittedIssueCount":0,"visitedEntries":0,"cancelled":false,"budgetExhausted":false,"sizingNote":"fixture"}
        """.utf8))
    }

    private final class Counts { var explorer = 0, updates = 0, storage = 0, deep = 0 }

    private func session(store: SnapshotStore?, monitor: FakeMonitor, counts: Counts, engine: CountingEngine? = nil) throws -> DiskeySession {
        let engine = engine ?? CountingEngine()
        let coordinator = ScanCoordinator()
        let report = try storageReport()
        return DiskeySession(
            coordinator: coordinator,
            search: FileSearchModel(coordinator: coordinator, service: QuietSearch(), scan: { scope, _ in
                counts.deep += 1
                var index = MacIndex(root: scope, home: scope)
                try index.scan { _, _ in }
                return index
            }),
            storage: StorageReviewModel(coordinator: coordinator, scanOperation: { _, _ in counts.storage += 1; return report }),
            cleanup: EngineReviewModel(coordinator: coordinator, makeClient: { _ in engine }),
            explorer: ScanModel(coordinator: coordinator, scanOperation: { root, _ in
                counts.explorer += 1
                return try FolderScanner().scan(root)
            }, updateOperation: { tree, changes, _ in
                counts.updates += 1
                return try FolderScanner().update(tree, changes: changes)
            }),
            applications: ApplicationsModel(coordinator: coordinator, makeClient: { QuietUninstaller() }),
            monitor: monitor, store: store)
    }

    func testLedgerIgnoresAbsorbedEventsAndKeepsLaterOnes() {
        var ledger = ChangeLedger(watermark: 10)
        XCTAssertFalse(ledger.record(FileChange(path: "/scope/old", id: 10, recursive: false), scope: "/scope"))
        XCTAssertFalse(ledger.record(FileChange(path: "/other/new", id: 11, recursive: false), scope: "/scope"))
        XCTAssertTrue(ledger.record(FileChange(path: "/scope/a/", id: 12, recursive: false), scope: "/scope"))
        XCTAssertTrue(ledger.record(FileChange(path: "/", id: 13, recursive: true), scope: "/scope"))
        XCTAssertEqual(Set(ledger.changes), [ScanChange(path: "/scope/a", recursive: false), ScanChange(path: "/scope", recursive: true)])
        let checkpoint = ledger.checkpoint
        ledger.mark("/scope/b", recursive: true, scope: "/scope")
        ledger.settle(through: checkpoint, watermark: ledger.delivered)
        XCTAssertEqual(ledger.changes, [ScanChange(path: "/scope/b", recursive: true)])
        XCTAssertEqual(ledger.watermark, 13)
        ledger.settle(through: ledger.checkpoint, watermark: nil)
        XCTAssertTrue(ledger.isEmpty)
    }

    func testExplorerReopensFromDiskAndRescansOnlyChangedFolders() async throws {
        let root = try fixture()
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root); try? files.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)
        let counts = Counts()
        let monitor = FakeMonitor()

        let first = try session(store: store, monitor: monitor, counts: counts)
        first.explorer.startScan(root)
        await eventually { first.explorer.value != nil && !first.explorer.scanning }
        await eventually { monitor.watched == [PathScope.canonical(root.path)] }
        first.finishSaving()
        first.shutdown()
        XCTAssertEqual(try XCTUnwrap(store.load("explorer")).header.eventID, 100)

        try Data(count: 90).write(to: root.appendingPathComponent("Folder/b.bin"))
        let reopened = FakeMonitor()
        reopened.currentEventID = 200
        let second = try session(store: store, monitor: reopened, counts: counts)
        XCTAssertNil(second.explorer.value)
        second.explorer.resume()
        await eventually { second.explorer.value != nil }
        XCTAssertEqual(second.explorer.value?.bytes, 10)
        XCTAssertEqual(reopened.since, 100)
        XCTAssertFalse(second.explorer.scanning)
        reopened.receive?(.changes([
            FileChange(path: root.appendingPathComponent("Folder").path, id: 150, recursive: false),
            FileChange(path: directory.path, id: 151, recursive: false)
        ]))
        reopened.receive?(.historyDone)
        await eventually { second.explorer.value?.bytes == 100 && !second.explorer.scanning }
        XCTAssertEqual(counts.explorer, 1)
        XCTAssertEqual(counts.updates, 1)
        XCTAssertFalse(second.explorer.stale)
        second.explorer.resume()
        XCTAssertFalse(second.explorer.scanning)
        second.finishSaving()
        XCTAssertEqual(try XCTUnwrap(store.load("explorer")).header.eventID, 150)
        second.shutdown()
    }

    func testExplorerRescansFullyWhenEventHistoryCannotBeTrusted() async throws {
        let root = try fixture()
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root); try? files.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)
        let counts = Counts()
        let first = try session(store: store, monitor: FakeMonitor(), counts: counts)
        first.explorer.startScan(root)
        await eventually { first.explorer.value != nil && !first.explorer.scanning }
        first.finishSaving()
        first.shutdown()

        let replaced = FakeMonitor()
        replaced.history = "another-volume"
        let second = try session(store: store, monitor: replaced, counts: counts)
        second.explorer.resume()
        await eventually { second.explorer.value != nil }
        XCTAssertEqual(second.explorer.value?.bytes, 10)
        await eventually { counts.explorer == 2 && !second.explorer.scanning }
        XCTAssertFalse(second.explorer.stale)
        XCTAssertEqual(counts.updates, 0)
        second.shutdown()
    }

    func testChangesElsewhereLeaveOtherToolsAloneAndAffectedOnesRefreshOnReturn() async throws {
        let root = try fixture()
        defer { try? files.removeItem(at: root) }
        let counts = Counts()
        let engine = CountingEngine()
        let session = try session(store: nil, monitor: FakeMonitor(), counts: counts, engine: engine)
        session.storage.ensure(false)
        session.cleanup.ensure()
        session.explorer.startScan(root)
        await eventually { session.storage.report != nil && session.cleanup.report != nil && session.explorer.value != nil && !session.explorer.scanning }

        try files.removeItem(at: root.appendingPathComponent("Folder/a.bin"))
        session.filesChanged([root.appendingPathComponent("Folder/a.bin").path])
        XCTAssertFalse(session.storage.stale)
        XCTAssertFalse(session.cleanup.stale)
        session.storage.ensure(false)
        session.cleanup.ensure()
        XCTAssertEqual(counts.storage, 1)
        XCTAssertEqual(engine.starts + engine.rescans, 1)
        session.explorer.resume()
        await eventually { session.explorer.value?.bytes == 0 && !session.explorer.scanning }
        XCTAssertEqual(counts.explorer, 1)
        XCTAssertEqual(counts.updates, 1)

        let cache = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/diskey-fixture").path
        session.filesChanged([cache])
        XCTAssertNotNil(session.storage.report)
        XCTAssertTrue(session.storage.stale)
        XCTAssertNotNil(session.cleanup.report)
        XCTAssertTrue(session.cleanup.stale)
        session.cleanup.prepare()
        XCTAssertNil(session.cleanup.plan)
        session.storage.ensure(false)
        session.cleanup.ensure()
        await eventually { counts.storage == 2 && !session.storage.stale && engine.rescans == 1 && !session.cleanup.stale }
        session.explorer.resume()
        XCTAssertFalse(session.explorer.scanning)
        session.shutdown()
    }

    func testSavedEngineResultsAreShownButNeverActionable() async throws {
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)
        let counts = Counts()
        let first = try session(store: store, monitor: FakeMonitor(), counts: counts)
        first.storage.ensure(false)
        first.cleanup.ensure()
        await eventually { first.storage.report != nil && first.cleanup.report != nil }
        first.finishSaving()
        first.shutdown()

        let engine = CountingEngine()
        let second = try session(store: store, monitor: FakeMonitor(), counts: counts, engine: engine)
        await eventually { second.storage.report != nil && second.cleanup.report != nil }
        XCTAssertEqual(counts.storage, 1)
        XCTAssertEqual(engine.starts, 0)
        XCTAssertTrue(second.storage.stale)
        XCTAssertTrue(second.cleanup.stale)
        second.cleanup.selected = ["/fixture/cache"]
        second.cleanup.prepare()
        second.cleanup.quarantine()
        XCTAssertNil(second.cleanup.plan)
        XCTAssertEqual(engine.commands, 0)
        second.storage.ensure(false)
        second.cleanup.ensure()
        XCTAssertNotNil(second.storage.report)
        await eventually { counts.storage == 2 && engine.starts == 1 && !second.cleanup.stale && !second.storage.stale }
        second.shutdown()

        second.filesChanged([])
        second.finishSaving()
        XCTAssertNil(store.load("storage"))
        XCTAssertNil(store.load("cleanup"))
    }

    func testSavedFolderIndexIsReusedAndRescannedOnlyAfterChanges() async throws {
        let root = try fixture()
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root); try? files.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)
        let counts = Counts()
        let first = try session(store: store, monitor: FakeMonitor(), counts: counts)
        first.search.text = "a.bin"
        first.search.useFolder(root)
        await eventually { first.search.items.count == 1 }
        first.finishSaving()
        first.shutdown()

        let quiet = FakeMonitor()
        let second = try session(store: store, monitor: quiet, counts: counts)
        second.search.text = "a.bin"
        second.search.useFolder(root)
        await eventually { second.search.deep.value != nil }
        quiet.receive?(.historyDone)
        await eventually { second.search.items.count == 1 }
        XCTAssertEqual(counts.deep, 1)
        XCTAssertFalse(second.search.deep.stale)
        second.shutdown()

        let busy = FakeMonitor()
        let third = try session(store: store, monitor: busy, counts: counts)
        third.search.useFolder(root)
        await eventually { third.search.deep.value != nil }
        XCTAssertEqual(counts.deep, 1)
        busy.receive?(.changes([FileChange(path: root.appendingPathComponent("Folder").path, id: 180, recursive: false)]))
        busy.receive?(.historyDone)
        await eventually { counts.deep == 2 && !third.search.deep.scanning }
        XCTAssertFalse(third.search.deep.stale)
        third.shutdown()
    }
}

@MainActor
private final class FakeMonitor: ChangeMonitoring {
    var currentEventID: UInt64 = 100
    var history: String? = "volume"
    var watched: [String] = []
    var since: UInt64?
    var receive: ((ChangeBatch) -> Void)?
    func historyID(for path: String) -> String? { history }
    func watch(_ paths: [String], since: UInt64?, receive: @escaping (ChangeBatch) -> Void) -> Bool {
        watched = paths
        self.since = since
        self.receive = receive
        return true
    }
    func stop() { receive = nil }
}

@MainActor
private final class QuietSearch: FileSearching {
    func start(_ text: String, limit: Int, receive: @escaping (Result<SearchBatch, Error>) -> Void) {}
    func stop() {}
}

@MainActor
private final class QuietUninstaller: UninstallServing {
    func startUninstaller() async throws -> EngineResponse { throw CocoaError(.featureUnsupported) }
    func send(_ command: EngineCommand) async throws -> EngineResponse { throw CocoaError(.featureUnsupported) }
    func stop() {}
}

@MainActor
private final class CountingEngine: EngineServing {
    var starts = 0
    var rescans = 0
    var commands = 0
    private let response = try! JSONDecoder().decode(EngineResponse.self, from: Data("""
    {"event":"report","report":{"candidates":[{"path":"/fixture/cache","kind":"recognized_cache","explanation":"fixture","consequences":"none","activity":"idle","risk":"rebuildable","measurement":{"logicalBytes":1,"allocatedBytes":1,"complete":true}}],"issues":[],"omittedIssueCount":0,"budgetExhausted":false,"cancelled":false,"sizingNote":"fixture"},"candidates":[]}
    """.utf8))
    func start() async throws -> EngineResponse { starts += 1; return response }
    func send(_ command: EngineCommand) async throws -> EngineResponse {
        commands += 1
        if case .rescan = command { rescans += 1 }
        return response
    }
    func stop() {}
}
