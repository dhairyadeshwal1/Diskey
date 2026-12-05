import XCTest
import DiskeyCore
@testable import Diskey

@MainActor
final class ApplicationsTests: XCTestCase {
    private func eventually(_ predicate: () -> Bool) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true")
    }
    private func loaded(_ client: FakeUninstaller) async -> ApplicationsModel {
        let model = ApplicationsModel(coordinator: ScanCoordinator(), makeClient: { client })
        model.ensure()
        await eventually { model.busy == nil && !model.apps.isEmpty }
        model.inspect("/Applications/Example.app")
        await eventually { model.busy == nil && model.report != nil }
        return model
    }
    func testRevisitsReuseInventoryAndInspectionAndSelectOnlyRecommendedFiles() async {
        let client = FakeUninstaller()
        let model = await loaded(client)
        XCTAssertEqual(model.selected, ["/Applications/Example.app", "/fixture/cache"])
        for _ in 0..<5 { model.dismissReview(); model.ensure(); model.inspect("/Applications/Example.app") }
        XCTAssertEqual(client.starts, 1)
        XCTAssertEqual(client.inspections, 1)
        XCTAssertTrue(model.canReview)
        model.stop()
    }
    func testLeavingDuringPreparationDiscardsLateConfirmation() async {
        let client = FakeUninstaller(); client.delayPlan = true
        let model = await loaded(client)
        model.prepare()
        await eventually { client.preparation != nil }
        model.dismissReview()
        client.preparation?.resume(returning: client.planResponse)
        await eventually { model.busy == nil }
        XCTAssertNil(model.plan)
        XCTAssertEqual(client.cancelledPlans, 1)
        model.stop()
    }
    func testInvalidationRejectsLateInspection() async {
        let client = FakeUninstaller()
        let model = await loaded(client)
        client.delayInspection = true
        model.inspect("/Applications/Example.app", refresh: true)
        await eventually { client.inspection != nil }
        model.invalidate()
        client.inspection?.resume(returning: client.reportResponse)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(model.report)
        XCTAssertTrue(model.stale)
        XCTAssertFalse(model.canReview)
        model.stop()
    }
    func testRemovalRequiresPlanAndInvalidatesOtherScansAfterMutation() async {
        let client = FakeUninstaller()
        let model = await loaded(client)
        var changes: [String] = []
        model.didMutate = { paths in changes += paths; model.invalidate() }
        model.uninstall()
        XCTAssertEqual(client.removals, 0)
        model.prepare()
        await eventually { model.plan != nil && model.busy == nil }
        model.uninstall()
        await eventually { model.receipt != nil && model.busy == nil }
        XCTAssertEqual(client.removals, 1)
        XCTAssertEqual(changes, ["/Applications/Example.app"])
        XCTAssertTrue(model.apps.isEmpty)
        XCTAssertNil(model.report)
        XCTAssertNil(model.plan)
        model.stop()
    }
    func testUninstallProtocolModelsDecodeSnakeCase() throws {
        let response = FakeUninstaller().reportResponse
        XCTAssertEqual(response.uninstallReport?.app.bundleId, "org.example.fixture")
        XCTAssertEqual(response.uninstallReport?.candidates[2].title, "App Data")
        XCTAssertEqual(response.uninstallReport?.scannedAt, 123)
    }
}

@MainActor
private final class FakeUninstaller: UninstallServing {
    var starts = 0
    var inspections = 0
    var cancelledPlans = 0
    var removals = 0
    var delayPlan = false
    var delayInspection = false
    var preparation: CheckedContinuation<EngineResponse, Error>?
    var inspection: CheckedContinuation<EngineResponse, Error>?
    private let app = #"{"path":"/Applications/Example.app","name":"Example","bundle_id":"org.example.fixture","protected":false}"#
    private var candidates: String { "[" + [candidate("/Applications/Example.app", "application", true), candidate("/fixture/cache", "cache", true), candidate("/fixture/data", "app_data", false)].joined(separator: ",") + "]" }
    private func candidate(_ path: String, _ category: String, _ recommended: Bool) -> String {
        """
        {"path":"\(path)","category":"\(category)","evidence":"fixture","consequences":"review","eligible":true,"recommended":\(recommended),"measurement":{"logical_bytes":1,"allocated_bytes":4096,"complete":true}}
        """
    }
    var reportResponse: EngineResponse { decode("""
        {"event":"application","uninstall_report":{"app":\(app),"candidates":\(candidates),"issues":[],"running":false,"scanned_at":123}}
        """) }
    var planResponse: EngineResponse { decode("""
        {"event":"plan","uninstall_candidates":\(candidates)}
        """) }
    func startUninstaller() async throws -> EngineResponse {
        starts += 1
        return decode("{\"event\":\"applications\",\"applications\":{\"apps\":[\(app)],\"issues\":[]}}")
    }
    func send(_ command: EngineCommand) async throws -> EngineResponse {
        switch command {
        case .inspectApp:
            inspections += 1
            if delayInspection { return try await withCheckedThrowingContinuation { inspection = $0 } }
            return reportResponse
        case .prepare:
            if delayPlan { return try await withCheckedThrowingContinuation { preparation = $0 } }
            return planResponse
        case .cancelPlan: cancelledPlans += 1
        case .uninstall:
            removals += 1
            return decode(#"{"event":"uninstalled","uninstall_receipt":{"records":[{"id":"diskey-fixture","batch":"fixture","app_name":"Example","original":"/Applications/Example.app","stored":"fixture","state":"removed","detail":"Recoverable","created_at":123}],"interrupted":false}}"#)
        default: break
        }
        return decode(#"{"event":"cancelled"}"#)
    }
    func stop() {}
    private func decode(_ text: String) -> EngineResponse {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(EngineResponse.self, from: Data(text.utf8))
    }
}
