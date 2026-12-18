import AppKit
import DiskeyCore
import SwiftUI

@MainActor
final class ScanModel: RetainedScan<URL, ScanItem> {
    typealias Update = (ScanItem, [ScanChange], @escaping @Sendable (String) -> Void) async throws -> ScanItem
    var scrollOffsets: [URL: CGFloat] = [:]
    @Published private(set) var folders: [ScanItem] = []
    @Published var selection: ScanItem.ID?
    var folder: ScanItem? { folders.last }
    var canGoBack: Bool { folders.count > 1 }
    var selectedItem: ScanItem? { folder?.children.first { $0.id == selection } }
    var currentEventID: () -> UInt64 = { 0 }
    var scopeChanged: (() -> Void)?
    var restoreSaved: (() -> Void)?
    private(set) var ledger = ChangeLedger()
    private(set) var awaitingHistory = false
    private var resumeWanted = false
    private var needsFullScan = false
    private var checkpoint = 0
    private var committing: UInt64?
    private let updateOperation: Update

    init(coordinator: ScanCoordinator, scanOperation: Operation? = nil, updateOperation: Update? = nil) {
        self.updateOperation = updateOperation ?? { tree, changes, progress in
            try await detachedScan {
                try FolderScanner().update(tree, changes: changes, sameVolumeOnly: true) { count in
                    progress("\(count.formatted()) changed items checked")
                }
            }
        }
        super.init(coordinator: coordinator, operation: scanOperation ?? { root, progress in
            try await detachedScan {
                try FolderScanner().scan(root, sameVolumeOnly: true) { count in
                    progress("\(count.formatted()) items checked")
                }
            }
        })
        willStart = { [weak self] scopeChanged in
            guard let self else { return }
            if scopeChanged { self.ledger = ChangeLedger(); self.awaitingHistory = false }
            self.needsFullScan = false
            self.checkpoint = self.ledger.checkpoint
            self.committing = self.currentEventID()
            if scopeChanged { Task { @MainActor [weak self] in self?.scopeChanged?() } }
        }
        didFinish = { [weak self] result in
            guard let self else { return }
            self.ledger.settle(through: self.checkpoint, watermark: self.committing)
            var trail = [result]
            for name in self.folders.dropFirst().map(\.url.lastPathComponent) {
                guard let next = trail.last?.children.first(where: { $0.kind == .folder && $0.url.lastPathComponent == name }) else { break }
                trail.append(next)
            }
            self.folders = trail
            if let selection = self.selection, trail.last?.children.contains(where: { $0.id == selection }) != true {
                self.selection = nil
            }
        }
    }

    // Brings the retained tree up to date when the tab is shown, without a full rescan where possible.
    func resume() {
        if scope == nil, !scanning, let restoreSaved {
            self.restoreSaved = nil
            restoreSaved()
            return
        }
        guard value != nil, !scanning, let scope else { return }
        if awaitingHistory { resumeWanted = true; return }
        if needsFullScan { refresh(scope); return }
        guard !ledger.isEmpty, !ledger.overflowed else { return }
        let changes = ledger.changes
        checkpoint = ledger.checkpoint
        committing = ledger.delivered
        let operation = updateOperation
        update { tree, progress in try await operation(tree, changes, progress) }
    }

    func record(_ changes: [FileChange]) {
        guard let scope, value != nil || scanning else { return }
        for change in changes { ledger.record(change, scope: scope.path) }
        if ledger.overflowed {
            if awaitingHistory { needsFullScan = true }
            markStale()
        }
    }

    func record(mutations paths: [String]) {
        guard let scope, value != nil || scanning else { return }
        for path in paths { ledger.mark(path, recursive: true, scope: scope.path) }
    }

    func historyDone() {
        guard awaitingHistory else { return }
        awaitingHistory = false
        retry()
    }

    func historyUnreliable() {
        guard value != nil else { return }
        awaitingHistory = false
        needsFullScan = true
        markStale()
        retry()
    }

    private func retry() {
        guard resumeWanted else { return }
        resumeWanted = false
        resume()
    }

    @discardableResult
    func restore(_ tree: ScanItem, scope: URL, scannedAt: Date, eventID: UInt64?, trusted: Bool) -> Bool {
        let replayable = trusted && eventID != nil
        guard restore(scope: scope, value: tree, scannedAt: scannedAt, stale: !replayable, attempted: true) else { return false }
        folders = [tree]
        ledger = ChangeLedger(watermark: eventID)
        awaitingHistory = replayable
        needsFullScan = !replayable
        return true
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Scan"
        panel.prompt = "Scan"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        if panel.runModal() == .OK, let url = panel.url { startScan(url) }
    }

    func startScan(_ url: URL) {
        if scope != url { folders = []; selection = nil }
        ensure(url)
    }

    func invalidateResults() {
        invalidate(discard: true)
        folders = []
        selection = nil
        ledger = ChangeLedger()
        awaitingHistory = false
        needsFullScan = false
    }

    func refreshFolder() { if let scope { refresh(scope) } }
    func open(_ item: ScanItem) {
        guard item.kind == .folder else { return }
        selection = nil
        folders.append(item)
    }
    func goBack() {
        guard canGoBack else { return }
        selection = folders.removeLast().id
    }
    func goBack(to index: Int) {
        guard folders.indices.contains(index), index < folders.count - 1 else { return }
        selection = folders[index + 1].id
        folders.removeSubrange((index + 1)...)
    }
    func showInFinder() {
        guard let item = selectedItem ?? folder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }
}
