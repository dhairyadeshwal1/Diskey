import AppKit
import DiskeyCore
import SwiftUI

struct MacReview: View {
    @ObservedObject var model: FileSearchModel
    let openCleanup: () -> Void
    @State private var limitsOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "File Search", subtitle: "Find files with your Mac’s existing search index.") {
                Button("Refresh", action: model.refresh)
                    .disabled(model.deep.scanning || model.preparing || model.moving)
            }
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search by name…", text: $model.text)
                    .textFieldStyle(.plain)
                    .onChange(of: model.text) { _ in model.queryChanged() }
                    .onSubmit { submit() }
                if !model.text.isEmpty {
                    Button { model.text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.borderless).accessibilityLabel("Clear search")
                }
                Button("Search", action: submit)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .card(radius: 10)
            HStack {
                if model.direct {
                    Text("Direct search · \(model.deep.scope?.path ?? "")")
                        .lineLimit(1).truncationMode(.middle).help(model.deep.scope?.path ?? "")
                    Button("Use Spotlight", action: model.useSpotlight)
                } else { Text("Spotlight · indexed locations") }
                Spacer()
                Button("Search Unindexed Locations…", action: model.chooseScope)
            }.font(.callout).foregroundStyle(.secondary)
            if model.deep.scanning { StatusRow(text: model.deep.progress, cancelTitle: "Cancel Scan") { model.deep.cancel() } }
            if model.direct {
                if let date = model.deep.scannedAt {
                    LastScanned(date: date, note: "File lengths" + (model.deep.stale ? (model.deep.scanning ? " · Updating" : " · Needs refresh") : ""))
                }
                if model.deep.cancelled { Notice(text: "Scan canceled. Any previous results are from the earlier scan.") }
                if let error = model.deep.error { Notice(text: error, symbol: "exclamationmark.triangle", tint: .orange) }
                if let index = model.deep.value, !index.limits.isEmpty {
                    Button("Scan limits (\(index.limits.count))") { limitsOpen = true }
                }
            }
            if let notice = model.notice { Notice(text: notice) }
            if model.moving { StatusRow(text: "Moving to Trash…") }
            if model.preparing { StatusRow(text: "Checking item…", cancel: model.cancelReview) }
            if model.searching { StatusRow(text: "Searching…") }
            if let error = model.error { Notice(text: error, symbol: "exclamationmark.triangle", tint: .orange) }
            if model.items.isEmpty {
                QuietState(symbol: "magnifyingglass", title: emptyTitle,
                    detail: model.text.isEmpty ? "Search for a file, folder, or app. Choose a folder for a deeper filesystem search." : "Try another name or search a folder directly. Results include only locations this search can access.")
            } else {
                List(model.items, selection: $model.selection) { item in
                    HStack(spacing: 12) {
                        FileIcon(url: item.url, size: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.url.lastPathComponent).fontWeight(.medium)
                            Text(abbreviatedPath(item.url.path)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(item.url.path)
                        }
                        Spacer()
                        Text(item.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                            .foregroundStyle(.secondary).monospacedDigit()
                        RevealButton(url: item.url)
                        Button("Review…") { model.prepare(item) }.disabled(model.preparing || model.moving)
                    }.padding(.vertical, 4).tag(item.id).id(item.id)
                }
                .cardList()
                .background(RememberScroll(offset: Binding(get: { model.scrollOffset }, set: { model.scrollOffset = $0 })))
                if model.canShowMore {
                    Button("Show more (\(model.items.count) of \(model.total))", action: model.showMore)
                }
            }
            Text("Search sizes are file lengths, not reclaimable disk space. Every removal requires a fresh check.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(28)
        .onAppear { model.resume() }
        .onDisappear { model.cancelReview() }
        .sheet(isPresented: $limitsOpen) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Skipped or unreadable locations").font(.headline)
                List(model.deep.value?.limits ?? [], id: \.self) { Text($0).font(.callout).textSelection(.enabled) }.cardList()
                HStack { Spacer(); Button("Done") { limitsOpen = false }.keyboardShortcut(.defaultAction) }
            }.padding(20).frame(width: 540, height: 360)
        }
        .alert("Move this item to Trash?", isPresented: Binding(get: { model.review != nil }, set: { if !$0 { model.cancelReview() } })) {
            Button("Cancel", role: .cancel, action: model.cancelReview)
            Button("Move to Trash", role: .destructive, action: model.moveReviewedItem)
        } message: {
            Text(model.review.map { "\($0.url.path)\n\(ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file)) · measured file lengths\n\nThe item will be checked again before moving." } ?? "")
        }
    }

    private var emptyTitle: String {
        if model.error != nil { return "Search couldn’t finish" }
        if model.text.isEmpty { return "What are you looking for?" }
        if model.searching { return "Looking for matches" }
        if model.direct && model.deep.scanning { return "Reading this folder" }
        return model.direct ? "No matches in the scanned results" : "No indexed matches"
    }

    private func submit() {
        if MacCommand(model.text) == .cleanup { openCleanup() }
        else { model.submit() }
    }
}
