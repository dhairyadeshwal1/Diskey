import AppKit
import DiskeyCore
import SwiftUI

struct MacReview: View {
    let initialCommand: String
    let close: () -> Void
    @State private var text = ""
    @State private var command = MacCommand.overview
    @State private var index: MacIndex?
    @State private var scanID = UUID()
    @State private var searchID = UUID()
    @State private var progress = ""
    @State private var checked = 0
    @State private var matches: [DiskMatch] = []
    @State private var total = 0
    @State private var limit = 100
    @State private var searching = false
    @State private var limitsOpen = false
    @State private var pending: [Target] = []
    @State private var confirming = false
    @State private var busy = false
    @State private var activity: [String] = []
    @State private var scanError: String?

    private enum Target {
        case item(DiskMatch), cleanup(CleanupCandidate)
        var url: URL {
            switch self {
            case .item(let match): return match.url
            case .cleanup(let candidate): return candidate.id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Scan My Mac").font(.title2.bold())
                Spacer()
                if index != nil || scanError != nil {
                    Button("Scan Again") { rescan() }
                }
                Button(index == nil && scanError == nil ? "Cancel" : "Back", action: close)
            }
            HStack {
                TextField("Type delete YouTube, a filename, or clean up my mac", text: $text)
                    .onSubmit { submit() }
                Button("Search") { submit() }
                Button("Review Cleanup") {
                    text = "clean up my mac"
                    submit()
                }
            }
            if !activity.isEmpty {
                Text(activity.joined(separator: "\n")).textSelection(.enabled)
            }
            if let index {
                HStack {
                    Text("\(index.count.formatted()) items indexed · File lengths")
                    Spacer()
                    Button("Scan limits (\(index.limits.count))") { limitsOpen = true }
                }.foregroundStyle(.secondary)
                HStack {
                    Text("\(index.cleanup.candidates.count) cleanup folders · \(index.cleanup.cleanupBytes.formatted()) bytes")
                    Spacer()
                    Button("Delete All…") {
                        text = "clean up my mac"
                        submit()
                        review(index.cleanup.candidates.map(Target.cleanup))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(index.cleanup.candidates.isEmpty)
                }
                Text("Sizes add up file lengths. Shared or compressed data can occupy less space on disk.")
                    .font(.caption).foregroundStyle(.secondary)
                if command == .cleanup {
                    Text("Review cleanup folders").font(.headline)
                    if index.cleanup.candidates.isEmpty { Text("No recognized cleanup candidates found.") }
                    List(index.cleanup.candidates) { candidate in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(candidate.item.name) · \(size(candidate.item.bytes))").bold()
                                Text(candidate.explanation)
                                Text(candidate.id.path).font(.caption)
                            }
                            Spacer()
                            Button("Review…") { review([.cleanup(candidate)]) }
                        }
                    }
                } else {
                    Text(command == .overview ? "Storage by top-level item" : "Which item did you mean?")
                        .font(.headline)
                    if searching { ProgressView("Searching scanned names…") }
                    else if case .search("") = command { Text("Enter a file, folder, or app name after the command.") }
                    else if matches.isEmpty { Text("No matching names in the accessible scan results.") }
                    List(matches) { match in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(match.url.lastPathComponent).bold()
                                Text(match.url.path).font(.caption).textSelection(.enabled)
                            }
                            Spacer()
                            Text(size(match.bytes) + (match.incomplete ? " · Incomplete" : ""))
                                .help("\(match.bytes.formatted()) measured bytes")
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([match.url]) }
                            if match.canTrash {
                                Button("Review…") { review([.item(match)]) }
                            } else { Text("View only").foregroundStyle(.secondary) }
                        }
                    }
                    if matches.count < total {
                        Button("Show more (\(matches.count) of \(total))") {
                            limit += 100
                            searchID = UUID()
                        }
                    }
                }
            } else if let scanError {
                Text(scanError)
            } else {
                ProgressView("Reading names and sizes on the startup disk…")
                Text("\(checked.formatted()) items checked").monospacedDigit()
                Text(progress).lineLimit(2).truncationMode(.middle)
                Text("Diskey will show skipped locations and ask before moving any files.").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding()
        .disabled(busy)
        .onAppear { text = initialCommand; command = MacCommand(initialCommand) }
        .task(id: scanID) { await scan() }
        .task(id: searchID) { await search() }
        .sheet(isPresented: $limitsOpen) {
            VStack(alignment: .leading) {
                Text("Skipped or unreadable locations").font(.headline)
                Text("Diskey skips symbolic link targets, attached volumes and alternate system mounts.")
                List(index?.limits ?? [], id: \.self) { Text($0).textSelection(.enabled) }
                Button("Done") { limitsOpen = false }
            }.padding().frame(width: 540, height: 360)
        }
        .alert("Move \(pending.count) item(s) to Trash?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) { pending = [] }
            Button("Move to Trash", role: .destructive) { move(pending) }
        } message: {
            Text((pending.map { target in
                switch target {
                case .cleanup(let candidate): return "\(candidate.id.path) · \(candidate.item.bytes.formatted()) bytes\n\(candidate.explanation)"
                case .item(let match): return "\(match.url.path) · \(match.bytes.formatted()) bytes"
                }
            } + ["Space becomes available after you empty Trash."]).joined(separator: "\n\n"))
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }

    private func submit() {
        command = MacCommand(text)
        limit = 100
        matches = []
        total = 0
        searching = true
        searchID = UUID()
    }

    private func rescan() {
        index = nil
        checked = 0
        progress = ""
        scanError = nil
        matches = []
        total = 0
        scanID = UUID()
    }

    @MainActor private func scan() async {
        let generation = scanID
        let worker = Task.detached(priority: .utility) {
            var snapshot = MacIndex()
            try snapshot.scan { count, path in
                Task { @MainActor in
                    if scanID == generation && index == nil {
                        checked = count
                        progress = path
                    }
                }
            }
            return snapshot
        }
        await withTaskCancellationHandler {
            do {
                let snapshot = try await worker.value
                guard !Task.isCancelled, generation == scanID else { return }
                index = snapshot
                searchID = UUID()
            } catch {
                if !Task.isCancelled { scanError = "Scan stopped. \(error.localizedDescription)" }
            }
        } onCancel: { worker.cancel() }
    }

    @MainActor private func search() async {
        guard let index else { return }
        let query = command
        let maximum = limit
        let worker = Task.detached(priority: .userInitiated) { try index.matches(query, limit: maximum) }
        await withTaskCancellationHandler {
            if let batch = try? await worker.value, !Task.isCancelled {
                matches = batch.items
                total = batch.total
                searching = false
            }
        } onCancel: { worker.cancel() }
    }

    private func review(_ targets: [Target]) {
        pending = targets
        confirming = !targets.isEmpty
    }

    @MainActor private func move(_ targets: [Target]) {
        guard let index else { return }
        busy = true
        activity = []
        Task {
            for target in targets {
                let url = target.url
                activity.append("Checking \(url.path) before moving it to Trash…")
                if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.path == url.path }) {
                    activity[activity.count - 1] = "Skipped \(url.path). Quit the app first."
                    continue
                }
                let message = await Task.detached(priority: .userInitiated) {
                    do {
                        switch target {
                        case .item(let match): try index.trash(match)
                        case .cleanup(let candidate): try SystemScan().moveToTrash(candidate)
                        }
                        return "Moved to Trash: \(url.path)"
                    } catch { return "Skipped \(url.path). \(error.localizedDescription)" }
                }.value
                activity[activity.count - 1] = message
            }
            busy = false
            pending = []
            rescan()
        }
    }
}
