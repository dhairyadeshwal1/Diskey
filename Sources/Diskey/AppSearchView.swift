import AppKit
import DiskeyCore
import SwiftUI

struct AppSearchView: View {
    let command: String
    @Environment(\.dismiss) private var dismiss
    @State private var result: AppSearchResult?
    @State private var pending: InstalledApp?
    @State private var confirm = false
    @State private var moving = false
    @State private var message = ""
    @State private var refresh = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Apps matching “\(AppSearch.name(in: command))”").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !message.isEmpty { Text(message) }
            if let result {
                if result.matches.isEmpty {
                    Text("No removable app found in Applications or your personal Applications folder.")
                    Text("A website you visit in a browser may have no installed app.").foregroundStyle(.secondary)
                } else {
                    List(result.matches) { app in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(app.name).bold()
                                Text(app.url.path).font(.caption).textSelection(.enabled)
                            }
                            Spacer()
                            Button("Move to Trash…") {
                                pending = app
                                confirm = true
                            }
                        }.padding(.vertical, 4)
                    }
                }
                if !result.unreadable.isEmpty { Text("Some locations couldn’t be read.").foregroundStyle(.secondary) }
            } else { ProgressView("Finding installed apps…") }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 270)
        .disabled(moving)
        .interactiveDismissDisabled(moving)
        .task(id: refresh) {
            let worker = Task.detached(priority: .utility) { try AppSearch().search(command) }
            await withTaskCancellationHandler {
                let found = try? await worker.value
                if !Task.isCancelled { result = found }
            } onCancel: { worker.cancel() }
        }
        .alert("Move \(pending?.name ?? "app") to Trash?", isPresented: $confirm, presenting: pending) { app in
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { move(app) }
        } message: { app in
            Text("\(app.url.path)\n\nThis moves the installed app to Trash. Its documents and separately stored settings stay on your Mac.")
        }
    }

    private func move(_ app: InstalledApp) {
        if NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path
        }) {
            message = "Quit \(app.name), then try again."
            return
        }
        moving = true
        Task {
            let feedback = await Task.detached(priority: .userInitiated) {
                do {
                    try AppSearch().moveToTrash(app)
                    return "Moved \(app.name) to Trash."
                } catch { return "Couldn’t move \(app.name). \(error.localizedDescription)" }
            }.value
            message = feedback
            moving = false
            result = nil
            refresh = UUID()
        }
    }
}
