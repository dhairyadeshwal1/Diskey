import Foundation

public struct InstalledApp: Identifiable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let name: String
    public let bundleID: String
    fileprivate let device: UInt64
    fileprivate let inode: UInt64
}

public struct AppSearchResult: Sendable {
    public var matches: [InstalledApp] = []
    public var unreadable: [String] = []
}

public struct AppSearch: Sendable {
    private let roots: [URL]

    public init() {
        roots = [.localDomainMask, .userDomainMask].compactMap { domain in
            FileManager.default.urls(for: .applicationDirectory, in: domain).first?.standardizedFileURL
        }
    }

    init(roots: [URL]) { self.roots = roots.map(\.standardizedFileURL) }

    public static func name(in command: String) -> String {
        var words = command.split(whereSeparator: { $0.isWhitespace })
        if words.first?.lowercased() == "delete" { words.removeFirst() }
        return words.joined(separator: " ")
    }

    public func search(_ command: String) throws -> AppSearchResult {
        let query = Self.name(in: command)
        var result = AppSearchResult()
        guard !query.isEmpty else { return result }
        let files = FileManager.default
        for root in roots {
            try Task.checkCancellation()
            if !files.fileExists(atPath: root.path) { continue }
            guard isDirectDirectory(root) else { continue }
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isVolumeKey]
            guard let entries = files.enumerator(at: root, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, _ in
                    result.unreadable.append(url.path)
                    return true
                }) else {
                result.unreadable.append(root.path)
                continue
            }
            for case let url as URL in entries {
                try Task.checkCancellation()
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    entries.skipDescendants()
                    result.unreadable.append(url.path)
                    continue
                }
                guard values.isSymbolicLink == false, values.isVolume != true else {
                    entries.skipDescendants()
                    continue
                }
                guard url.pathExtension.lowercased() == "app" else { continue }
                entries.skipDescendants()
                // macOS may enumerate /var through /private/var. Keep the original search root.
                let relativePath = url.pathComponents.suffix(entries.level).joined(separator: "/")
                let installedURL = root.appendingPathComponent(relativePath, isDirectory: true)
                if let app = inspect(installedURL), [app.name, url.deletingPathExtension().lastPathComponent]
                    .contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
                    result.matches.append(app)
                }
            }
        }
        result.matches.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
        return result
    }

    public func moveToTrash(_ app: InstalledApp) throws {
        try move(app) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    }

    func move(_ app: InstalledApp, using trash: (URL) throws -> Void) throws {
        guard let current = inspect(app.url), current.bundleID == app.bundleID,
              current.inode == app.inode, current.device == app.device else {
            throw NSError(domain: "Diskey", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The app changed or moved. Search again to review the current copy."
            ])
        }
        try trash(current.url)
    }

    private func isDirectDirectory(_ url: URL) -> Bool {
        let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        return type == .typeDirectory
    }

    func inspect(_ url: URL) -> InstalledApp? {
        guard url.pathExtension.lowercased() == "app",
              let root = roots.first(where: { url.path.hasPrefix($0.path + "/") }) else { return nil }
        var parent = url.deletingLastPathComponent()
        while parent.path != root.path {
            guard parent.path.hasPrefix(root.path + "/"), isDirectDirectory(parent),
                  parent.pathExtension.lowercased() != "app" else { return nil }
            parent.deleteLastPathComponent()
        }
        guard isDirectDirectory(root),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber else { return nil }

        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL",
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
              !id.lowercased().hasPrefix("com.apple."), id != "app.diskey.mac" else { return nil }
        let name = info["CFBundleDisplayName"] as? String ?? url.deletingPathExtension().lastPathComponent
        return InstalledApp(url: url, name: name, bundleID: id, device: device.uint64Value, inode: inode.uint64Value)
    }
}
