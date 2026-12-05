import Foundation

struct SearchResult: Identifiable, Equatable {
    var id: String { url.path }
    let url: URL
    let bytes: Int64?
    let isFolder: Bool
}

struct SearchBatch {
    let items: [SearchResult]
    let total: Int
    let gathering: Bool
}

@MainActor
protocol FileSearching: AnyObject {
    func start(_ text: String, limit: Int, receive: @escaping (Result<SearchBatch, Error>) -> Void)
    func stop()
}

@MainActor
final class SpotlightSearch: FileSearching {
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var generation = UUID()

    func start(_ text: String, limit: Int, receive: @escaping (Result<SearchBatch, Error>) -> Void) {
        stop()
        let query = NSMetadataQuery()
        self.query = query
        let generation = self.generation
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        query.predicate = NSPredicate(format: "%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, text)
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSNameKey, ascending: true)]
        query.notificationBatchingInterval = 0.2
        for name in [Notification.Name.NSMetadataQueryDidUpdate, .NSMetadataQueryDidFinishGathering, .NSMetadataQueryGatheringProgress] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation, let query = self.query else { return }
                    query.disableUpdates()
                    defer { query.enableUpdates() }
                    var items: [SearchResult] = []
                    for index in 0..<min(query.resultCount, limit) {
                        guard let item = query.result(at: index) as? NSMetadataItem,
                              let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
                        let types = item.value(forAttribute: "kMDItemContentTypeTree") as? [String] ?? []
                        let folder = types.contains("public.folder") || types.contains("public.directory") || types.contains("com.apple.package")
                        let size = (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value
                        items.append(SearchResult(url: URL(fileURLWithPath: path), bytes: folder ? nil : size.flatMap { $0 >= 0 ? $0 : nil }, isFolder: folder))
                    }
                    receive(.success(SearchBatch(items: items, total: query.resultCount, gathering: query.isGathering)))
                }
            })
        }
        if !query.start() {
            stop()
            receive(.failure(NSError(domain: "Diskey.Search", code: 1, userInfo: [NSLocalizedDescriptionKey: "Spotlight couldn’t start this search. Try again or search a folder directly."])))
        }
    }

    func stop() {
        generation = UUID()
        query?.stop()
        query = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
}
