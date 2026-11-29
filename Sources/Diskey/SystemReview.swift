import AppKit
import DiskeyCore
import SwiftUI

struct SystemReview: View {
    var onlyCleanup = false
    let openTrash: () -> Void
    let close: () -> Void
    @State private var report: SystemReport?
    @State private var selected = Set<URL>()
    @State private var location = ""
    @State private var count = 0
    @State private var generation = UUID()
    @State private var cleanupOnly = true
    @State private var pendingItems: [CleanupCandidate] = []
    @State private var confirmation = false
    @State private var moving = false
    @State private var outcome = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(onlyCleanup ? "Cleanup" : "System Data").font(.title.bold())
                Spacer()
                if report != nil {
                    Button("Scan Again") { restart() }
                }
                Button("Review Trash", action: openTrash)
                Button(report == nil ? "Cancel" : "Back", action: close)
            }
            if let report {
                Text("Sizes add up file lengths. Shared or compressed data can occupy less space on disk.")
                    .foregroundStyle(.secondary)
                if !onlyCleanup {
                    Toggle("Show only items available for cleanup", isOn: $cleanupOnly)
                    .toggleStyle(.checkbox)
                    .help("Hide system services and other storage outside Diskey’s recognized cleanup locations.")
                }
                if !outcome.isEmpty { Text(outcome).textSelection(.enabled) }
                List {
                    Section("Review for cleanup") {
                        if report.candidates.isEmpty {
                            Text("No recognized cleanup candidates found.")
                        }
                        ForEach(report.candidates) { candidate in
                            Toggle(isOn: Binding(get: { selected.contains(candidate.id) }, set: { checked in
                                if checked { selected.insert(candidate.id) }
                                else { selected.remove(candidate.id) }
                            })) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(candidate.item.name) · \(size(candidate.item.bytes))").bold()
                                    Text(candidate.explanation)
                                    Text(candidate.item.url.path).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    if !cleanupOnly {
                        Section("Storage by item · largest first") {
                            if report.findings.isEmpty { Text("No measured items in these locations.") }
                            ForEach(report.findings) { item in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(item.name)
                                        Text(item.url.path).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(size(item.bytes) + (item.isIncomplete ? " · Incomplete" : ""))
                                    Button("Show in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                    }
                                }
                            }
                        }
                    }
                    if !report.notes.isEmpty {
                        Section("Scan limits") {
                            ForEach(report.notes, id: \.self) { Text($0) }
                        }
                    }
                }
                HStack {
                    Text("\(report.candidates.count) cleanup folders · \(report.cleanupBytes.formatted()) bytes")
                    Spacer()
                    Button("Review Selected (\(selected.count))") {
                        review(report.candidates.filter { selected.contains($0.id) })
                    }
                    .disabled(selected.isEmpty)
                    Button("Delete All…") { review(report.candidates) }
                        .buttonStyle(.borderedProminent)
                        .disabled(report.candidates.isEmpty)
                }
            } else {
                Spacer()
                ProgressView().frame(maxWidth: .infinity)
                Text(location).lineLimit(2).frame(maxWidth: .infinity)
                Text("\(count.formatted()) items checked").frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding()
        .disabled(moving)
        .overlay { if moving { ProgressView("Moving selected items to Trash…").padding().background(.regularMaterial) } }
        .task(id: generation) { await discover() }
        .alert("Move \(pendingItems.count) cleanup folders to Trash?", isPresented: $confirmation) {
            Button("Cancel", role: .cancel) { pendingItems.removeAll() }
            Button("Move to Trash", role: .destructive) { moveReviewed(pendingItems) }
        } message: {
            let paths = pendingItems.map { "\($0.id.path) · \(size($0.item.bytes))" }
            Text((paths + ["To free up space, permanently delete these folders from Review Trash."]).joined(separator: "\n\n"))
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }

    private func restart() {
        selected.removeAll()
        report = nil
        count = 0
        location = ""
        generation = UUID()
    }

    @MainActor private func discover() async {
        let id = generation
        let worker = Task.detached(priority: .utility) {
            try SystemScan().discover(onlyCleanup: onlyCleanup) { path, total in
                Task { @MainActor in
                    guard generation == id, report == nil else { return }
                    location = path
                    count = total
                }
            }
        }
        await withTaskCancellationHandler {
            let result = try? await worker.value
            if !Task.isCancelled, generation == id { report = result }
        } onCancel: { worker.cancel() }
    }

    private func review(_ items: [CleanupCandidate]) {
        guard !items.isEmpty else { return }
        pendingItems = items
        confirmation = true
    }

    private func moveReviewed(_ items: [CleanupCandidate]) {
        pendingItems.removeAll()
        moving = true
        Task {
            let message = await Task.detached(priority: .userInitiated) {
                var moved = 0
                var failures: [String] = []
                for item in items {
                    do {
                        try SystemScan().moveToTrash(item)
                        moved += 1
                    } catch { failures.append("\(item.id.path): \(error.localizedDescription)") }
                }
                return (["Moved \(moved) of \(items.count) folders to Trash."] + failures).joined(separator: "\n")
            }.value
            outcome = message
            moving = false
            restart()
        }
    }
}
