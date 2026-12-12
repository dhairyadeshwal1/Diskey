import AppKit
import DiskeyCore
import SwiftUI

struct TrashReview: View {
    var embedded = false
    var didMutate: ([String]) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Trash.Item] = []
    @State private var loadError: String?
    @State private var denied = false
    @State private var notice: String?
    @State private var pending: Trash.Item?
    @State private var confirming = false
    @State private var busy = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "Trash", subtitle: "One last look before you let go.") {
                Button("Refresh") { reload() }.disabled(busy)
                if !embedded { Button("Done") { dismiss() }.disabled(busy) }
            }
            Text("Deleting an item here is permanent and cannot be undone.")
                .font(.callout).foregroundStyle(.secondary)
            if let notice { Text(notice).textSelection(.enabled) }
            if busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                VStack(spacing: 0) {
                    if denied {
                        QuietState(symbol: "lock.shield", title: "Allow Diskey to see your Trash", detail: "macOS keeps the Trash private. In Privacy & Security, open Full Disk Access, add Diskey and turn it on, then reopen Diskey.")
                        HStack(spacing: 12) {
                            Button("Open Privacy Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
                            }.buttonStyle(.borderedProminent)
                            Button("Show Diskey in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                                .help("Drag Diskey from this Finder window into the Full Disk Access list.")
                            Button("Open Trash in Finder") { openTrash() }
                        }.controlSize(.large).padding(.bottom, 32)
                    } else {
                        QuietState(symbol: "lock", title: "Trash isn’t available", detail: "Diskey couldn’t read your Trash. You can review it in Finder, or check the details below.")
                        Button("Open Trash in Finder") { openTrash() }.controlSize(.large).padding(.bottom, 32)
                    }
                    DisclosureGroup("Details") {
                        Text(loadError).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            } else if items.isEmpty {
                QuietState(symbol: "trash", title: "Your Trash is empty", detail: "Items you move to Trash will appear here for a final review.")
            } else {
                List(items) { item in
                    HStack {
                        Image(systemName: "doc").foregroundStyle(.secondary)
                        Text(item.url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(item.url.path)
                        Spacer()
                        Button("Delete Permanently…") {
                            pending = item
                            confirming = true
                        }
                        .accessibilityLabel("Delete \(item.url.lastPathComponent) permanently")
                    }
                }
            }
        }
        .padding(28)
        .frame(minWidth: 600, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        .interactiveDismissDisabled(busy)
        .onAppear { reload() }
        .alert("Permanently delete this item?", isPresented: $confirming, presenting: pending) { item in
            Button("Cancel", role: .cancel) { pending = nil }
            Button("Delete Permanently", role: .destructive) { reload(deleting: item) }
        } message: { item in
            Text("\(item.url.path)\n\nThis removes the item from Trash. You can’t undo this action.")
        }
    }

    private func openTrash() {
        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash"))
    }

    @MainActor private func reload(deleting item: Trash.Item? = nil) {
        pending = nil
        busy = true
        Task {
            let (updated, result) = await Task.detached(priority: .userInitiated) {
                let trash = Trash()
                var message: String?
                if let item {
                    do {
                        try trash.delete(item)
                        message = "Permanently deleted \(item.url.lastPathComponent)."
                    } catch {
                        message = "Couldn’t finish deleting \(item.url.lastPathComponent). \(error.localizedDescription)"
                    }
                }
                return (Result { try trash.items() }, message)
            }.value
            switch updated {
            case .success(let current):
                items = current
                loadError = nil
                denied = false
            case .failure(let error):
                items = []
                loadError = "Diskey couldn’t read your home Trash. \(error.localizedDescription)"
                let failure = error as NSError
                denied = (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError)
                    || (failure.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(failure.code))
            }
            if let item { didMutate([item.url.path]) }
            notice = result
            busy = false
        }
    }
}
