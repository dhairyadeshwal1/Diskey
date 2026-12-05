import AppKit
import Combine
import DiskeyCore

@MainActor
final class FileSearchModel: ObservableObject {
    var scrollOffset: CGFloat = 0
    @Published var text = ""
    @Published var selection: String?
    @Published private(set) var items: [SearchResult] = []
    @Published private(set) var total = 0
    @Published private(set) var searching = false
    @Published private(set) var error: String?
    @Published private(set) var searchedAt: Date?
    @Published private(set) var direct = false
    @Published private(set) var preparing = false
    @Published private(set) var moving = false
    @Published private(set) var review: DiskMatch?
    @Published private(set) var notice: String?
    let deep: RetainedScan<URL, MacIndex>
    private let service: FileSearching
    private let coordinator: ScanCoordinator
    private var subscriptions = Set<AnyCancellable>()
    private var queryTask: Task<Void, Never>?
    private var reviewTask: Task<Void, Never>?
    private var mutationTask: Task<Void, Never>?
    private var reviewIndex: MacIndex?
    private var queryID = UUID()
    private var reviewID = UUID()
    private var limit = 100
    private var removedPaths = Set<String>()
    var didMutate: (([String]) -> Void)?

    init(coordinator: ScanCoordinator, service: FileSearching? = nil,
         scan: RetainedScan<URL, MacIndex>.Operation? = nil) {
        self.coordinator = coordinator
        self.service = service ?? SpotlightSearch()
        deep = RetainedScan(coordinator: coordinator, operation: scan ?? { root, progress in
            try await detachedScan {
                var index = MacIndex(root: root, home: FileManager.default.homeDirectoryForCurrentUser)
                try index.scan { count, path in progress("\(count.formatted()) items checked · \(path)") }
                return index
            }
        })
        deep.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        deep.didFinish = { [weak self] _ in self?.removedPaths = []; self?.submit() }
    }

    func queryChanged() { cancelReview(); scrollOffset = 0; limit = 100; search(debounce: true) }
    func submit() { search(debounce: false) }
    var canShowMore: Bool { items.count < total && limit < 5000 }
    func showMore() { limit = min(limit + 100, 5000); submit() }

    private func search(debounce: Bool) {
        queryID = UUID()
        let id = queryID
        queryTask?.cancel()
        service.stop()
        error = nil
        let command = MacCommand(text)
        guard case .search(let phrase) = command, !phrase.isEmpty else {
            items = []; total = 0; searching = false
            return
        }
        searching = true
        items = []; total = 0
        queryTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(250)) }
            guard let self, self.queryID == id, !Task.isCancelled else { return }
            if self.direct {
                guard let index = self.deep.value else { self.searching = false; return }
                do {
                    let limit = self.limit
                    let batch = try await detachedScan { try index.matches(.search(phrase), limit: limit) }
                    guard self.queryID == id, !Task.isCancelled else { return }
                    self.items = batch.items.filter { !self.isRemoved($0.url.path) }.map {
                        SearchResult(url: $0.url, bytes: $0.incomplete ? nil : $0.bytes, isFolder: false)
                    }
                    self.total = batch.total
                    self.searching = false
                    self.searchedAt = Date()
                } catch {
                    guard self.queryID == id else { return }
                    self.error = error.localizedDescription
                    self.searching = false
                }
            } else {
                self.service.start(phrase, limit: self.limit) { [weak self] result in
                    guard let self, self.queryID == id else { return }
                    switch result {
                    case .success(let batch):
                        self.items = batch.items.filter { !self.isRemoved($0.url.path) }
                        self.total = batch.total
                        self.searching = batch.gathering
                        self.searchedAt = Date()
                        if let selection = self.selection, !self.items.contains(where: { $0.id == selection }) { self.selection = nil }
                    case .failure(let error):
                        self.error = error.localizedDescription
                        self.searching = false
                    }
                }
            }
        }
    }

    func chooseScope() {
        let panel = NSOpenPanel()
        panel.title = "Search a Folder Directly"
        panel.message = "Diskey will read names and sizes in this folder, including accessible items Spotlight may not index. Linked locations and other volumes are skipped."
        panel.prompt = "Scan Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        if panel.runModal() == .OK, let url = panel.url { useFolder(url) }
    }

    func useFolder(_ url: URL) {
        cancelReview()
        direct = true
        deep.ensure(url.standardizedFileURL)
        submit()
    }

    func useSpotlight() { direct = false; cancelReview(); submit() }

    func refresh() {
        if direct, let scope = deep.scope { deep.refresh(scope) }
        else { submit() }
    }

    func invalidate(paths: [String]) {
        queryID = UUID()
        queryTask?.cancel()
        service.stop()
        searching = false
        if paths.isEmpty { items = []; total = 0 }
        removedPaths.formUnion(paths)
        items.removeAll { isRemoved($0.url.path) }
        selection = nil
        deep.invalidate(discard: paths.isEmpty)
        cancelReview()
        notice = "Files changed. Refresh to update these results and measurements."
    }

    private func isRemoved(_ path: String) -> Bool {
        removedPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    func prepare(_ item: SearchResult) {
        guard !moving else { return }
        cancelReview()
        let id = reviewID
        preparing = true
        notice = "Checking the item and measuring its contents…"
        reviewTask = Task { [weak self, coordinator] in
            do {
                let result = try await coordinator.run {
                    try await detachedScan { try MacIndex.review(item.url) }
                }
                guard let self, self.reviewID == id, !Task.isCancelled else { return }
                self.preparing = false
                self.reviewIndex = result.index
                self.review = result.match
                self.notice = nil
            } catch {
                guard let self, self.reviewID == id else { return }
                self.preparing = false
                self.notice = "This item can’t be reviewed for removal. \(error.localizedDescription)"
            }
        }
    }

    func cancelReview() {
        if preparing { notice = nil }
        reviewID = UUID()
        reviewTask?.cancel()
        reviewTask = nil
        review = nil
        reviewIndex = nil
        preparing = false
    }

    func moveReviewedItem() {
        guard let index = reviewIndex, let match = review else { return }
        guard !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.standardizedFileURL == match.url.standardizedFileURL }) else {
            cancelReview(); notice = "Quit the app before moving it to Trash."; return
        }
        cancelReview()
        moving = true
        mutationTask = Task { [weak self] in
            do {
                try await detachedScan { try index.trash(match) }
                self?.didMutate?([match.url.path])
                self?.notice = "Moved to Trash: \(match.url.lastPathComponent)"
            } catch {
                self?.didMutate?([match.url.path])
                self?.notice = "Couldn’t move this item. \(error.localizedDescription)"
            }
            self?.moving = false
        }
    }

    func shutdown() {
        queryID = UUID()
        queryTask?.cancel()
        service.stop()
        deep.cancel()
        cancelReview()
        mutationTask?.cancel()
    }
}
