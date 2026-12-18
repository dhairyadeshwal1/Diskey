import XCTest
import DiskeyCore
@testable import Diskey

@MainActor
final class FileEventMonitorTests: XCTestCase {
    func testReplaysChangesMadeBeforeWatchingThenReportsLiveOnes() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root.appendingPathComponent("Earlier"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let monitor = FileEventMonitor()
        XCTAssertNotNil(monitor.historyID(for: root.path))
        XCTAssertNil(monitor.historyID(for: root.path + "-missing"))
        try await Task.sleep(for: .milliseconds(300))
        let start = monitor.currentEventID
        try Data(count: 1).write(to: root.appendingPathComponent("Earlier/before.bin"))
        try await Task.sleep(for: .milliseconds(1_500))

        var paths: [String] = []
        var replayed: [String]?
        XCTAssertTrue(monitor.watch([root.path], since: start) { batch in
            switch batch {
            case .changes(let changes):
                XCTAssertTrue(changes.allSatisfy { $0.id > start || $0.id == 0 })
                paths += changes.map(\.path)
            case .historyDone: replayed = paths
            case .unreliable: XCTFail("Event history was reported unreliable")
            }
        })
        defer { monitor.stop() }
        for _ in 0..<100 where replayed == nil { try await Task.sleep(for: .milliseconds(100)) }
        let history = try XCTUnwrap(replayed)
        XCTAssertTrue(history.contains { PathScope.contains(root.appendingPathComponent("Earlier").path, $0) })

        try files.createDirectory(at: root.appendingPathComponent("Later"), withIntermediateDirectories: true)
        try Data(count: 1).write(to: root.appendingPathComponent("Later/after.bin"))
        let later = root.appendingPathComponent("Later").path
        for _ in 0..<100 where !paths.contains(where: { PathScope.contains(later, $0) }) { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(paths.contains { PathScope.contains(later, $0) })
    }
}
