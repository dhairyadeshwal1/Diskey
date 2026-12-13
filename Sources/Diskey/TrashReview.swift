import AppKit
import DiskeyCore
import SwiftUI

struct TrashReview: View {
    var embedded = false
    var didMutate: ([String]) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Trash.Item] = []
    @State private var sizes: [URL: Int64] = [:]
    @State private var loadError: String?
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
            HStack {
                Text("Deleting an item here is permanent and cannot be undone.")
                Spacer()
                if !busy && !items.isEmpty {
                    Text("\(plural(items.count, "item")) · \(ByteCountFormatter.string(fromByteCount: sizes.values.reduce(0, +), countStyle: .file))")
                        .monospacedDigit()
                }
            }.font(.callout).foregroundStyle(.secondary)
            if let notice { Text(notice).textSelection(.enabled) }
            if busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                VStack(spacing: 0) {
                    QuietState(symbol: "lock", title: "Trash isn’t available", detail: "Diskey couldn’t read your Trash. You can review it in Finder, or check the details below.")
                    Button("Open Trash in Finder") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash"))
                    }.controlSize(.large).padding(.bottom, 32)
                    DisclosureGroup("Details") {
                        Text(loadError).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            } else if items.isEmpty {
                QuietState(symbol: "trash", title: "Your Trash is empty", detail: "Items you move to Trash will appear here for a final review.")
            } else {
                List(items) { item in
                    HStack(spacing: 10) {
                        FileIcon(url: item.url, size: 24)
                        Text(item.url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(item.url.path)
                        Spacer()
                        if let size = sizes[item.url] {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                            Image(systemName: "arrow.up.forward.square")
                        }.buttonStyle(.borderless).help("Show in Finder")
                            .accessibilityLabel("Show \(item.url.lastPathComponent) in Finder")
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

    @MainActor private func reload(deleting item: Trash.Item? = nil) {
        pending = nil
        busy = true
        Task {
            let (updated, result, measured) = await Task.detached(priority: .userInitiated) {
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
                let listed = Result { try trash.items() }
                var measured: [URL: Int64] = [:]
                for entry in (try? listed.get()) ?? [] {
                    // Allocated size reflects the space emptying Trash would free.
                    if let scan = try? FolderScanner().scan(entry.url, retainingLevels: 0, allocatedSize: true, sameVolumeOnly: true) {
                        measured[entry.url] = scan.bytes
                    }
                }
                return (listed, message, measured)
            }.value
            switch updated {
            case .success(let current):
                items = current
                sizes = measured
                loadError = nil
            case .failure(let error):
                items = []
                sizes = [:]
                loadError = "Diskey couldn’t read your home Trash. \(error.localizedDescription)"
            }
            if let item { didMutate([item.url.path]) }
            notice = result
            busy = false
        }
    }
}
