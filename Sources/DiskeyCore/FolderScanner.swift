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

        var parentInfo = stat()
        if sameVolumeOnly, lstat(root.deletingLastPathComponent().path, &parentInfo) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let result = try visit(root, levels: retainingLevels, allocatedSize: allocatedSize,
                               device: sameVolumeOnly ? parentInfo.st_dev : nil) {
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
                children.sort { left, right in
                    if left.bytes != right.bytes { return left.bytes > right.bytes }
                    let comparison = left.name.localizedStandardCompare(right.name)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                    return left.name < right.name
                }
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
}
