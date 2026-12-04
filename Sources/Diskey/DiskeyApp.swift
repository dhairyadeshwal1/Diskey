import AppKit
import DiskeyCore
import SwiftUI

@main
struct DiskeyApp: App {
    var body: some Scene {
        WindowGroup("Diskey") {
            WorkspaceView()
                .frame(minWidth: 980, minHeight: 660)
        }
        .defaultSize(width: 1120, height: 760)
        .windowToolbarStyle(.unified)

        Settings { InterfaceSettings() }
    }
}

@MainActor
final class ScanModel: ObservableObject {
    @Published private(set) var folders: [ScanItem] = []
    @Published private(set) var scanningName: String?
    @Published private(set) var scannedCount = 0
    @Published private(set) var wasCanceled = false
    @Published var selection: ScanItem.ID?

    private var scanTask: Task<Void, Never>?
    private var scanID: UUID?

    var folder: ScanItem? { folders.last }
    var canGoBack: Bool { folders.count > 1 }
    var selectedItem: ScanItem? {
        guard let selection else { return nil }
        return folder?.children.first { $0.id == selection }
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
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

        if panel.runModal() == .OK, let url = panel.url {
            startScan(url)
        }
    }

    private func startScan(_ url: URL) {
        scanTask?.cancel()
        let id = UUID()
        scanID = id
        scannedCount = 0
        wasCanceled = false
        scanningName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        folders = []
        selection = nil

        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Both the traversal and sorting run off the main thread.
            // The scan ID keeps callbacks from a canceled scan out of the next scan.
            let result = try? FolderScanner().scan(url) { [weak self] count in
                Task { @MainActor [weak self] in
                    guard let self, self.scanID == id else { return }
                    self.scannedCount = max(self.scannedCount, count)
                }
            }
            guard let result else { return }
            await self?.finish(result, id: id)
        }
    }

    private func finish(_ result: ScanItem, id: UUID) {
        guard scanID == id else { return }
        folders = [result]
        scanningName = nil
        scanID = nil
        scanTask = nil
    }

    func cancel() {
        scanID = nil
        scanTask?.cancel()
        scanTask = nil
        scanningName = nil
        wasCanceled = true
    }

    func open(_ item: ScanItem) {
        guard item.kind == .folder else { return }
        selection = nil
        folders.append(item)
    }

    func goBack() {
        guard canGoBack else { return }
        selection = folders.removeLast().id
    }

    func showInFinder() {
        guard let item = selectedItem ?? folder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }
}
