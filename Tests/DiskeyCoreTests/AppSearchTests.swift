@testable import DiskeyCore
import Foundation
import XCTest

final class AppSearchTests: XCTestCase {
    func testDeleteCommandFindsInstalledCopiesAndMovesOnlyReviewedApp() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let apps = root.appendingPathComponent("Applications")
        func install(_ path: String, id: String) throws -> URL {
            let url = apps.appendingPathComponent(path)
            let contents = url.appendingPathComponent("Contents")
            try files.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": id, "CFBundleDisplayName": "YouTube"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        let first = try install("YouTube.app", id: "test.first")
        let webApp = try install("Chrome Apps.localized/Web.app", id: "test.web")
        _ = try install("System.app", id: "com.apple.test")
        _ = try install("YouTube.app/Contents/Helper.app", id: "test.helper")
        try files.createSymbolicLink(at: apps.appendingPathComponent("Link.app"), withDestinationURL: first)
        let search = AppSearch(roots: [apps])
        XCTAssertTrue(try search.search("delete  ").matches.isEmpty)
        XCTAssertTrue(try search.search("missing").matches.isEmpty)
        let matches = try search.search(" DELETE   youtube ").matches
        XCTAssertEqual(Set(matches.map { $0.url.path }), [first.path, webApp.path])
        let reviewed = try XCTUnwrap(matches.first { $0.url.path == first.path })
        let saved = root.appendingPathComponent("Moved")
        try search.move(reviewed) { try files.moveItem(at: $0, to: saved) }
        XCTAssertTrue(files.fileExists(atPath: webApp.path))
        _ = try install("YouTube.app", id: "test.first")
        XCTAssertThrowsError(try search.move(reviewed) { _ in XCTFail("Replacement should stay in place") })
    }
}
