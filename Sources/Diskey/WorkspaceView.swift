import AppKit
import SwiftUI

private enum Destination: String, CaseIterable, Identifiable {
    case overview, applications, cleanup, systemData, explorer, duplicates, search, trash
    var id: String { rawValue }
    var title: String {
        switch self {
        case .applications: return "Applications"
        case .overview: return "Overview"
        case .cleanup: return "Cleanup"
        case .systemData: return "System Data"
        case .explorer: return "Space Explorer"
        case .duplicates: return "Duplicate Files"
        case .search: return "File Search"
        case .trash: return "Trash"
        }
    }
    var symbol: String {
        switch self {
        case .applications: return "square.grid.2x2"
        case .overview: return "internaldrive"
        case .cleanup: return "sparkles"
        case .systemData: return "externaldrive"
        case .explorer: return "folder"
        case .duplicates: return "doc.on.doc"
        case .search: return "doc.text.magnifyingglass"
        case .trash: return "trash"
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var session: DiskeySession
    @State private var destination: Destination? = .overview
    @AppStorage("appearance") private var appearance = "system"

    var body: some View {
        NavigationSplitView {
            List(selection: $destination) {
                Section("Your Mac") {
                    navigationRow(.overview)
                    navigationRow(.cleanup)
                    navigationRow(.systemData)
                    navigationRow(.applications)
                }
                Section("Files") {
                    navigationRow(.explorer)
                    navigationRow(.duplicates)
                    navigationRow(.search)
                    navigationRow(.trash)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Diskey")
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 260)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 7) {
                    Divider()
                    Label("On your Mac. In your control.", systemImage: "lock.shield")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 9)
                }.padding(.horizontal, 16)
            }
        } detail: {
            GeometryReader { _ in
                ZStack {
                    switch destination ?? .overview {
                    case .overview:
                        OverviewView { destination = $0 }
                    case .applications:
                        ApplicationsView(model: session.applications)
                    case .cleanup:
                        EngineReview(model: session.cleanup)
                    case .systemData:
                        SystemReview(openCleanup: { destination = .cleanup }, openTrash: { destination = .trash }, close: { destination = .overview }, model: session.storage)
                    case .explorer:
                        ScanView(model: session.explorer)
                    case .duplicates:
                        DuplicatesView(model: session.duplicates)
                    case .search:
                        MacReview(model: session.search, openCleanup: { destination = .cleanup })
                    case .trash:
                        TrashReview(embedded: true, didMutate: { session.filesChanged($0) })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle((destination ?? .overview).title)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { destination = .search } label: {
                        Label("Search Files", systemImage: "magnifyingglass")
                    }.help("Search files on your Mac (⌘F)").keyboardShortcut("f")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .preferredColorScheme(appearance == "system" ? nil : appearance == "dark" ? .dark : .light)
    }

    private func navigationRow(_ item: Destination) -> some View {
        Label {
            Text(item.title)
        } icon: {
            Image(systemName: item.symbol)
        }
        .padding(.vertical, 5)
        .listItemTint(.accentColor)
        .tag(item)
    }
}

private struct OverviewView: View {
    let navigate: (Destination) -> Void
    @State private var volumeName = "Startup Disk"
    @State private var capacity: Int64?
    @State private var free: Int64?
    @State private var capacityError: String?
    @State private var refreshing = false
    @State private var refreshID = UUID()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeading(title: "A little more room.", subtitle: "Understand your storage. Make space for what matters.") {
                    EmptyView()
                }
                diskSummary
                Divider()
                HStack(alignment: .center, spacing: 24) {
                    VStack(alignment: .leading, spacing: 9) {
                        Label("Start with a closer look", systemImage: "sparkles")
                            .font(.title2.weight(.semibold))
                        Text("Find recognized caches and possible app leftovers.\nReview each item before making any changes.")
                            .foregroundStyle(.secondary).lineSpacing(3)
                    }
                    Spacer(minLength: 0)
                    Button("Review Cleanup") { navigate(.cleanup) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Explore your storage").font(.headline).padding(.bottom, 6)
                    toolRow(.applications, description: "Remove apps and review their related files.")
                    Divider().padding(.leading, 48)
                    toolRow(.explorer, description: "See what’s taking up space, folder by folder.")
                    Divider().padding(.leading, 48)
                    toolRow(.duplicates, description: "Find identical copies of files across your Mac.")
                    Divider().padding(.leading, 48)
                    toolRow(.systemData, description: "Inspect caches, app data, and developer storage.")
                    Divider().padding(.leading, 48)
                    toolRow(.search, description: "Find files and apps by name, then review them.")
                    Divider().padding(.leading, 48)
                    toolRow(.trash, description: "Review items already in your Mac’s Trash.")
                }
                Label("Scanning doesn’t move or delete your files.", systemImage: "checkmark.shield")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(36)
            .frame(maxWidth: 1050, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .task(id: refreshID) { await refreshCapacity() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshID = UUID()
        }
    }

    private var diskSummary: some View {
        HStack(alignment: .center, spacing: 24) {
            FileIcon(url: URL(fileURLWithPath: "/"), size: 88)
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(volumeName).font(.title2.weight(.semibold))
                        Text("Startup disk").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { refreshID = UUID() } label: {
                        Image(systemName: "arrow.clockwise")
                    }.buttonStyle(.borderless).disabled(refreshing)
                        .accessibilityLabel("Refresh disk capacity").help("Refresh disk capacity")
                }
                if let capacity, let free, capacity > 0 {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(Color.accentColor.opacity(0.8))
                                .frame(width: proxy.size.width * CGFloat(max(0, min(capacity, capacity - free))) / CGFloat(capacity))
                        }
                    }.frame(height: 9)
                        .animation(.easeOut(duration: 0.35), value: free)
                        .accessibilityElement()
                        .accessibilityLabel("\(bytes(capacity - free)) used of \(bytes(capacity))")
                    HStack {
                        Label("\(bytes(capacity - free)) used", systemImage: "circle.fill")
                            .labelStyle(StorageLegendStyle())
                        Spacer()
                        Text("\(bytes(free)) available of \(bytes(capacity))")
                    }.font(.callout).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    Text(capacityError ?? "Reading disk capacity…").foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func toolRow(_ item: Destination, description: String) -> some View {
        Button { navigate(item) } label: {
            HStack(spacing: 16) {
                Image(systemName: item.symbol).font(.system(size: 22, weight: .regular))
                    .foregroundStyle(Color.accentColor).frame(width: 32)
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    Text(description).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(.vertical, 9).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @MainActor private func refreshCapacity() async {
        refreshing = true
        defer { refreshing = false }
        let result = await Task.detached(priority: .utility) {
            Result { () -> (String, Int64, Int64) in
                let root = URL(fileURLWithPath: "/")
                let values = try root.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                                               .volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey])
                let name = values.volumeLocalizedName ?? "Startup Disk"
                // Match Finder and Storage Settings, which count purgeable space as available.
                let important = values.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
                guard let total = values.volumeTotalCapacity,
                      let available = important ?? values.volumeAvailableCapacity.map(Int64.init) else {
                    throw CocoaError(.fileReadUnknown)
                }
                return (name, Int64(total), min(available, Int64(total)))
            }
        }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let value):
            (volumeName, capacity, free) = (value.0, value.1, value.2)
            capacityError = nil
        case .failure:
            capacityError = "Disk capacity is unavailable. Try refreshing."
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, value), countStyle: .decimal)
    }
}

private struct StorageLegendStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 7)).foregroundStyle(Color.accentColor)
            configuration.title
        }
    }
}
