import Darwin
import Foundation

public struct Trash: Sendable {
    public struct Item: Identifiable, Sendable {
        public let url: URL
        public var id: URL { url }
        fileprivate let directory: Identity
        fileprivate let identity: Identity
    }

    fileprivate struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private struct ChangedItem: LocalizedError {
        var errorDescription: String? { "This item changed or left Trash. Refresh and review it again." }
    }

    private let directory: URL

    public init() { self.init(directory: .trashDirectory) }

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    public func items() throws -> [Item] {
        let folder = try directoryIdentity()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return try names.filter { $0 != ".DS_Store" }.compactMap { name in
            let url = directory.appendingPathComponent(name, isDirectory: false)
            do {
                return Item(url: url, directory: folder, identity: Identity(try status(at: url)))
            } catch let error as POSIXError where error.code == .ENOENT {
                return nil
            }
        }.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }

    public func delete(_ item: Item) throws {
        guard item.url.deletingLastPathComponent().path == directory.path,
              try directoryIdentity() == item.directory else { throw ChangedItem() }
        let current: stat
        do {
            current = try status(at: item.url)
        } catch let error as POSIXError where error.code == .ENOENT {
            throw ChangedItem()
        }
        guard Identity(current) == item.identity else { throw ChangedItem() }
        try FileManager.default.removeItem(at: item.url)
    }

    private func directoryIdentity() throws -> Identity {
        let info = try status(at: directory)
        guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        return Identity(info)
    }

    private func status(at url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info
    }
}
