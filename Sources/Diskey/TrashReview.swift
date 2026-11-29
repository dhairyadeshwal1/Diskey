import AppKit
import DiskeyCore
import SwiftUI

struct TrashReview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Trash.Item] = []
    @State private var loadError: String?
    @State private var notice: String?
    @State private var pending: Trash.Item?
    @State private var confirming = false
    @State private var busy = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review Trash").font(.title2.bold())
                Spacer()
                Button("Refresh") { reload() }.disabled(busy)
                Button("Done") { dismiss() }.disabled(busy)
            }
            if let notice { Text(notice).textSelection(.enabled) }
            if busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(loadError)
                    Text("You can open Trash in Finder and use Delete Immediately on the item you choose.")
                        .foregroundStyle(.secondary)
                    Button("Open Trash in Finder") { NSWorkspace.shared.open(URL.trashDirectory) }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else if items.isEmpty {
                Text("Your home Trash is empty.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { item in
                    HStack {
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
        .padding()
        .frame(width: 620, height: 420)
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
            case .failure(let error):
                items = []
                loadError = "Diskey couldn’t read your home Trash. \(error.localizedDescription)"
            }
            notice = result
            busy = false
        }
    }
}
