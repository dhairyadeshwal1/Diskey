import Foundation

public struct EngineApplication: Codable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let bundleId: String
    public let protected: Bool
}

public struct EngineApplicationList: Codable {
    public let apps: [EngineApplication]
    public let issues: [String]
}

public struct EngineUninstallCandidate: Decodable, Identifiable {
    public var id: String { path }
    public let path: String
    public let category: String
    public let evidence: String
    public let consequences: String
    public let eligible: Bool
    public let recommended: Bool
    public let keptReason: String?
    public let measurement: EngineMeasurement

    public var title: String {
        switch category {
        case "application": return "Application"
        case "cache": return "Cache"
        case "logs": return "Logs"
        case "settings": return "Settings"
        case "app_data": return "App Data"
        case "shared_data": return "Shared Data"
        case "scripts": return "Application Scripts"
        case "saved_state": return "Saved State"
        case "web_data": return "Web Data"
        case "service": return "Background Service"
        default: return "Related File"
        }
    }
}

public struct EngineLeftoverGroup: Decodable, Identifiable {
    public var id: String { bundleId }
    public let bundleId: String
    public let name: String
    public let seenInstalled: Bool
    public let candidates: [EngineUninstallCandidate]

    public var removable: [EngineUninstallCandidate] { candidates.filter(\.eligible) }
    public var removableBytes: UInt64 {
        removable.reduce(0) { $0.addingReportingOverflow($1.measurement.logicalBytes).partialValue }
    }
    public var keptReason: String? { removable.isEmpty ? candidates.compactMap(\.keptReason).first : nil }
}

public struct EngineLeftoverReport: Decodable {
    public let groups: [EngineLeftoverGroup]
    public let issues: [String]
    public let scannedAt: UInt64
}

public struct EngineUninstallReport: Decodable {
    public let app: EngineApplication
    public let candidates: [EngineUninstallCandidate]
    public let issues: [String]
    public let running: Bool
    public let route: String?
    public let scannedAt: UInt64
}

public struct EngineUninstallRecord: Decodable, Identifiable {
    public let id: String
    public let batch: String
    public let appName: String
    public let original: String
    public let stored: String
    public let state: String
    public let detail: String
    public let createdAt: UInt64
    public var canRestore: Bool { state == "removed" || state == "trashed" }
    public var canTrash: Bool { state == "removed" }
}

public struct EngineUninstallReceipt: Decodable {
    public let records: [EngineUninstallRecord]
    public let preserved: [EngineUninstallCandidate]?
    public let interrupted: Bool

    public init(records: [EngineUninstallRecord], preserved: [EngineUninstallCandidate]?, interrupted: Bool) {
        self.records = records; self.preserved = preserved; self.interrupted = interrupted
    }
}
