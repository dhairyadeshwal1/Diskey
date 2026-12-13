import CoreServices
import DiskeyCore
import Foundation

struct FileChange: Equatable {
    let path: String
    let id: UInt64
    let recursive: Bool
}

enum ChangeBatch {
    case changes([FileChange])
    case historyDone
    case unreliable
}

@MainActor
protocol ChangeMonitoring: AnyObject {
    var currentEventID: UInt64 { get }
    // Identifies the event history a saved result can be replayed against, or nil when it cannot be trusted.
    func historyID(for path: String) -> String?
    func watch(_ paths: [String], since: UInt64?, receive: @escaping (ChangeBatch) -> Void) -> Bool
    func stop()
}

@MainActor
final class FileEventMonitor: ChangeMonitoring {
    private var stream: FSEventStreamRef?
    private var receive: ((ChangeBatch) -> Void)?

    var currentEventID: UInt64 { FSEventsGetCurrentEventId() }

    func historyID(for path: String) -> String? {
        var info = stat(), home = stat()
        // Host-wide event IDs are only replayable for the volume that holds the home folder.
        guard lstat(path, &info) == 0,
              lstat(FileManager.default.homeDirectoryForCurrentUser.path, &home) == 0,
              info.st_dev == home.st_dev,
              let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    func watch(_ paths: [String], since: UInt64?, receive: @escaping (ChangeBatch) -> Void) -> Bool {
        stop()
        guard !paths.isEmpty else { return true }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                if let info { _ = Unmanaged<FileEventMonitor>.fromOpaque(info).retain() }
                return info
            },
            release: { info in
                if let info { Unmanaged<FileEventMonitor>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, ids in
            guard let info, let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            let monitor = Unmanaged<FileEventMonitor>.fromOpaque(info).takeUnretainedValue()
            let events = (0..<min(count, paths.count)).map { (paths[$0], flags[$0], ids[$0]) }
            MainActor.assumeIsolated { monitor.deliver(events) }
        }, &context, paths as CFArray, since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, flags) else { return false }
        self.receive = receive
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else { stop(); return false }
        return true
    }

    func stop() {
        receive = nil
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func deliver(_ events: [(String, FSEventStreamEventFlags, FSEventStreamEventId)]) {
        var changes: [FileChange] = []
        func flush() {
            if !changes.isEmpty { receive?(.changes(changes)) }
            changes = []
        }
        let subtree = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        for (path, flags, id) in events {
            let flags = Int(flags)
            if flags & kFSEventStreamEventFlagHistoryDone != 0 {
                flush()
                receive?(.historyDone)
            } else if flags & kFSEventStreamEventFlagEventIdsWrapped != 0 {
                flush()
                receive?(.unreliable)
            } else {
                changes.append(FileChange(path: path, id: id, recursive: flags & subtree != 0))
            }
        }
        flush()
    }
}

// Tracks which filesystem changes a retained scan has not absorbed yet.
struct ChangeLedger {
    static let limit = 50_000
    private(set) var watermark: UInt64?
    private(set) var delivered: UInt64 = 0
    private(set) var overflowed = false
    private var marks: [String: (recursive: Bool, sequence: Int)] = [:]
    private var sequence = 0
    private var overflowSequence = 0

    init(watermark: UInt64? = nil) {
        self.watermark = watermark
    }

    var isEmpty: Bool { marks.isEmpty && !overflowed }
    var checkpoint: Int { sequence }
    var changes: [ScanChange] { marks.map { ScanChange(path: $0.key, recursive: $0.value.recursive) } }

    @discardableResult
    mutating func record(_ change: FileChange, scope: String) -> Bool {
        if change.id > delivered { delivered = change.id }
        if change.id != 0, let watermark, change.id <= watermark { return false }
        return mark(change.path, recursive: change.recursive, scope: scope)
    }

    @discardableResult
    mutating func mark(_ path: String, recursive: Bool, scope: String) -> Bool {
        let target: String
        var recursive = recursive
        if PathScope.contains(scope, path) {
            target = PathScope.canonical(path)
        } else if recursive, PathScope.contains(path, scope) {
            target = PathScope.canonical(scope)
        } else {
            return false
        }
        sequence += 1
        if marks[target] == nil, marks.count >= Self.limit {
            overflowed = true
            overflowSequence = sequence
            marks.removeAll()
        }
        guard !overflowed else { return true }
        recursive = recursive || marks[target]?.recursive == true
        marks[target] = (recursive, sequence)
        return true
    }

    // Drops everything recorded up to `checkpoint`, which the finished scan has now seen.
    mutating func settle(through checkpoint: Int, watermark: UInt64?) {
        marks = marks.filter { $0.value.sequence > checkpoint }
        if overflowSequence <= checkpoint { overflowed = false }
        if let watermark, watermark > 0 { self.watermark = max(self.watermark ?? 0, watermark) }
    }
}
