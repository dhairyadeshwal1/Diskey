@testable import DiskeyCore
import Foundation
import XCTest

final class SystemScanTests: XCTestCase {
    func testCleanupAfterAppQuitAllowsFlushedCacheButRejectsReplacement() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let cache = root.appendingPathComponent("Library/Application Support/Code/Cache")
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        let data = cache.appendingPathComponent("data")
        try Data([1]).write(to: data)
        let scan = SystemScan(home: root, sharedLibrary: root)
        let report = try scan.discover(onlyCleanup: true) { _, _ in }
        let candidate = try XCTUnwrap(report.candidates.first)
        try Data([1, 2]).write(to: data)
        XCTAssertThrowsError(try scan.move(candidate) { _ in XCTFail("The unrefreshed size changed") })
        XCTAssertThrowsError(try scan.move(candidate, afterQuittingApp: true) { _ in }) { error in
            XCTAssertTrue(error.localizedDescription.contains("still at its original location"))
        }

        let oldCache = root.appendingPathComponent("Old cache")
        try scan.move(candidate, afterQuittingApp: true) { try files.moveItem(at: $0, to: oldCache) }
        XCTAssertTrue(files.fileExists(atPath: oldCache.appendingPathComponent("data").path))
        try files.createDirectory(at: cache, withIntermediateDirectories: false)
        try Data([1]).write(to: data)
        XCTAssertThrowsError(try scan.deletePermanently(candidate, afterQuittingApp: true))
        XCTAssertTrue(files.fileExists(atPath: data.path))
    }

    func testSystemDataOffersIndividualRemovalWithoutIncludingItInBulkCleanup() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let library = root.appendingPathComponent("Shared")
        let cache = home.appendingPathComponent("Library/Application Support/Code/CachedExtensionVSIXs")
        let settings = home.appendingPathComponent("Library/Application Support/Code/User")
        let updater = home.appendingPathComponent("Library/Caches/com.microsoft.VSCode.ShipIt")
        let simulator = library.appendingPathComponent("Developer/CoreSimulator/Caches/dyld")
        let devices = home.appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        let minecraft = home.appendingPathComponent("Library/Application Support/minecraft")
        let codex = home.appendingPathComponent("Library/Caches/com.openai.codex")
        let volumes = root.appendingPathComponent("Volumes")
        let virtualMemory = volumes.appendingPathComponent("VM")
        for folder in [cache, settings, updater, simulator, devices, minecraft, codex, virtualMemory] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("data"))
        }
        let payload = simulator.appendingPathComponent("dyld_sim_shared_cache_arm64")
        try Data([1]).write(to: payload)
        let scan = SystemScan(home: home, sharedLibrary: library, systemVolumes: volumes)
        let report = try scan.discover(includeOtherStorage: false) { _, _ in }
        XCTAssertEqual(report.candidates.map(\.name), ["VS Code extension installers"])
        XCTAssertEqual(Set(report.storageDetails.map(\.name)), ["Simulator shared cache", "VS Code updater files",
                       "Simulator devices", "Minecraft data", "Codex app cache directory", "macOS virtual memory"])
        XCTAssertTrue(report.storageDetails.allSatisfy { $0.item.bytes > 0 && !$0.item.isIncomplete })
        XCTAssertTrue(report.findings.isEmpty)

        let candidate = try XCTUnwrap(report.candidates.first)
        try scan.deletePermanently(candidate)
        XCTAssertFalse(files.fileExists(atPath: cache.path))
        XCTAssertThrowsError(try scan.deletePermanently(candidate))
        for folder in [settings, updater, simulator, devices, minecraft, codex, virtualMemory] {
            XCTAssertTrue(files.fileExists(atPath: folder.appendingPathComponent("data").path))
        }

        let sharedCache = try XCTUnwrap(report.storageDetails.first { $0.name == "Simulator shared cache" }?.removal)
        XCTAssertFalse(sharedCache.canMoveToTrash)
        XCTAssertThrowsError(try scan.moveToTrash(sharedCache))
        XCTAssertThrowsError(try scan.move(sharedCache) { _ in })
        try scan.move(sharedCache) { _ in try files.removeItem(at: payload) }
        XCTAssertTrue(files.fileExists(atPath: simulator.appendingPathComponent("data").path))
        XCTAssertNil(report.storageDetails.first { $0.name == "macOS virtual memory" }?.removal)
        let minecraftRemoval = try XCTUnwrap(report.storageDetails.first { $0.name == "Minecraft data" }?.removal)
        try scan.deletePermanently(minecraftRemoval)
        XCTAssertFalse(files.fileExists(atPath: minecraft.path))
        XCTAssertThrowsError(try scan.deletePermanently(minecraftRemoval))

        var visible = report
        visible.removeItems(at: [candidate.id.path, minecraftRemoval.id.path])
        XCTAssertTrue(visible.candidates.isEmpty)
        XCTAssertFalse(visible.storageDetails.contains { $0.id == minecraftRemoval.id })
        XCTAssertTrue(visible.storageDetails.contains { $0.name == "Simulator devices" })
        try files.createDirectory(at: minecraft, withIntermediateDirectories: false)
        let refreshed = try scan.discover(includeOtherStorage: false) { _, _ in }
        XCTAssertTrue(refreshed.candidates.isEmpty)
        XCTAssertFalse(refreshed.storageDetails.contains { $0.id == minecraftRemoval.id })
        XCTAssertFalse(refreshed.storageDetails.contains { $0.id == sharedCache.id })

        let devicesRemoval = try XCTUnwrap(report.storageDetails.first { $0.name == "Simulator devices" }?.removal)
        let original = devices.deletingLastPathComponent().appendingPathComponent("Original")
        try files.moveItem(at: devices, to: original)
        try files.createSymbolicLink(at: devices, withDestinationURL: original)
        XCTAssertThrowsError(try scan.deletePermanently(devicesRemoval))
        XCTAssertTrue(files.fileExists(atPath: original.appendingPathComponent("data").path))
    }

    func testTargetedCleanupMeasuresOnlyRecognizedCacheFolders() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let shared = root.appendingPathComponent("Shared")
        let scan = SystemScan(home: home, sharedLibrary: shared)
        let known = [".npm/_cacache", ".cache/pip/http-v2", ".cache/pip/wheels", "Library/Caches/CocoaPods",
                     "Library/Caches/org.swift.swiftpm/repositories"]
        let unrelated = ["Library/Caches/org.swift.swiftpm/configuration", "Library/Application Support/Important",
                         "Documents/Project/node_modules", ".cocoapods/repos"]
        for path in known + unrelated {
            let folder = home.appendingPathComponent(path)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("data"))
        }
        var checked = 0
        var locations = Set<String>()
        let report = try scan.discover(onlyCleanup: true) { path, count in
            locations.insert(path)
            checked = count
        }
        XCTAssertEqual(Set(report.candidates.map { $0.id.path }),
                       Set(known.map { home.resolvingSymlinksInPath().appendingPathComponent($0).path }))
        XCTAssertTrue(report.findings.isEmpty)
        XCTAssertTrue(locations.isSubset(of: Set(scan.cleanupPaths.keys)))
        XCTAssertEqual(checked, known.count * 2)
        XCTAssertEqual(report.cleanupBytes, Int64(known.count))
    }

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
