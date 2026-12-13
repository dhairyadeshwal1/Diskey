import AppKit
import DiskeyCore
import SwiftUI

@MainActor
final class ScanModel: RetainedScan<URL, ScanItem> {
    var scrollOffsets: [URL: CGFloat] = [:]
    @Published private(set) var folders: [ScanItem] = []
    @Published var selection: ScanItem.ID?
    var folder: ScanItem? { folders.last }
    var canGoBack: Bool { folders.count > 1 }
    var selectedItem: ScanItem? { folder?.children.first { $0.id == selection } }

    init(coordinator: ScanCoordinator, scanOperation: Operation? = nil) {
        super.init(coordinator: coordinator, operation: scanOperation ?? { root, progress in
            try await detachedScan {
                try FolderScanner().scan(root, sameVolumeOnly: true) { count in
                    progress("\(count.formatted()) items checked")
                }
            }
        })
        didFinish = { [weak self] result in
            self?.folders = [result]
            self?.selection = nil
        }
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
