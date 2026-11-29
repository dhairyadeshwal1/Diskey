import DiskeyCore
import SwiftUI

struct ScanView: View {
    private enum StorageReview { case cleanup, systemData }

    @State private var storageReview: StorageReview?
    @State private var trashOpen = false
    @State private var commandText = ""
    @State private var macCommand: String?
    @StateObject private var model = ScanModel()

    var body: some View {
        Group {
            if let storageReview {
                SystemReview(onlyCleanup: storageReview == .cleanup, openTrash: openTrash) { self.storageReview = nil }
            } else if let macCommand {
                MacReview(initialCommand: macCommand, openCleanup: openCleanup, openTrash: openTrash) {
                    self.macCommand = nil
                }
            } else if let name = model.scanningName {
                VStack(spacing: 12) {
                    Text("Scanning \(name)").font(.title2)
                    ProgressView().controlSize(.large).accessibilityLabel("Scanning in progress")
                    Text("\(model.scannedCount.formatted()) items scanned")
                        .monospacedDigit()
                    Button("Cancel", action: model.cancel)
                        .keyboardShortcut(.cancelAction)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let folder = model.folder {
                results(for: folder)
            } else {
                VStack(spacing: 10) {
                    Text("Diskey").font(.largeTitle)
                    if model.wasCanceled {
                        Text("Scan canceled.").foregroundStyle(.secondary)
                    }
                    Button("Scan My Mac") { macCommand = "" }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                    Text("Search files, folders, and apps, then review what to move to Trash.")
                    Button("Find Cleanup Candidates", action: openCleanup)
                    Button("Scan System Data") { storageReview = .systemData }
                    Button("Review Trash", action: openTrash)
                    chooseButton.padding(.top, 12)
                    Text("Start with Downloads if you’re unsure")
                    Text("Scanning won’t change your files")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .top) {
            if macCommand == nil && storageReview == nil && model.scanningName == nil {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Type a command, e.g. delete YouTube or clean up my mac", text: $commandText)
                        .onSubmit(submitCommand)
                    Button("Run Command", action: submitCommand)
                        .disabled(commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
        }
        .onDisappear {
            if model.scanningName != nil { model.cancel() }
        }
        .sheet(isPresented: $trashOpen) { TrashReview() }
    }

    private func openTrash() { trashOpen = true }

    private func openCleanup() {
        macCommand = nil
        storageReview = .cleanup
    }

    private func submitCommand() {
        guard !commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if MacCommand(commandText) == .cleanup {
            openCleanup()
        } else {
            macCommand = commandText
        }
    }

    private var chooseButton: some View {
        Button("Choose Folder to Scan", action: model.chooseFolder)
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
                Button("Scan System Data") { storageReview = .systemData }
                chooseButton
            }
            .padding()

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
            HSplitView {
                if folder.children.isEmpty {
                    Text(emptyMessage(folder))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 330, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(folder.children, selection: $model.selection) { item in
                        row(item).tag(item.id)
                    }
                    .listStyle(.inset)
                    .id(folder.id)
                    .frame(minWidth: 330, maxWidth: .infinity, maxHeight: .infinity)
                }

                details(model.selectedItem ?? folder)
                    .frame(minWidth: 280, idealWidth: 320)
            }
        }
    }

    private func row(_ item: ScanItem) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon(item.kind))
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.name)
            Spacer(minLength: 8)
            Text(sizeLabel(item))
                .monospacedDigit()
                .lineLimit(1)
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

    private func icon(_ kind: ScanItem.Kind) -> String {
        switch kind {
        case .folder: return "folder"
        case .file: return "doc"
        case .symbolicLink: return "link"
        case .other: return "questionmark.square"
        }
    }
}
