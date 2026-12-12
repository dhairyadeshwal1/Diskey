import Darwin
import Foundation

public enum MacCommand: Equatable {
    case overview, cleanup, search(String)

    public init(_ text: String) {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        let phrase = words.joined(separator: " ")
        switch phrase.lowercased() {
        case "": self = .overview
        case "clean up my mac", "clean my mac", "delete all": self = .cleanup
        default:
            let verb = words.first?.lowercased()
            self = .search(["delete", "find", "search"].contains(verb) ?
                words.dropFirst().joined(separator: " ") : phrase)
        }
    }
}

// Store a name and a parent index per item. Build a full path only for displayed matches.
private struct DiskEntry: Sendable {
    let name: String
    let parent: Int
    let device: dev_t
    let inode: ino_t
    let changed: timespec
    let folder: Bool
    let regular: Bool
    var bytes: Int64
    var incomplete = false
}

public struct DiskMatch: Identifiable, Sendable {
    public let id: Int
    public let url: URL
    public let bytes: Int64
    public let incomplete: Bool
    public let canTrash: Bool
}

public struct MacIndex: Sendable {
    private var entries: [DiskEntry] = []
    private var appNames: [Int: String] = [:]
    private let root: URL
    private let home: URL
    public private(set) var limits: [String] = []
    public var count: Int { entries.count }

    public init() {
        self.init(root: URL(fileURLWithPath: "/"), home: FileManager.default.homeDirectoryForCurrentUser)
    }

    public init(root: URL, home: URL) {
        self.root = root
        self.home = home
    }

    public mutating func scan(progress: (Int, String) -> Void) throws {
        entries.removeAll()
        limits.removeAll()
        appNames.removeAll()
        try Task.checkCancellation()
        var devices = Set<dev_t>()
        var info = stat()
        guard lstat(root.path, &info) == 0 else { throw POSIXError(.EACCES) }
        devices.insert(info.st_dev)
        if root.path == "/", lstat("/System/Volumes/Data", &info) == 0 { devices.insert(info.st_dev) }
        var lastUpdate = Date.distantPast

        func visit(_ path: String, name: String, parent: Int) throws -> Int? {
            try Task.checkCancellation()
            if ["/Volumes", "/System/Volumes", "/dev", "/Network", "/net", "/home"].contains(path) {
                limits.append("Skipped mount location \(path)")
                return nil
            }
            var status = stat()
            guard lstat(path, &status) == 0 else {
                limits.append("\(path) — \(String(cString: strerror(errno)))")
                return nil
            }
            guard devices.contains(status.st_dev) else {
                limits.append("Skipped another volume at \(path)")
                return nil
            }
            let type = status.st_mode & S_IFMT
            let id = entries.count
            entries.append(DiskEntry(name: name, parent: parent, device: status.st_dev,
                                     inode: status.st_ino, changed: status.st_ctimespec,
                                     folder: type == S_IFDIR, regular: type == S_IFREG,
                                     bytes: type == S_IFREG ? status.st_size : 0))
            if id % 128 == 0, Date().timeIntervalSince(lastUpdate) > 0.15 {
                progress(id + 1, path)
                lastUpdate = Date()
            }
            guard type == S_IFDIR else { return id }
            if name.lowercased().hasSuffix(".app"), let app = AppSearch().inspect(URL(fileURLWithPath: path)) {
                appNames[id] = app.name
            }
            let children: [String]
            do { children = try autoreleasepool { try FileManager.default.contentsOfDirectory(atPath: path) } }
            catch {
                entries[id].incomplete = true
                limits.append("\(path) — \(error.localizedDescription)")
                return id
            }
            for child in children {
                let childPath = path == "/" ? "/" + child : path + "/" + child
                guard let index = try visit(childPath, name: child, parent: id) else {
                    entries[id].incomplete = true
                    continue
                }
                let (total, overflow) = entries[id].bytes.addingReportingOverflow(entries[index].bytes)
                entries[id].bytes = overflow ? Int64.max : total
                if overflow || entries[index].incomplete { entries[id].incomplete = true }
            }
            return id
        }

        _ = try visit(root.path, name: root.lastPathComponent, parent: -1)
        progress(count, root.path)
    }

    public func matches(_ command: MacCommand, limit: Int) throws -> (items: [DiskMatch], total: Int) {
        var found: [Int] = []
        var total = 0
        for (id, entry) in entries.enumerated() {
            if id % 1024 == 0 { try Task.checkCancellation() }
            switch command {
            case .overview: guard entry.parent == 0 else { continue }
            case .search(let query):
                guard !query.isEmpty, entry.parent >= 0, (entry.name.localizedCaseInsensitiveContains(query) || appNames[id]?.localizedCaseInsensitiveContains(query) == true) else { continue }
            case .cleanup: continue
            }
            total += 1
            if command == .overview || found.count < limit { found.append(id) }
        }
        if command == .overview { found.sort { entries[$0].bytes > entries[$1].bytes } }
        return (found.prefix(max(0, limit)).map { id in
            let entry = entries[id]
            let url = location(id)
            return DiskMatch(id: id, url: url, bytes: entry.bytes, incomplete: entry.incomplete,
                             canTrash: eligible(entry, url: url))
        }, total)
    }

    private func location(_ id: Int) -> URL {
        var parts: [String] = []
        var index = id
        while entries[index].parent >= 0 {
            parts.append(entries[index].name)
            index = entries[index].parent
        }
        return root.appendingPathComponent(parts.reversed().joined(separator: "/"), isDirectory: entries[id].folder)
    }

