import XCTest
@testable import Diskey
import DiskeyCore

@MainActor
final class SessionTests: XCTestCase {
    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }

    func testRevisitsShareActiveAndCompletedScan() async {
        var calls = 0
        var finish: CheckedContinuation<Int, Error>?
        let model = RetainedScan<String, Int>(coordinator: ScanCoordinator()) { _, _ in
            calls += 1
            return try await withCheckedThrowingContinuation { finish = $0 }
        }
        model.ensure("home")
        await eventually { finish != nil }
        for _ in 0..<10 { model.ensure("home") }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(model.scanning)
        finish?.resume(returning: 42)
        await eventually { !model.scanning }
        for _ in 0..<10 { model.ensure("home") }
        XCTAssertEqual(model.value, 42)
        XCTAssertNotNil(model.scannedAt)
        XCTAssertEqual(calls, 1)
    }

    func testFailedRefreshKeepsSnapshotAndChangedScopeDoesNot() async {
        var fail = false
        let model = RetainedScan<String, String>(coordinator: ScanCoordinator()) { scope, _ in
            if fail { throw CocoaError(.fileReadNoPermission) }
            return scope
        }
        model.ensure("first")
        await eventually { !model.scanning }
        let date = model.scannedAt
        fail = true
        model.refresh("first")
        XCTAssertEqual(model.value, "first")
        await eventually { !model.scanning }
        XCTAssertEqual(model.value, "first")
        XCTAssertEqual(model.scannedAt, date)
        XCTAssertTrue(model.stale)
        XCTAssertNotNil(model.error)
        model.ensure("other")
        XCTAssertNil(model.value)
        await eventually { !model.scanning }
    }

    func testCancellationRejectsLateResultAndDoesNotRestartOnRevisit() async {
        var finish: CheckedContinuation<Int, Error>?
        var calls = 0
        let model = RetainedScan<String, Int>(coordinator: ScanCoordinator()) { _, _ in
            calls += 1
            return try await withCheckedThrowingContinuation { finish = $0 }
        }
        model.ensure("home")
        await eventually { finish != nil }
        model.cancel()
        model.ensure("home")
        finish?.resume(returning: 9)
        await Task.yield()
        XCTAssertNil(model.value)
        XCTAssertTrue(model.cancelled)
        XCTAssertFalse(model.scanning)
        XCTAssertEqual(calls, 1)
    }

    func testCoordinatorSerializesJobsAndSkipsCancelledWaiter() async {
        let coordinator = ScanCoordinator()
        var finish: CheckedContinuation<Int, Error>?
        var secondCalls = 0
        let first = RetainedScan<Int, Int>(coordinator: coordinator) { _, _ in
            try await withCheckedThrowingContinuation { finish = $0 }
        }
        let second = RetainedScan<Int, Int>(coordinator: coordinator) { _, _ in secondCalls += 1; return 2 }
        let third = RetainedScan<Int, Int>(coordinator: coordinator) { _, _ in 3 }
        first.ensure(1)
        await eventually { finish != nil }
        second.ensure(2)
        third.ensure(3)
        await Task.yield()
        XCTAssertEqual(secondCalls, 0)
        XCTAssertNil(third.value)
        second.cancel()
        finish?.resume(returning: 1)
        await eventually { third.value == 3 }
        XCTAssertEqual(secondCalls, 0)
    }

    func testInvalidationCancelsOldGeneration() async {
        var finish: CheckedContinuation<Int, Error>?
        let model = RetainedScan<Int, Int>(coordinator: ScanCoordinator()) { _, _ in
            try await withCheckedThrowingContinuation { finish = $0 }
        }
        model.ensure(1)
        await eventually { finish != nil }
        model.invalidate(discard: true)
        finish?.resume(returning: 1)
        await Task.yield()
        XCTAssertNil(model.value)
        XCTAssertTrue(model.stale)
    }

    func testSearchUsesProviderWithoutDiskScanAndRejectsOldCallbacks() async {
        let service = FakeSearch()
        var scans = 0
        let model = FileSearchModel(coordinator: ScanCoordinator(), service: service, scan: { _, _ in
            scans += 1
            return MacIndex()
        })
        XCTAssertEqual(scans, 0)
        XCTAssertTrue(service.queries.isEmpty)
        model.text = "first"
        model.submit()
        await eventually { service.queries.count == 1 }
        model.text = "second"
        model.submit()
        await eventually { service.queries.count == 2 }
        let latest = SearchResult(url: URL(fileURLWithPath: "/tmp/second"), bytes: nil, isFolder: false)
        service.receivers[1](.success(SearchBatch(items: [latest], total: 1, gathering: false)))
        service.receivers[0](.success(SearchBatch(items: [], total: 0, gathering: false)))
        XCTAssertEqual(model.items, [latest])
        XCTAssertEqual(scans, 0)
        XCTAssertNil(model.review)
        model.shutdown()
        service.receivers[1](.success(SearchBatch(items: [], total: 0, gathering: false)))
        XCTAssertEqual(model.items, [latest])
    }

    func testDeepSearchReusesScopeAndInvalidatesRemovedEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.txt")
        try Data([1, 2]).write(to: file)
        var scans = 0
        let model = FileSearchModel(coordinator: ScanCoordinator(), service: FakeSearch(), scan: { scope, _ in
            scans += 1
            var index = MacIndex(root: scope, home: root)
            try index.scan { _, _ in }
            return index
        })
        model.text = "fixture"
        model.useFolder(root)
        await eventually { model.items.count == 1 }
        model.useFolder(root)
        await eventually { !model.searching }
        XCTAssertEqual(scans, 1)
        model.invalidate(paths: [root.path + "-outside/file"])
        XCTAssertEqual(model.items.count, 1)
        XCTAssertFalse(model.deep.stale)
        try FileManager.default.removeItem(at: file)
        model.invalidate(paths: [file.path])
        XCTAssertTrue(model.items.isEmpty)
        model.submit()
        await eventually { !model.searching }
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.deep.stale)
        model.shutdown()
    }
}

@MainActor
private final class FakeSearch: FileSearching {
    var queries: [String] = []
    var receivers: [(Result<SearchBatch, Error>) -> Void] = []
    func start(_ text: String, limit: Int, receive: @escaping (Result<SearchBatch, Error>) -> Void) {
        queries.append(text)
        receivers.append(receive)
    }
    func stop() {}
}
