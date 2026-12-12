import Darwin
import Foundation

public struct ScanItem: Identifiable, Sendable {
    public enum Kind: Sendable {
        case folder, file, symbolicLink, other
    }

    public var id: URL { url }
    public let url: URL
    public let kind: Kind
    public let bytes: Int64
    public let isIncomplete: Bool
    public let issue: String?
    public let children: [ScanItem]

    public var name: String {
        url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }
}

public struct FolderScanner {
    public init() {}

    public func scan(
        _ folder: URL,
        retainingLevels: Int = .max,
        allocatedSize: Bool = false,
        sameVolumeOnly: Bool = false,
        onProgress: (Int) -> Void = { _ in }
    ) throws -> ScanItem {
        try Task.checkCancellation()
        var count = 0
        let clock = ContinuousClock()
        var lastUpdate = clock.now

        // Canonicalize ancestors such as /var, while preserving the selected item.
        // Visit checks the selected item and every child for symbolic links.
        let root = folder.path == "/" ? folder : folder.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .appendingPathComponent(folder.lastPathComponent, isDirectory: false)

        var rootInfo = stat()
        if sameVolumeOnly, lstat(root.path, &rootInfo) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let result = try visit(root, levels: retainingLevels, allocatedSize: allocatedSize,
                               device: sameVolumeOnly ? rootInfo.st_dev : nil) {
            count += 1
            if lastUpdate.duration(to: clock.now) >= .milliseconds(100) {
                onProgress(count)
                lastUpdate = clock.now
            }
        }
        try Task.checkCancellation()
        onProgress(count)
        return result
    }

    private func visit(_ url: URL, levels: Int, allocatedSize: Bool, device: dev_t?,
                       didVisit: () -> Void) throws -> ScanItem {
        try Task.checkCancellation()
        didVisit()

        var kind: ScanItem.Kind = .other
        do {
            if let device {
                var info = stat()
                guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard info.st_dev == device else {
                    return unreadable(url, kind: kind, issue: "This item is on a different volume.")
                }
            }
            // A fresh URL avoids using cached metadata from the directory listing.
            let freshURL = URL(fileURLWithPath: url.path, isDirectory: false)
            let values = try freshURL.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey,
                allocatedSize ? .totalFileAllocatedSizeKey : .fileSizeKey
            ])

            if values.isSymbolicLink == true {
                return ScanItem(url: url, kind: .symbolicLink, bytes: 0,
                                isIncomplete: false, issue: nil, children: [])
            }

            if values.isDirectory == true {
                kind = .folder
                let entries = try FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: [], options: []
                )
                var children: [ScanItem] = []
                var bytes: Int64 = 0
                var isIncomplete = false
                for entry in entries {
                    let child = try visit(entry, levels: max(0, levels - 1), allocatedSize: allocatedSize,
                                          device: device, didVisit: didVisit)
                    if levels > 0 { children.append(child) }
                    let (sum, overflow) = bytes.addingReportingOverflow(child.bytes)
                    bytes = overflow ? .max : sum
                    isIncomplete = isIncomplete || child.isIncomplete || overflow
                }
                try Task.checkCancellation()
                children.sort(by: Self.largestFirst)
                return ScanItem(url: url, kind: kind, bytes: bytes,
                                isIncomplete: isIncomplete, issue: nil, children: children)
            }

            if values.isRegularFile == true {
                kind = .file
                if let size = allocatedSize ? values.totalFileAllocatedSize : values.fileSize, size >= 0 {
                    return ScanItem(url: url, kind: kind, bytes: Int64(size),
                                    isIncomplete: false, issue: nil, children: [])
                }
                return unreadable(url, kind: kind, issue: "macOS didn’t report this file’s size.")
            }

            return ScanItem(url: url, kind: kind, bytes: 0,
                            isIncomplete: false, issue: nil, children: [])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let error = error as NSError
            let reason: String
            switch (error.domain, error.code) {
            case (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                 (NSPOSIXErrorDomain, Int(EACCES)),
                 (NSPOSIXErrorDomain, Int(EPERM)):
                reason = "macOS didn’t give Diskey permission to read this item."
            case (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
                 (NSPOSIXErrorDomain, Int(ENOENT)):
                reason = "This item disappeared or moved during the scan."
            default:
                reason = "Diskey couldn’t read this item. \(error.localizedDescription)"
            }
            return unreadable(url, kind: kind, issue: reason)
        }
    }

    private func unreadable(_ url: URL, kind: ScanItem.Kind, issue: String) -> ScanItem {
        ScanItem(url: url, kind: kind, bytes: 0, isIncomplete: true, issue: issue, children: [])
    }

    private static func largestFirst(_ left: ScanItem, _ right: ScanItem) -> Bool {
        if left.bytes != right.bytes { return left.bytes > right.bytes }
        let comparison = left.name.localizedStandardCompare(right.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        return left.name < right.name
    }
}

