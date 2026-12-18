import DiskeyCore
import SwiftUI

struct LeftoversView: View {
    @ObservedObject var model: LeftoversModel
    @State private var expanded = Set<String>()
    @State private var issuesOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeading(title: "Leftovers", subtitle: "Files left behind by apps you’ve already removed.") {
                Button { model.scan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                    .disabled(model.busy != nil).keyboardShortcut("r")
            }
            if let busy = model.busy {
                StatusRow(text: busy, cancel: model.canCancel ? { model.cancel() } : nil)
            } else if let date = model.scannedAt, model.receipt == nil {
                LastScanned(date: date, note: model.stale ? "Needs refresh" : nil)
            }
            if let error = model.error { Notice(text: error, symbol: "exclamationmark.triangle", tint: .orange) }
            if let receipt = model.receipt {
                receiptView(receipt)
            } else if let report = model.report {
                if report.groups.isEmpty {
                    QuietState(symbol: report.issues.isEmpty ? "checkmark.circle" : "questionmark.circle",
                               title: report.issues.isEmpty ? "No leftovers found" : "Leftovers couldn’t be checked",
                               detail: report.issues.isEmpty ? "Apps you removed didn’t leave anything behind in your Library." : (report.issues.last ?? ""))
                } else {
                    results(report)
                }
            } else if model.busy == nil {
                QuietState(symbol: "app.dashed", title: "Find what removed apps left behind",
                           detail: "Diskey looks for settings, caches and data whose app is no longer on this Mac.")
                HStack { Spacer(); Button("Scan for Leftovers") { model.scan() }.buttonStyle(.borderedProminent).controlSize(.large); Spacer() }
            } else {
                Spacer()
            }
        }
        .padding(28)
        .onAppear { model.ensure() }
        .sheet(isPresented: Binding(get: { model.plan != nil }, set: { if !$0 { model.dismissReview() } })) { planSheet }
    }

    private func results(_ report: EngineLeftoverReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            List {
                if !model.removable.isEmpty {
                    Section("Removed Apps") { ForEach(model.removable) { row($0) } }
                }
                if !model.kept.isEmpty {
                    Section("Kept to Be Safe") { ForEach(model.kept) { row($0) } }
                }
            }.cardList()
            if !report.issues.isEmpty {
                DisclosureGroup("\(plural(report.issues.count, "place")) couldn’t be checked", isExpanded: $issuesOpen) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(report.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 90)
                }.font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.selectedGroups.isEmpty ? "Nothing selected" : "\(plural(model.selectedGroups.count, "app")) selected · \(formattedBytes(model.selectedBytes))")
                        .font(.headline).monospacedDigit()
                    Text("Removed files go to Recovery first, so you can put them back.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !model.removable.isEmpty {
                    Button(model.selectedGroups.count == model.removable.count ? "Deselect All" : "Select All") { model.toggleAll() }
                        .keyboardShortcut("a").disabled(model.busy != nil)
                }
                Button("Review and Remove…") { model.prepare() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canReview)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .card()
        }
    }

    private func row(_ group: EngineLeftoverGroup) -> some View {
        let open = expanded.contains(group.id)
        let removable = !group.removable.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Toggle("", isOn: Binding(get: { model.selected.contains(group.id) }, set: { _ in model.toggle(group) }))
                    .labelsHidden().disabled(!removable || model.busy != nil)
                    .accessibilityLabel("Select leftovers from \(group.name)")
                Image(systemName: "app.dashed").font(.system(size: 24)).foregroundStyle(.secondary).frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.name).fontWeight(.medium)
                    Text(group.keptReason ?? "\(group.bundleId) · \(plural(group.candidates.count, "item"))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if group.seenInstalled {
                    Text("Removed app").font(.caption).padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule()).foregroundStyle(.green)
                        .help("Diskey saw this app installed earlier, and it is no longer on this Mac.")
                }
                Text(formattedBytes(totalBytes(group.candidates.map(\.measurement.logicalBytes)))).monospacedDigit().foregroundStyle(.secondary)
                Button { if open { expanded.remove(group.id) } else { expanded.insert(group.id) } } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold)).frame(width: 14)
                }.buttonStyle(.borderless).help(open ? "Hide files" : "Show files")
                    .accessibilityLabel(open ? "Hide files from \(group.name)" : "Show files from \(group.name)")
            }
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(group.candidates) { item in
                        HStack(spacing: 10) {
                            FileIcon(url: URL(fileURLWithPath: item.path), size: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(abbreviatedPath(item.path)).font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                Text(item.eligible ? item.title : "\(item.title) · Kept: \(item.keptReason ?? "needs review")")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 8)
                            Text(formattedBytes(item.measurement.logicalBytes)).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                            RevealButton(url: URL(fileURLWithPath: item.path))
                        }
                    }
                }.padding(.leading, 66)
            }
        }.padding(.vertical, 4)
    }

    private var planSheet: some View {
        let items = model.plan ?? []
        return VStack(alignment: .leading, spacing: 14) {
            Text("Remove \(plural(items.count, "leftover item"))?").font(.title2.bold())
            Text("They’ll move to Diskey’s Recovery, so you can put them back. Space is freed once you move them to the Trash and empty it.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(items) { item in
                HStack(spacing: 10) {
                    FileIcon(url: URL(fileURLWithPath: item.path), size: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(abbreviatedPath(item.path)).lineLimit(1).truncationMode(.middle)
                        Text(item.title).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(formattedBytes(item.measurement.logicalBytes)).monospacedDigit().foregroundStyle(.secondary)
                }.padding(.vertical, 2)
            }.cardList()
            HStack {
                Text("Total \(formattedBytes(totalBytes(items.map(\.measurement.logicalBytes))))").font(.headline).monospacedDigit()
                Spacer()
                Button("Cancel", role: .cancel) { model.dismissReview() }.keyboardShortcut(.cancelAction)
                Button("Move to Recovery") { model.remove() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 640, height: 460)
    }

    private func receiptView(_ receipt: EngineUninstallReceipt) -> some View {
        let moved = receipt.records.filter { $0.state == "removed" }
        let trashed = receipt.records.filter { $0.state == "trashed" }
        let restored = receipt.records.filter { $0.state == "restored" }
        let kept = receipt.records.filter { !["removed", "trashed", "restored"].contains($0.state) }
        let title = !moved.isEmpty ? "\(plural(moved.count, "item")) moved to Recovery"
            : !trashed.isEmpty ? "\(plural(trashed.count, "item")) moved to the Trash"
            : !restored.isEmpty ? "Everything was put back" : "Nothing was removed"
        let detail = !moved.isEmpty ? "Nothing is deleted yet. Move them to the Trash to free the space, or put them back."
            : !trashed.isEmpty ? "Empty the Trash in Finder to free the space."
            : !restored.isEmpty ? "The files are back where they were." : "The files were kept because something changed."
        return VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: moved.isEmpty && trashed.isEmpty ? "arrow.uturn.backward.circle" : "checkmark.circle.fill")
                .font(.title3.weight(.semibold)).foregroundStyle(moved.isEmpty && trashed.isEmpty ? Color.secondary : Color.green)
            Text(detail).foregroundStyle(.secondary)
            if !kept.isEmpty {
                Notice(text: "\(plural(kept.count, "item")) stayed where \(kept.count == 1 ? "it was" : "they were"): \(kept.first?.detail ?? "")", symbol: "exclamationmark.triangle", tint: .orange)
            }
            List(receipt.records) { record in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(abbreviatedPath(record.original)).lineLimit(1).truncationMode(.middle)
                        Text("\(record.appName) · \(stateTitle(record.state))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }.padding(.vertical, 2)
            }.cardList()
            HStack {
                Button("Put Back") { model.recover(trash: false) }.disabled(model.busy != nil || !receipt.records.contains(where: \.canRestore))
                Button("Move to Trash") { model.recover(trash: true) }.disabled(model.busy != nil || moved.isEmpty)
                Spacer()
                Button("Done") { model.finish() }.buttonStyle(.borderedProminent).disabled(model.busy != nil)
            }
        }
    }

    private func stateTitle(_ state: String) -> String {
        switch state {
        case "removed": return "In Recovery"
        case "trashed": return "In the Trash"
        case "restored": return "Put back"
        case "kept": return "Kept"
        default: return "Needs review"
        }
    }
}
