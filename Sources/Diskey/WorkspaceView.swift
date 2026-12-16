import AppKit
import SwiftUI

private enum Destination: String, CaseIterable, Identifiable {
    case overview, applications, leftovers, projects, largeItems, cleanup, systemData, explorer, duplicates, search, trash
    var id: String { rawValue }
    var title: String {
        switch self {
        case .applications: return "Applications"
        case .leftovers: return "Leftovers"
        case .projects: return "Project Builds"
        case .largeItems: return "Large Items"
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
        case .leftovers: return "app.dashed"
        case .projects: return "hammer"
        case .largeItems: return "shippingbox"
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
                    navigationRow(.leftovers)
                }
                Section("Files") {
                    navigationRow(.projects)
                    navigationRow(.largeItems)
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
                        OverviewView(cleanup: session.cleanup, storage: session.storage, applications: session.applications,
                                     scan: session.scanEverything) { destination = $0 }
                    case .applications:
                        ApplicationsView(model: session.applications)
                    case .leftovers:
                        LeftoversView(model: session.leftovers)
                    case .projects:
                        ProjectsView(model: session.projects)
                    case .largeItems:
                        LargeItemsView(model: session.largeItems)
                    case .cleanup:
                        EngineReview(model: session.cleanup)
                    case .systemData:
                        SystemReview(openCleanup: { destination = .cleanup }, openTrash: { destination = .trash }, openLeftovers: { destination = .leftovers }, openLargeItems: { destination = .largeItems }, close: { destination = .overview }, model: session.storage)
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
                .clipped()
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .background(SoftSplitDivider())
            // The toolbar's own background starts at a different x than the content, which left a step at the sidebar corner.
            .toolbarBackground(.hidden, for: .windowToolbar)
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
            // Symbols differ in height; a fixed box keeps every row the same height.
            Image(systemName: item.symbol).frame(width: 20, height: 18)
        }
        .padding(.vertical, 5)
        .listItemTint(.accentColor)
        .tag(item)
    }
}

private struct OverviewView: View {
    @ObservedObject var cleanup: EngineReviewModel
    @ObservedObject var storage: StorageReviewModel
    @ObservedObject var applications: ApplicationsModel
    let scan: () -> Void
    let navigate: (Destination) -> Void
    @State private var volumeName = "Startup Disk"
    @State private var capacity: Int64?
    @State private var free: Int64?
    @State private var capacityError: String?
    @State private var refreshing = false
    @State private var refreshID = UUID()

    private var scanning: Bool { cleanup.busy != nil || storage.scanning || applications.busy != nil }
    private var scanned: Bool { cleanup.report != nil || storage.report != nil || !applications.apps.isEmpty }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageHeading(title: "A little more room.", subtitle: "Understand your storage. Make space for what matters.") {
                    Button(action: scan) {
                        Label(scanning ? "Scanning…" : scanned ? "Scan Again" : "Scan My Mac", systemImage: "sparkle.magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .keyboardShortcut(.defaultAction).disabled(scanning)
                }
                diskSummary
                HStack(alignment: .top, spacing: 14) {
                    tile(.cleanup, summary: cleanupSummary, working: cleanup.busy != nil)
                    tile(.systemData, summary: storageSummary, working: storage.scanning)
                    tile(.applications, summary: applicationsSummary, working: applications.busy != nil)
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("More tools").font(.headline)
                    VStack(spacing: 0) {
                        toolRow(.leftovers, description: "Clear files left behind by apps you’ve already removed.")
                        Divider().padding(.leading, 66)
                        toolRow(.projects, description: "Clear build folders your coding projects can recreate.")
                        toolRow(.largeItems, description: "Review old installers, AI models, backups and virtual machines.")
                        Divider().padding(.leading, 66)
                        toolRow(.explorer, description: "See what’s taking up space, folder by folder.")
                        Divider().padding(.leading, 66)
                        toolRow(.duplicates, description: "Find identical copies of files across your Mac.")
                        Divider().padding(.leading, 66)
                        toolRow(.search, description: "Find files and apps by name, then review them.")
                        Divider().padding(.leading, 66)
                        toolRow(.trash, description: "Review items already in your Mac’s Trash.")
                    }.card(radius: 14)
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

    private var cleanupSummary: (value: String, caption: String) {
        guard let report = cleanup.report else {
            if cleanup.busy != nil { return ("Scanning…", "Looking for caches and leftovers.") }
            if cleanup.receipt != nil { return ("Cleaned", "Your last cleanup is in Recovery.") }
            return ("Not scanned", "Find caches your apps can rebuild.")
        }
        let safe = report.candidates.filter(\.canQuarantine)
        guard !safe.isEmpty else { return ("Nothing to clean", "\(report.candidates.count) items are listed for review only.") }
        let total = safe.reduce(UInt64(0)) { $0.addingReportingOverflow($1.measurement.logicalBytes).partialValue }
        return (bytes(Int64(clamping: total)), "in \(safe.count) cache\(safe.count == 1 ? "" : "s") your apps can rebuild")
    }

    private var storageSummary: (value: String, caption: String) {
        guard let report = storage.report else {
            return storage.scanning ? ("Scanning…", "Measuring app and system storage.") : ("Not scanned", "See what’s behind System Data.")
        }
        let count = report.caches.count + report.storageDetails.count
        guard let largest = report.caches.max(by: { $0.measurement.logicalBytes < $1.measurement.logicalBytes }) else {
            return ("\(count) locations", "No recognized caches found.")
        }
        return ("\(count) locations", "Largest: \(largest.headline), \(bytes(Int64(clamping: largest.measurement.logicalBytes)))")
    }

    private var applicationsSummary: (value: String, caption: String) {
        guard !applications.apps.isEmpty else {
            return applications.busy != nil ? ("Scanning…", "Reading installed apps.") : ("Not scanned", "Remove apps with their leftover files.")
        }
        let removable = applications.apps.filter { !$0.protected }.count
        return ("\(removable) app\(removable == 1 ? "" : "s")", "you can remove, with their related files")
    }

    private func tile(_ item: Destination, summary: (value: String, caption: String), working: Bool) -> some View {
        Button { navigate(item) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: item.symbol).font(.title3).foregroundStyle(Color.accentColor)
                    Text(item.title).font(.headline)
                    Spacer(minLength: 0)
                    if working { ProgressView().controlSize(.small) }
                    else { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
                }
                Text(summary.value).font(.system(.title, design: .rounded).weight(.semibold))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                Text(summary.caption).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)
            }
            .padding(18)
            .card(radius: 14)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title): \(summary.value), \(summary.caption)")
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
        .card(radius: 14)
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
            }.padding(.horizontal, 18).padding(.vertical, 11).contentShape(Rectangle())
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