public struct ScanChange: Sendable, Hashable {
    public let path: String
    public let recursive: Bool

    public init(path: String, recursive: Bool) {
        self.path = path
        self.recursive = recursive
    }
}

private final class ChangedPaths {
    var children: [String: ChangedPaths] = [:]
    var entries = false
    var recursive = false
}

extension FolderScanner {
    // Rescans only the changed parts of a fully retained tree and recomputes the totals above them.
    // A plain change means that folder's own entries changed; a recursive change means anything at
    // or below that path may have appeared, changed, or gone.
    public func update(
        _ tree: ScanItem,
        changes: [ScanChange],
        sameVolumeOnly: Bool = false,
        onProgress: (Int) -> Void = { _ in }
    ) throws -> ScanItem {
        try Task.checkCancellation()
        let changed = ChangedPaths()
        for change in changes {
            guard let parts = PathScope.components(of: change.path, under: tree.url.path) else {
                if change.recursive, PathScope.contains(change.path, tree.url.path) { changed.recursive = true }
                continue
            }
            var cursor = changed
            for part in parts {
                if let next = cursor.children[part] { cursor = next } else {
                    let next = ChangedPaths()
                    cursor.children[part] = next
                    cursor = next
                }
            }
            if change.recursive { cursor.recursive = true } else { cursor.entries = true }
        }

        var rootInfo = stat()
        if sameVolumeOnly, lstat(tree.url.path, &rootInfo) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var count = 0
        let clock = ContinuousClock()
        var lastUpdate = clock.now
        let result = try apply(changed, to: tree, device: sameVolumeOnly ? rootInfo.st_dev : nil) {
            count += 1
            if lastUpdate.duration(to: clock.now) >= .milliseconds(100) {
                onProgress(count)
                lastUpdate = clock.now
            }
        }
        try Task.checkCancellation()
        onProgress(count)
        guard let result else { throw POSIXError(.ENOENT) }
        return result
    }

    private func apply(_ changed: ChangedPaths, to node: ScanItem, device: dev_t?,
                       didVisit: () -> Void) throws -> ScanItem? {
        try Task.checkCancellation()
        guard !changed.recursive, node.kind == .folder, node.issue == nil else {
            return try revisit(node.url, device: device, didVisit: didVisit)
        }
        var known: [String: ScanItem] = [:]
        for child in node.children { known[child.url.lastPathComponent] = child }
        var children: [ScanItem] = []

        if changed.entries || changed.children.keys.contains(where: { known[$0] == nil }) {
            didVisit()
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: node.url, includingPropertiesForKeys: [], options: []
            ) else { return try revisit(node.url, device: device, didVisit: didVisit) }
            for entry in entries {
                let name = entry.lastPathComponent
                if let old = known[name], let below = changed.children[name] {
                    if let child = try apply(below, to: old, device: device, didVisit: didVisit) { children.append(child) }
                } else if let old = known[name], old.kind == .folder, old.issue == nil, isFolder(entry, device: device) {
                    children.append(old)
                } else {
                    children.append(try visit(entry, levels: .max, allocatedSize: false, device: device, didVisit: didVisit))
                }
            }
        } else {
            for old in node.children {
                guard let below = changed.children[old.url.lastPathComponent] else { children.append(old); continue }
                if let child = try apply(below, to: old, device: device, didVisit: didVisit) { children.append(child) }
            }
        }

        var bytes: Int64 = 0
        var isIncomplete = false
        for child in children {
            let (sum, overflow) = bytes.addingReportingOverflow(child.bytes)
            bytes = overflow ? .max : sum
            isIncomplete = isIncomplete || child.isIncomplete || overflow
        }
        children.sort(by: Self.largestFirst)
        return ScanItem(url: node.url, kind: .folder, bytes: bytes, isIncomplete: isIncomplete, issue: nil, children: children)
    }

    private func revisit(_ url: URL, device: dev_t?, didVisit: () -> Void) throws -> ScanItem? {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return nil }
        return try visit(url, levels: .max, allocatedSize: false, device: device, didVisit: didVisit)
    }

    private func isFolder(_ url: URL, device: dev_t?) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        return device == nil || info.st_dev == device
    }
}
