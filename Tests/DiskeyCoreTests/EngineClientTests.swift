import DiskeyCore
import Foundation
import XCTest

final class EngineClientTests: XCTestCase {
    func testStorageInspectionUsesRustWithoutRequiringNativeHelper() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let executable = temp.appendingPathComponent("engine")
        let script = """
        #!/bin/sh
        [ "$1" = 'storage' ] || exit 1
        printf '%s\\n' '{"event":"storage","storage":{"schema_version":1,"read_only":true,"caches":[],"storage_details":[{"path":"/fixture/Minecraft","name":"Minecraft data","description":"Local worlds","measurement":{"logical_bytes":9,"allocated_bytes":4096,"complete":true}}],"findings":[],"issues":[],"omitted_issue_count":0,"visited_entries":2,"cancelled":false,"budget_exhausted":false,"sizing_note":"Rows overlap"}}'
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let client = EngineClient(engine: executable, native: temp.appendingPathComponent("missing-helper"), home: temp, applicationRoots: [])
        defer { client.stop() }
        let report = try await client.inspectStorage(includeOtherStorage: true)
        XCTAssertTrue(report.readOnly)
        XCTAssertEqual(report.storageDetails.first?.name, "Minecraft data")
        XCTAssertEqual(report.storageDetails.first?.measurement.allocatedBytes, 4096)
    }

    func testCancellingStorageInspectionStopsTheProcess() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let executable = temp.appendingPathComponent("engine")
        try Data("#!/bin/sh\nprintf '%s\\n' '{\"event\":\"progress\",\"progress\":{\"phase\":\"caches\",\"visited_entries\":1}}'\nexec /bin/sleep 30\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let started = expectation(description: "Started")
        let ended = expectation(description: "Cancelled")
        let client = EngineClient(engine: executable, native: executable, home: temp, applicationRoots: []) { _ in started.fulfill() }
        defer { client.stop() }
        let task = Task {
            do { _ = try await client.inspectStorage(); XCTFail("Cancelled inspection returned a report") }
            catch { ended.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await fulfillment(of: [ended], timeout: 2)
    }

    func testProtocolDecodesRiskAndIncompleteMeasurements() throws {
        let data = Data(#"{"event":"plan","candidates":[{"path":"/tmp/Cache","kind":"recognized_cache","explanation":"Cache","consequences":"Rebuild","activity":"idle","risk":"rebuildable","measurement":{"logical_bytes":100,"allocated_bytes":4096,"complete":false}}]}"#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decoder.decode(EngineResponse.self, from: data)
        let candidate = try XCTUnwrap(result.candidates?.first)
        XCTAssertEqual(candidate.measurement.allocatedBytes, 4096)
        XCTAssertFalse(candidate.canQuarantine)
    }

    func testSessionConsumesProgressBeforeReturningResponse() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let executable = temp.appendingPathComponent("engine")
        let script = """
        #!/bin/sh
        printf '%s\\n' '{"event":"progress","progress":{"phase":"caches","visited_entries":1024}}'
        printf '%s\\n' '{"event":"scan","report":{"candidates":[],"issues":[],"omitted_issue_count":0,"budget_exhausted":false,"cancelled":false,"sizing_note":"Observed sizes"}}'
        while IFS= read -r line; do
            printf '%s\\n' '{"event":"recovery","items":[]}'
        done
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let progress = expectation(description: "Progress delivered")
        let client = EngineClient(engine: executable, native: executable, home: temp, applicationRoots: [temp]) { value in
            if value.visitedEntries == 1024 { progress.fulfill() }
        }
        defer { client.stop() }
        let first = try await client.start()
        XCTAssertEqual(first.event, "scan")
        XCTAssertEqual(first.report?.candidates.count, 0)
        let second = try await client.send(.recovery)
        XCTAssertEqual(second.event, "recovery")
        await fulfillment(of: [progress], timeout: 2)
    }
}
