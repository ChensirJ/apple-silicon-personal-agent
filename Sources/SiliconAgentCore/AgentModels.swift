import Foundation

public enum CaptureSource: String, Codable, Sendable {
    case screen = "screen"
    case clipboard = "clipboard"
    case systemEvent = "system_event"
}

public struct MemoryRecord: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let timestamp: Date
    public let source: CaptureSource
    public let appName: String
    public let bundleID: String
    public let windowTitle: String
    public let ocrText: String
    public let pHash: UInt64
    public let imagePath: String?
    public let embedding: [Float]

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        source: CaptureSource,
        appName: String,
        bundleID: String,
        windowTitle: String,
        ocrText: String,
        pHash: UInt64,
        imagePath: String? = nil,
        embedding: [Float] = []
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.ocrText = ocrText
        self.pHash = pHash
        self.imagePath = imagePath
        self.embedding = embedding
    }
}

public struct SearchResult: Identifiable, Sendable {
    public var id: String { record.id }
    public let record: MemoryRecord
    public let score: Float
    public let matchReason: String

    public init(record: MemoryRecord, score: Float, matchReason: String) {
        self.record = record
        self.score = score
        self.matchReason = matchReason
    }
}

public enum InsightKind: String, Codable, Sendable {
    case errorLoop = "工程排障"
    case scheduleDetected = "日程提取"
    case sshConfigDetected = "SSH 配置"
    case dailyDigest = "每日复盘"

    public var localizedTitle: String {
        switch self {
        case .errorLoop: return L("工程排障", "Error Loop")
        case .scheduleDetected: return L("日程提取", "Schedule")
        case .sshConfigDetected: return L("SSH 配置", "SSH Config")
        case .dailyDigest: return L("每日复盘", "Daily Digest")
        }
    }
}

public struct ProactiveInsight: Identifiable, Codable, Sendable {
    public let id: String
    public let createdAt: Date
    public let kind: InsightKind
    public let title: String
    public let summary: String
    public let suggestedActionPayload: String?
    public var isResolved: Bool

    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        kind: InsightKind,
        title: String,
        summary: String,
        suggestedActionPayload: String? = nil,
        isResolved: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.title = title
        self.summary = summary
        self.suggestedActionPayload = suggestedActionPayload
        self.isResolved = isResolved
    }
}

public struct PipelineMetrics: Sendable {
    public var totalFramesCaptured: Int = 0
    public var framesDeduplicated: Int = 0
    public var framesPrivacyBlocked: Int = 0
    public var recordsStored: Int = 0
    public var lastPHashMs: Double = 0
    public var lastOCRMs: Double = 0
    public var lastEmbeddingMs: Double = 0
    public var lastThermalState: String = "Nominal"
    public var appMemoryMB: Double = 0
    public var brainLoaded: Bool = false

    public var deduplicationRate: Double {
        guard totalFramesCaptured > 0 else { return 0 }
        return Double(framesDeduplicated) / Double(totalFramesCaptured)
    }

    public init() {}
}

public struct AgentConfiguration: Codable, Sendable {
    public var captureIntervalSeconds: Double
    public var pHashThreshold: Int
    public var heicQuality: Float
    public var brainHost: String
    public var brainPort: Int
    public var brainModelID: String
    public var brainIdleUnloadSeconds: Double
    public var maxMemoryStorageMB: Int
    public var allowedCLIWorkingDirectories: [String]
    public var blockedBundleIDs: [String]

    public var brainEndpointURL: String {
        "http://\(brainHost):\(brainPort)"
    }

    public static var `default`: AgentConfiguration {
        AgentConfiguration(
            captureIntervalSeconds: 3.0,
            pHashThreshold: 4,
            heicQuality: 0.55,
            brainHost: "localhost",
            brainPort: 11435,
            brainModelID: "mlx-community/Qwen2.5-7B-Instruct-4bit",
            brainIdleUnloadSeconds: 60.0,
            maxMemoryStorageMB: 2048,
            allowedCLIWorkingDirectories: [
                FileManager.default.currentDirectoryPath
            ],
            blockedBundleIDs: [
                "com.1password.1password",
                "com.apple.keychainaccess",
                "com.bitwarden.desktop",
                "org.keepassxc.keepassxc"
            ]
        )
    }

    public init(
        captureIntervalSeconds: Double,
        pHashThreshold: Int,
        heicQuality: Float,
        brainHost: String,
        brainPort: Int,
        brainModelID: String,
        brainIdleUnloadSeconds: Double,
        maxMemoryStorageMB: Int,
        allowedCLIWorkingDirectories: [String],
        blockedBundleIDs: [String]
    ) {
        self.captureIntervalSeconds = captureIntervalSeconds
        self.pHashThreshold = pHashThreshold
        self.heicQuality = heicQuality
        self.brainHost = brainHost
        self.brainPort = brainPort
        self.brainModelID = brainModelID
        self.brainIdleUnloadSeconds = brainIdleUnloadSeconds
        self.maxMemoryStorageMB = maxMemoryStorageMB
        self.allowedCLIWorkingDirectories = allowedCLIWorkingDirectories
        self.blockedBundleIDs = blockedBundleIDs
    }
}
