import AppKit
import DiskeyCore
import SwiftUI

struct ApplicationsView: View {
    @ObservedObject var model: ApplicationsModel
    @State private var trashSelection: [EngineUninstallRecord] = []

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                PageHeading(title: "Applications", subtitle: "Remove an app. Review what it leaves behind.") {
                    HStack {
                        Button { model.showRecovery() } label: { Label("Recovery", systemImage: "clock.arrow.circlepath") }
                        Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    }.disabled(model.busy != nil)
                }
                if let busy = model.busy {
                    HStack(spacing: 10) { ProgressView().controlSize(.small); Text(busy).font(.callout).foregroundStyle(.secondary); Spacer(); if model.canCancel { Button("Cancel") { model.cancel() } } }
                } else if model.stale {
                    Label("Files changed. Refresh the app list or check the selected app again.", systemImage: "arrow.clockwise.circle").font(.callout).foregroundStyle(.secondary)
                }
                if let error = model.error { Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            }.padding(24)
            Divider()
            HSplitView {
                applicationList.frame(minWidth: 200, idealWidth: 245, maxWidth: 310)
                detail.frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { model.ensure() }
        .onDisappear { model.dismissReview() }
        .sheet(isPresented: Binding(get: { model.plan != nil }, set: { if !$0 { model.dismissReview() } })) { confirmation }
        .sheet(isPresented: Binding(get: { model.recovery != nil }, set: { if !$0 { model.recovery = nil } })) { recovery }

    }

    private var applicationList: some View {
        VStack(spacing: 0) {
            TextField("Search applications", text: $model.query).textFieldStyle(.roundedBorder).padding(12)
                .disabled(model.apps.isEmpty)
            List(selection: Binding(get: { model.focused }, set: { if let path = $0 { model.inspect(path) } })) {
                let removable = model.filteredApps.filter { !$0.protected }
                let builtIn = model.filteredApps.filter(\.protected)
                if !removable.isEmpty {
                    Section("Your Apps") { ForEach(removable) { applicationRow($0) } }
                }
                if !builtIn.isEmpty {
                    Section("Built into macOS") { ForEach(builtIn) { applicationRow($0) } }
                }
            }.listStyle(.inset).disabled(model.busy != nil)
            .overlay {
                if model.filteredApps.isEmpty && !model.query.isEmpty {
                    Text("No apps match “\(model.query)”").font(.callout).foregroundStyle(.secondary).padding()
                }
            }
            Text(plural(model.filteredApps.count, "application")).font(.caption).foregroundStyle(.secondary).padding(12)
        }
    }

    private func applicationRow(_ app: EngineApplication) -> some View {
        HStack(spacing: 10) {
            FileIcon(url: URL(fileURLWithPath: app.path), size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).lineLimit(1)
                Text(app.protected ? "Can’t be removed" : URL(fileURLWithPath: app.path).deletingLastPathComponent().path)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 4)
        .opacity(app.protected ? 0.6 : 1)
        .tag(app.path)
    }

