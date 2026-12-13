import Foundation

public struct SnapshotHeader: Codable, Equatable, Sendable {
    public var version = SnapshotStore.version
    public let scope: String
    public let scannedAt: Date
    public let eventID: UInt64?
    public let volume: String?

    public init(scope: String, scannedAt: Date, eventID: UInt64? = nil, volume: String? = nil) {
        self.scope = scope
        self.scannedAt = scannedAt
        self.eventID = eventID
        self.volume = volume
    }
}

public enum SnapshotError: Error {
    case tooLarge, damaged
}

// Saved scan results are something to show while a fresh scan runs. They are never read back as
// permission to move or delete anything.
public struct SnapshotStore: Sendable {
    public static let version = 1
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static func standard(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> SnapshotStore {
        SnapshotStore(directory: home.appendingPathComponent("Library/Application Support/Diskey/Snapshots", isDirectory: true))
    }

    public func save(_ payload: Data, header: SnapshotHeader, as name: String) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let head = try JSONEncoder().encode(header)
        var file = Data()
        withUnsafeBytes(of: UInt32(head.count).littleEndian) { file.append(contentsOf: $0) }
        file.append(head)
        file.append(try (payload as NSData).compressed(using: .lzfse) as Data)
        let target = location(name)
        try file.write(to: target, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    public func load(_ name: String) -> (header: SnapshotHeader, payload: Data)? {
        guard let (header, body) = read(name),
              let payload = try? (body as NSData).decompressed(using: .lzfse) as Data else { remove(name); return nil }
        return (header, payload)
    }

    public func header(_ name: String) -> SnapshotHeader? {
        read(name)?.header
    }

    private func read(_ name: String) -> (header: SnapshotHeader, body: Data)? {
        guard let file = try? Data(contentsOf: location(name), options: .mappedIfSafe) else { return nil }
        guard file.count >= 4 else { remove(name); return nil }
        let length = Int(file.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
        guard length <= 65_536, file.count >= 4 + length,
              let header = try? JSONDecoder().decode(SnapshotHeader.self, from: file.subdata(in: 4..<4 + length)),
              header.version == Self.version else { remove(name); return nil }
        return (header, file.subdata(in: (4 + length)..<file.count))
    }

    public func remove(_ name: String) {
        try? FileManager.default.removeItem(at: location(name))
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func location(_ name: String) -> URL {
        directory.appendingPathComponent(name + ".snapshot", isDirectory: false)
    }
}

struct ByteWriter {
    private(set) var bytes: [UInt8] = []

    mutating func byte(_ value: UInt8) { bytes.append(value) }

    mutating func number(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }

    mutating func text(_ value: String) {
        let utf8 = Array(value.utf8)
        number(UInt64(utf8.count))
        bytes.append(contentsOf: utf8)
    }
}

struct ByteReader {
    private let bytes: [UInt8]
    private var offset = 0
    var remaining: Int { bytes.count - offset }

    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw SnapshotError.damaged }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func number() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let next = try byte()
            guard shift < 64 else { throw SnapshotError.damaged }
            value |= UInt64(next & 0x7F) << shift
            if next & 0x80 == 0 { return value }
            shift += 7
        }
    }

    mutating func count() throws -> Int {
        let value = try number()
        guard value <= UInt64(remaining) else { throw SnapshotError.damaged }
        return Int(value)
    }

    mutating func text() throws -> String {
        let length = try count()
        defer { offset += length }
        return String(decoding: bytes[offset..<offset + length], as: UTF8.self)
    }
}

extension ScanItem {
    public static let snapshotLimit = 4_000_000

    public func snapshot() throws -> Data {
        var writer = ByteWriter()
        var count = 0
        writer.text(url.path)
        try write(to: &writer, count: &count)
        return Data(writer.bytes)
    }

    public init(snapshot: Data) throws {
        var reader = ByteReader(snapshot)
        let root = URL(fileURLWithPath: try reader.text(), isDirectory: false)
        self = try ScanItem.read(from: &reader, url: { _, _ in root }, depth: 0)
        guard reader.remaining == 0 else { throw SnapshotError.damaged }
    }

    private func write(to writer: inout ByteWriter, count: inout Int) throws {
        count += 1
        guard count <= Self.snapshotLimit else { throw SnapshotError.tooLarge }
        let kind: UInt8
        switch self.kind {
        case .folder: kind = 0
        case .file: kind = 1
        case .symbolicLink: kind = 2
        case .other: kind = 3
        }
        writer.byte(kind | (isIncomplete ? 4 : 0) | (issue == nil ? 0 : 8))
        writer.number(UInt64(max(0, bytes)))
        writer.text(url.lastPathComponent)
        if let issue { writer.text(issue) }
        writer.number(UInt64(children.count))
        for child in children { try child.write(to: &writer, count: &count) }
    }

    private static func read(from reader: inout ByteReader, url: (String, Bool) -> URL, depth: Int) throws -> ScanItem {
        guard depth < 1_024 else { throw SnapshotError.damaged }
        let flags = try reader.byte()
        let kind: Kind
        switch flags & 3 {
        case 0: kind = .folder
        case 1: kind = .file
        case 2: kind = .symbolicLink
        default: kind = .other
        }
        let bytes = Int64(clamping: try reader.number())
        let name = try reader.text()
        let issue = flags & 8 == 0 ? nil : try reader.text()
        let location = url(name, kind == .folder)
        var children: [ScanItem] = []
        let total = try reader.count()
        children.reserveCapacity(total)
        for _ in 0..<total {
            children.append(try read(from: &reader, url: { location.appendingPathComponent($0, isDirectory: $1) }, depth: depth + 1))
        }
        return ScanItem(url: location, kind: kind, bytes: bytes, isIncomplete: flags & 4 != 0, issue: issue, children: children)
    }
}
