import Foundation
import XCTest
import DiskeyCore
@testable import Diskey

@MainActor
final class DuplicatesTests: XCTestCase {
    private func report(_ paths: [[String]]) throws -> EngineExplorationReport {
        let groups = paths.enumerated().map { index, group in
            ["bytes_per_file": 100 * (index + 1),
             "files": group.enumerated().map { order, path in
                 ["path": path, "logical_bytes": 100 * (index + 1), "allocated_bytes": 4096,
                  "identity": ["device": 1, "inode": order + 10 * index, "modified_seconds": 1000 - order,
                               "modified_nanoseconds": 0, "changed_seconds": 0, "changed_nanoseconds": 0]]
             }] as [String: Any]
        }
        let json: [String: Any] = ["schema_version": 1, "read_only": true, "root": "/", "duplicates": groups,
                                   "omitted_duplicate_groups": 0, "issues": [], "omitted_issue_count": 0,
                                   "visited_entries": 10, "content_bytes_read": 0, "cancelled": false, "incomplete": false]
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(EngineExplorationReport.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func loaded() async throws -> DuplicatesModel {
        let fixture = try report([["/a/one", "/b/one", "/c/one"], ["/a/two", "/b/two"]])
        let model = DuplicatesModel(coordinator: ScanCoordinator()) { _, _ in fixture }
        model.scan()
        for _ in 0..<200 where model.value == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.value)
        return model
    }

    func testSelectExtraCopiesKeepsTheOldestCopyInEachGroup() async throws {
        let model = try await loaded()
        model.selectExtraCopies()
        // Later files in each fixture group have older modification times.
        XCTAssertEqual(model.selected, ["/a/one", "/b/one", "/a/two"])
        XCTAssertEqual(model.reclaimableBytes, 2 * 100 + 200)
        XCTAssertEqual(model.selectedBytes, 2 * 100 + 200)
    }

    func testTheLastUnselectedCopyCannotBeSelected() async throws {
        let model = try await loaded()
        let group = model.groups[1]
        model.toggle(group.files[0], in: group)
        XCTAssertFalse(model.canToggle(group.files[1], in: group))
        model.toggle(group.files[1], in: group)
        XCTAssertEqual(model.selected, ["/a/two"])
        XCTAssertTrue(model.canToggle(group.files[0], in: group), "Deselecting is always allowed")
    }
}
