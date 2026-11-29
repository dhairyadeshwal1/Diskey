@testable import DiskeyCore
import Foundation
import XCTest

final class SystemScanTests: XCTestCase {
    func testMovingAllCandidatesPreservesOtherUserAndSharedData() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let shared = root.appendingPathComponent("Shared")
        let scan = SystemScan(home: home, sharedLibrary: shared)
        let wheels = home.appendingPathComponent("Library/Caches/pip/wheels")
        let http = home.appendingPathComponent("Library/Caches/pip/http-v2")
        let unknown = home.appendingPathComponent("Library/Caches/pip/important")
        let service = shared.appendingPathComponent("Caches/pip/wheels")
        let trash = root.appendingPathComponent("Test Trash")
        for folder in [wheels, http, unknown, service, trash] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for folder in [wheels, http, unknown, service] {
            try Data([1]).write(to: folder.appendingPathComponent("data"))
        }

        let report = try scan.discover { _, _ in }
        XCTAssertEqual(report.candidates.count, 2)
        for candidate in report.candidates {
            try scan.move(candidate) { source in
                try files.moveItem(at: source, to: trash.appendingPathComponent(source.lastPathComponent))
            }
        }
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: trash.path)), ["http-v2", "wheels"])
        for folder in [unknown, service] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("data")), Data([1]))
        }
        XCTAssertTrue(try scan.discover { _, _ in }.candidates.isEmpty)
    }

    func testDiscoveryAndReviewedMove() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let scan = SystemScan(home: home, sharedLibrary: root.appendingPathComponent("Shared"))
        for path in ["Library/Caches/Google/Chrome/Default/Cache/Cache_Data", "Library/Caches/pip/wheels", "Library/Caches/mystery-cache",
                     "Library/Developer/Xcode/DerivedData", "Library/Application Support/Important"] {
            let folder = home.appendingPathComponent(path)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 128).write(to: folder.appendingPathComponent("data"))
        }

        let report = try scan.discover { _, _ in }
        XCTAssertEqual(Set(report.candidates.map { $0.item.name }), ["Cache_Data", "wheels", "DerivedData"])
        XCTAssertTrue(report.findings.contains { $0.name == "Important" && $0.bytes == 128 })
        XCTAssertTrue(report.findings.contains { $0.name == "mystery-cache" })
        XCTAssertTrue(report.findings.allSatisfy { $0.children.isEmpty })
        let wheels = try XCTUnwrap(report.candidates.first { $0.item.name == "wheels" })
        let testTrash = root.appendingPathComponent("Moved wheels")
        try scan.move(wheels) { try files.moveItem(at: $0, to: testTrash) }
        XCTAssertTrue(files.fileExists(atPath: testTrash.appendingPathComponent("data").path))
        XCTAssertThrowsError(try scan.move(wheels) { _ in XCTFail("Already moved") })

        let build = try XCTUnwrap(report.candidates.first { $0.item.name == "DerivedData" })
        try Data(repeating: 0, count: 256).write(to: build.id.appendingPathComponent("data"))
        XCTAssertThrowsError(try scan.move(build) { _ in XCTFail("Size changed") })
        let parent = build.id.deletingLastPathComponent()
        let outside = root.appendingPathComponent("Redirected")
        try files.moveItem(at: parent, to: outside)
        try files.createSymbolicLink(at: parent, withDestinationURL: outside)
        XCTAssertThrowsError(try scan.move(build) { _ in XCTFail("Parent is a link") })
        let rescan = try scan.discover { _, _ in }
        XCTAssertEqual(rescan.candidates.map { $0.item.name }, ["Cache_Data"])
        XCTAssertTrue(rescan.notes.contains { $0.contains("symbolic link") })
    }
}