    @ViewBuilder private var detail: some View {
        if let report = model.report {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 16) {
                            FileIcon(url: URL(fileURLWithPath: report.app.path), size: 56)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(report.app.name).font(.title2.weight(.semibold))
                                Text(report.app.bundleId).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                                Text(report.app.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            Spacer()
                            Button("Check Again") { model.inspect(report.app.path, refresh: true) }.disabled(model.busy != nil)
                        }
                        if report.running {
                            notice("Quit this app before removing it. An incomplete process check also keeps removal disabled.", symbol: "hand.raised")
                            Button("Quit App") { model.quitApp() }.disabled(model.busy != nil)
                        }
                        if let route = report.route { notice(route, symbol: "shippingbox") }
                        if report.app.protected { notice("This application is protected and cannot be removed here.", symbol: "lock.shield") }
                        Text("Caches and logs are selected when ownership is verified. Settings and app data may contain accounts, databases, or work you want to keep.")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach(report.candidates) { candidate in
                            candidateRow(candidate)
                            Divider()
                        }
                        if !report.issues.isEmpty {
                            DisclosureGroup(report.issues.count == 1 ? "1 location or check needs attention" : "\(report.issues.count) locations or checks need attention") {
                                ForEach(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                                    Text(issue).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                }
                            }
                        }
                        Text("Checks cover known Library locations and app identifiers. Files in custom folders, other user accounts, and privileged components may require the app’s own uninstaller.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(24)
                }
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.selected.isEmpty ? "Nothing selected" : "\(plural(model.selected.count, "item")) selected").font(.headline)
                        Text(model.selected.isEmpty ? "Select the app to review its removal." : "\(selectedSize(report)) to move to Recovery").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Review Removal…") { model.prepare() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canReview)
                }.padding(20)
            }
        } else if let receipt = model.receipt {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label(receipt.interrupted ? "Removal needs attention" : "Moved to Recovery", systemImage: receipt.interrupted ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.title2.weight(.semibold))
                    Text("Removed items remain recoverable. Disk space is freed only after you move them to Trash and empty it.").foregroundStyle(.secondary)
                    ForEach(receipt.records) { record in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.original).font(.callout).textSelection(.enabled)
                            Text(record.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                    if let preserved = receipt.preserved, !preserved.isEmpty {
                        DisclosureGroup(preserved.count == 1 ? "1 related item was kept" : "\(preserved.count) related items were kept") {
                            ForEach(preserved) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.path).font(.callout).textSelection(.enabled)
                                    Text(item.keptReason ?? "Not selected for removal").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                    Button("Open Recovery") { model.showRecovery() }.disabled(model.busy != nil)
                }.padding(28)
            }
        } else {
            VStack(spacing: 16) {
                Image(systemName: "square.grid.2x2").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                Text("Choose an application").font(.title2.weight(.semibold))
                Text("See its files, understand what’s shared,\nand decide what to remove.").multilineTextAlignment(.center).foregroundStyle(.secondary)
                if !model.issues.isEmpty {
                    DisclosureGroup("Application inventory has \(plural(model.issues.count, "issue"))") {
                        ScrollView { Text(model.issues.joined(separator: "\n")).font(.caption).textSelection(.enabled) }.frame(maxHeight: 150)
                    }.frame(maxWidth: 400)
                }
            }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func candidateRow(_ item: EngineUninstallCandidate) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle("Select \(item.path)", isOn: Binding(get: { model.selected.contains(item.path) }, set: { selected in
                if selected { model.selected.insert(item.path) } else { model.selected.remove(item.path) }
            })).labelsHidden().toggleStyle(.checkbox).disabled(!item.eligible || model.busy != nil || model.stale)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.title).font(.headline)
                    Spacer()
                    Text(item.measurement.complete ? formattedBytes(item.measurement.allocatedBytes) : "Size unavailable").font(.callout).foregroundStyle(.secondary)
                }
                Text(abbreviatedPath(item.path))
                    .font(.callout).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                Text(item.keptReason ?? item.evidence).font(.caption).foregroundStyle(item.eligible ? Color.secondary : Color.orange)
                if item.eligible && !item.recommended { Text(item.consequences).font(.caption).foregroundStyle(.secondary) }
            }
            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) } label: { Image(systemName: "arrow.up.forward.square") }
                .buttonStyle(.borderless).help("Reveal in Finder").accessibilityLabel("Reveal \(item.path) in Finder")
        }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Review Removal", systemImage: "shippingbox").font(.title2.weight(.semibold))
            Text("The following items will move to Diskey Recovery. Settings and app data can include personal work. Nothing else in this app’s results will be removed.").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.plan ?? []) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.path).font(.callout).textSelection(.enabled)
                            Text(item.consequences).font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                }
            }
            Text("Recovery does not free disk space. You can restore these items or move them to macOS Trash afterward.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { model.dismissReview() }.keyboardShortcut(.cancelAction)
                Button("Remove to Recovery", role: .destructive) { model.uninstall() }.buttonStyle(.borderedProminent).disabled(model.busy != nil)
            }
        }.padding(28).frame(width: 600, height: 470)
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("Uninstall Recovery", systemImage: "clock.arrow.circlepath").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { model.recovery = nil }.keyboardShortcut(.cancelAction).disabled(model.busy != nil)
            }
            Text("Restore never overwrites existing files. Items moved to Trash remain restorable here until they are removed from Trash.").foregroundStyle(.secondary)
            if let busy = model.busy { HStack { ProgressView().controlSize(.small); Text(busy).font(.callout) } }
            if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            if model.recovery?.isEmpty == true { Text("No applications have been removed with Diskey.").foregroundStyle(.secondary); Spacer() }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(recoveryBatches, id: \.self) { batch in
                        let records = (model.recovery ?? []).filter { $0.batch == batch }
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(records.first?.appName ?? "Application").font(.headline)
                                Spacer()
                                Button("Restore All") { model.recover(records) }.disabled(!records.contains(where: \.canRestore))
                                Button("Move to Trash…") { trashSelection = records.filter(\.canTrash) }.disabled(!records.contains(where: \.canTrash))
                            }
                            ForEach(records) { record in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(record.original).font(.callout).textSelection(.enabled)
                                        Text(record.detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if record.canRestore { Button("Restore") { model.recover([record]) } }
                                }
                            }
                        }
                        Divider()
                    }
                }.disabled(model.busy != nil)
            }
        }.padding(28).frame(width: 720, height: 530)
        .interactiveDismissDisabled(model.busy != nil)
        .alert("Move to Trash?", isPresented: Binding(get: { !trashSelection.isEmpty }, set: { if !$0 { trashSelection = [] } })) {
            Button("Cancel", role: .cancel) { trashSelection = [] }
            Button("Move to Trash", role: .destructive) {
                let items = trashSelection; trashSelection = []; model.recover(items, trash: true)
            }
        } message: { Text("These items will move to macOS Trash. Restore remains available here until they are removed from Trash. This does not empty Trash.") }
    }

    private var recoveryBatches: [String] { (model.recovery ?? []).reduce(into: [String]()) { if !$0.contains($1.batch) { $0.append($1.batch) } } }
    private func notice(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.callout).padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }
    private func selectedSize(_ report: EngineUninstallReport) -> String {
        formattedBytes(totalBytes(report.candidates.filter { model.selected.contains($0.path) }.map(\.measurement.allocatedBytes)))
    }
}
