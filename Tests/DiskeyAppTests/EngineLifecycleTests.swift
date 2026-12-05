import XCTest
import DiskeyCore
@testable import Diskey

@MainActor
final class EngineLifecycleTests: XCTestCase {
    private func eventually(_ predicate: () -> Bool) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true")
    }

    func testCleanupRevisitsKeepSessionAndFailedRefreshKeepsReport() async throws {
        let client = FakeEngine()
        let model = EngineReviewModel(coordinator: ScanCoordinator(), makeClient: { _ in client })
        model.ensure()
        await eventually { model.report != nil }
        let date = model.scannedAt
        for _ in 0..<10 { model.dismissReview(); model.ensure() }
        XCTAssertEqual(client.starts, 1)
        XCTAssertEqual(client.stops, 0)
        XCTAssertEqual(model.scannedAt, date)
        client.failRefresh = true
        model.rescan()
        await eventually { model.busy == nil }
        XCTAssertNotNil(model.report)
        XCTAssertTrue(model.stale)
        XCTAssertNotNil(model.error)
        model.stop()
    }

    func testLeavingDuringPreparationDiscardsLatePlan() async {
        let client = FakeEngine()
        let model = EngineReviewModel(coordinator: ScanCoordinator(), makeClient: { _ in client })
        model.ensure()
        await eventually { model.report != nil }
        model.prepare()
        await eventually { client.preparation != nil }
        model.dismissReview()
        client.preparation?.resume(returning: client.response)
        await eventually { client.cancelledPlans == 1 }
        XCTAssertNil(model.plan)
        XCTAssertEqual(client.starts, 1)
        model.stop()
    }

    func testStorageScopeChangesDoNotReuseIncompatibleReport() async throws {
        var scopes: [Bool] = []
        let decoder = JSONDecoder()
        let report = try decoder.decode(EngineStorageReport.self, from: Data("""
        {"schemaVersion":1,"readOnly":true,"caches":[],"storageDetails":[],"findings":[],"issues":[],"omittedIssueCount":0,"visitedEntries":0,"cancelled":false,"budgetExhausted":false,"sizingNote":"fixture"}
        """.utf8))
        let model = StorageReviewModel(coordinator: ScanCoordinator(), scanOperation: { scope, _ in scopes.append(scope); return report })
        model.ensure(false)
        await eventually { model.report != nil }
        model.ensure(false)
        XCTAssertEqual(scopes, [false])
        model.ensure(true)
        XCTAssertNil(model.report)
        await eventually { !model.scanning }
        XCTAssertEqual(scopes, [false, true])
        model.invalidate(discard: true)
        XCTAssertNil(model.report)
        XCTAssertTrue(model.stale)
    }
}

@MainActor
private final class FakeEngine: EngineServing {
    var starts = 0
    var stops = 0
    var cancelledPlans = 0
    var failRefresh = false
    var preparation: CheckedContinuation<EngineResponse, Error>?
    let response = try! JSONDecoder().decode(EngineResponse.self, from: Data("""
    {"event":"report","report":{"candidates":[],"issues":[],"omittedIssueCount":0,"budgetExhausted":false,"cancelled":false,"sizingNote":"fixture"},"candidates":[]}
    """.utf8))

    func start() async throws -> EngineResponse { starts += 1; return response }
    func send(_ command: EngineCommand) async throws -> EngineResponse {
        switch command {
        case .rescan where failRefresh: throw CocoaError(.fileReadUnknown)
        case .prepare: return try await withCheckedThrowingContinuation { preparation = $0 }
        case .cancelPlan: cancelledPlans += 1
        default: break
        }
        return response
    }
    func stop() { stops += 1 }
}