    private func eligible(_ entry: DiskEntry, url: URL) -> Bool {
        guard !entry.incomplete, entry.folder || entry.regular else { return false }
        if url.pathExtension.lowercased() == "app" { return AppSearch().inspect(url) != nil }
        let prefix = home.path + "/"
        guard url.path.hasPrefix(prefix) else { return false }
        let parts = url.path.dropFirst(prefix.count).split(separator: "/")
        guard let first = parts.first, first != "Library", first != "Applications",
              !parts.contains(where: { $0.hasPrefix(".") || $0.lowercased().hasSuffix(".app") }) else { return false }
        let standardFolders = ["Desktop", "Documents", "Downloads", "Music", "Pictures", "Movies", "Public"]
        return parts.count > 1 || !standardFolders.contains(String(first))
    }

    public static func review(_ url: URL) throws -> (index: MacIndex, match: DiskMatch) {
        try review(url, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func review(_ url: URL, home: URL) throws -> (index: MacIndex, match: DiskMatch) {
        let target = url
        guard !target.pathComponents.contains(".."), !target.pathComponents.contains("."), target.path != "/" else { throw ReviewError() }
        var index = MacIndex(root: URL(fileURLWithPath: "/"), home: home)
        var path = URL(fileURLWithPath: "/")
        let components = ["/"] + target.pathComponents.dropFirst()
        for (position, component) in components.enumerated() {
            try Task.checkCancellation()
            if position > 0 { path.appendPathComponent(component) }
            var status = stat()
            guard lstat(path.path, &status) == 0, status.st_mode & S_IFMT != S_IFLNK else { throw ReviewError() }
            index.entries.append(DiskEntry(name: component, parent: position - 1, device: status.st_dev,
                inode: status.st_ino, changed: status.st_ctimespec, folder: status.st_mode & S_IFMT == S_IFDIR,
                regular: status.st_mode & S_IFMT == S_IFREG, bytes: status.st_size))
        }
        let id = index.entries.count - 1
        guard index.eligible(index.entries[id], url: target) else { throw ReviewError() }
        let measured = try FolderScanner().scan(target, retainingLevels: 0, sameVolumeOnly: true)
        guard !measured.isIncomplete else { throw ReviewError() }
        index.entries[id].bytes = measured.bytes
        let match = DiskMatch(id: id, url: target, bytes: measured.bytes, incomplete: false, canTrash: true)
        try index.move(match) { _ in }
        return (index, match)
    }

    public func trash(_ match: DiskMatch) throws {
        try move(match) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    }

    func move(_ match: DiskMatch, using trash: (URL) throws -> Void) throws {
        guard entries.indices.contains(match.id), location(match.id).path == match.url.path,
              eligible(entries[match.id], url: match.url) else { throw ReviewError() }
        // Verify the item and its parent chain before using the reviewed path.
        var cursor = match.id
        var path = match.url
        while cursor >= 0 {
            let entry = entries[cursor]
            var status = stat()
            guard lstat(path.path, &status) == 0, status.st_dev == entry.device,
                  status.st_ino == entry.inode, status.st_mode & S_IFMT != S_IFLNK else { throw ReviewError() }
            if cursor == match.id {
                guard status.st_ctimespec.tv_sec == entry.changed.tv_sec,
                      status.st_ctimespec.tv_nsec == entry.changed.tv_nsec else { throw ReviewError() }
            }
            cursor = entry.parent
            path.deleteLastPathComponent()
        }
        try trash(match.url)
    }

    private struct ReviewError: LocalizedError {
        var errorDescription: String? { "The item changed, moved, or is protected. Scan again before reviewing it." }
    }
}

extension MacIndex {
    public static let snapshotLimit = 4_000_000
    public var scope: URL { root }

    public func snapshot() throws -> Data {
        guard entries.count <= Self.snapshotLimit else { throw SnapshotError.tooLarge }
        var writer = ByteWriter()
        writer.text(root.path)
        writer.text(home.path)
        writer.number(UInt64(limits.count))
        for limit in limits { writer.text(limit) }
        writer.number(UInt64(entries.count))
        for entry in entries {
            writer.text(entry.name)
            writer.number(UInt64(entry.parent + 1))
            writer.byte((entry.folder ? 1 : 0) | (entry.regular ? 2 : 0) | (entry.incomplete ? 4 : 0))
            writer.number(UInt64(max(0, entry.bytes)))
        }
        writer.number(UInt64(appNames.count))
        for (id, name) in appNames {
            writer.number(UInt64(id))
            writer.text(name)
        }
        return Data(writer.bytes)
    }

    // File identities are not saved, so a restored index can list matches but `move` always rejects them.
    public init(snapshot: Data) throws {
        var reader = ByteReader(snapshot)
        self.init(root: URL(fileURLWithPath: try reader.text()), home: URL(fileURLWithPath: try reader.text()))
        for _ in 0..<(try reader.count()) { limits.append(try reader.text()) }
        let total = try reader.count()
        entries.reserveCapacity(total)
        for id in 0..<total {
            let name = try reader.text()
            let parent = Int(clamping: try reader.number()) - 1
            guard parent < id else { throw SnapshotError.damaged }
            let flags = try reader.byte()
            entries.append(DiskEntry(name: name, parent: parent, device: 0, inode: 0, changed: timespec(),
                                     folder: flags & 1 != 0, regular: flags & 2 != 0,
                                     bytes: Int64(clamping: try reader.number()), incomplete: flags & 4 != 0))
        }
        for _ in 0..<(try reader.count()) {
            let id = Int(clamping: try reader.number())
            guard entries.indices.contains(id) else { throw SnapshotError.damaged }
            appNames[id] = try reader.text()
        }
        guard reader.remaining == 0 else { throw SnapshotError.damaged }
    }
}
