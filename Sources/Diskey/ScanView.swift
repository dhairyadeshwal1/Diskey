import AppKit
import DiskeyCore
import SwiftUI

struct ScanView: View {
    @ObservedObject var model: ScanModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHeading(title: "Space Explorer", subtitle: "Follow the space, one folder at a time.") {
                Button("Startup Disk") { model.startScan(URL(fileURLWithPath: "/System/Volumes/Data")) }
                Button("Refresh", action: model.refreshFolder).disabled(model.scope == nil || model.scanning)
                Button("Choose Folder…", action: model.chooseFolder)
                    .buttonStyle(.borderedProminent)
            }.padding([.horizontal, .top], 28)
            if model.scanning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.progress)
                    Spacer()
                    Button("Cancel", action: model.cancel)
                }.padding(.horizontal, 28)
            }
            if let date = model.scannedAt {
                LastScanned(date: date, note: model.stale ? "Needs refresh" : nil).padding(.horizontal, 28)
            }
            if let error = model.error { Text(error).padding(.horizontal, 28) }
            if model.cancelled { Text("Scan canceled. Previous results, if any, are retained.").padding(.horizontal, 28) }
            if let folder = model.folder {
                results(for: folder)
            } else {
                VStack(spacing: 0) {
                    QuietState(symbol: "folder", title: model.scanning ? "Measuring this folder" : model.cancelled ? "Scan canceled" : "Every folder tells a story", detail: model.scanning ? "You can keep using Diskey while this scan runs." : "Choose a folder to see its largest files and subfolders. Downloads is a good place to start.")
                    Button("Choose Folder…", action: model.chooseFolder)
                        .controlSize(.large).padding(.bottom, 48)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func results(for folder: ScanItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(action: model.goBack) {
                    Label("Back", systemImage: "chevron.left")
                }
                .disabled(!model.canGoBack)
                .keyboardShortcut("[", modifiers: .command)

                Button("Show in Finder", action: model.showInFinder)
                    .keyboardShortcut("r", modifiers: .command)
                Spacer()

            }
            .padding()

            if model.folders.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(model.folders.enumerated()), id: \.offset) { index, crumb in
                            if index > 0 {
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            }
                            Button(crumb.name) { model.goBack(to: index) }
                                .buttonStyle(.borderless).font(.callout)
                                .foregroundStyle(index == model.folders.count - 1 ? Color.primary : Color.secondary)
                                .disabled(index == model.folders.count - 1)
                        }
                    }
                }.padding(.horizontal).padding(.bottom, 6)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(folder.name)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(sizeLabel(folder)).monospacedDigit()
            }
            .padding(.horizontal)

            Text("Sizes add up file lengths. The space you could recover may differ.")
                .foregroundStyle(.secondary)
                .padding(.horizontal)
                .padding(.vertical, 6)

            if let issue = folder.issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .padding([.horizontal, .bottom])
            } else if folder.isIncomplete {
                Label("Some items couldn’t be measured. Open an incomplete folder or select an item for details.",
                      systemImage: "exclamationmark.triangle")
                    .padding([.horizontal, .bottom])
            }

            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    if folder.children.isEmpty {
                        Text(emptyMessage(folder))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 330, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List(folder.children, selection: $model.selection) { item in
                            row(item, parentBytes: folder.bytes).tag(item.id)
                        }
                        .listStyle(.inset)
                        .background(RememberScroll(offset: Binding(get: { model.scrollOffsets[folder.url] ?? 0 }, set: { model.scrollOffsets[folder.url] = $0 })))
                        .id(folder.id)
                        .frame(minWidth: 330, maxWidth: .infinity, maxHeight: .infinity)
                    }

                    Divider()
                    details(model.selectedItem ?? folder)
                        .frame(minWidth: 240, idealWidth: 280, maxWidth: 300)
                }.frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    private func row(_ item: ScanItem, parentBytes: Int64) -> some View {
        let share = parentBytes > 0 ? min(1, max(0, Double(item.bytes) / Double(parentBytes))) : 0
        return HStack(spacing: 8) {
            Image(systemName: icon(item.kind))
                .foregroundStyle(item.kind == .folder ? Color.accentColor : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(item.name)
                .padding(.vertical, 5)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.name)
            Spacer(minLength: 8)
            if share > 0 {
                ShareBar(share: share)
                    .frame(width: 70, height: 6)
                    .help(share.formatted(.percent.precision(.fractionLength(0...1))) + " of this folder")
                    .accessibilityHidden(true)
            }
            Text(sizeLabel(item))
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 72, alignment: .trailing)
            if item.kind == .folder {
                Button {
                    model.open(item)
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open \(item.name)")
                .help("Open \(item.name)")
            } else {
                Color.clear.frame(width: 24)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private func details(_ item: ScanItem) -> some View {
        let explanation = ItemExplanation(item: item)
        return ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text(item.name).font(.headline)
                    .accessibilityAddTraits(.isHeader)
                section("What is this?", explanation.description)
                if let match = explanation.match {
                    section("Why Diskey matched it", match)
                }
                section("What happens if I remove it?", explanation.removal)
                if let issue = item.issue {
                    section("Scan issue", issue)
                } else if item.isIncomplete {
                    section("Scan issue", "This total is incomplete because some contents couldn’t be measured.")
                } else if item.kind == .symbolicLink {
                    section("Scan note", "Diskey skipped the linked location.")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Details").font(.headline)
                    Text(item.url.path)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if model.selectedItem?.kind == .folder {
                    Button("Open Folder") { model.open(item) }
                        .keyboardShortcut(.return, modifiers: [])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .id(item.id)
    }

    private func section(_ title: String, _ content: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            Text(content).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func emptyMessage(_ item: ScanItem) -> String {
        if item.issue != nil { return "No contents could be listed." }
        if item.kind != .folder { return "There are no folder contents to show." }
        return "This folder is empty."
    }

    private func sizeLabel(_ item: ScanItem) -> String {
        if item.kind == .symbolicLink { return "Link skipped" }
        if item.kind == .other && !item.isIncomplete { return "Not counted" }
        let size = item.bytes == 0 ? "0 bytes" :
            ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .decimal)
        return item.isIncomplete ? "\(size) · Incomplete" : size
    }

    private struct ShareBar: View {
        let share: Double
        var body: some View {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.accentColor.opacity(0.75))
                        .frame(width: max(2, proxy.size.width * share))
                }
            }
        }
    }

    private func icon(_ kind: ScanItem.Kind) -> String {
        switch kind {
        case .folder: return "folder"
        case .file: return "doc"
        case .symbolicLink: return "link"
        case .other: return "questionmark.square"
        }
    }
}
