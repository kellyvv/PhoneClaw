import Foundation

public struct DownloadProgressSnapshot: Codable, Equatable, Sendable {
    public let assetID: String
    public let completedFileCount: Int
    public let totalFileCount: Int
    public let downloadedBytes: Int64
    public let totalBytes: Int64?
    public let bytesPerSecond: Double?
    public let activeFilePath: String?
    public let activeSourceLabel: String?
    public let phase: DownloadProgressPhase
    public let updatedAt: Date

    public init(
        assetID: String,
        completedFileCount: Int,
        totalFileCount: Int,
        downloadedBytes: Int64,
        totalBytes: Int64?,
        bytesPerSecond: Double?,
        activeFilePath: String?,
        activeSourceLabel: String?,
        phase: DownloadProgressPhase,
        updatedAt: Date
    ) {
        self.assetID = assetID
        self.completedFileCount = completedFileCount
        self.totalFileCount = totalFileCount
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.activeFilePath = activeFilePath
        self.activeSourceLabel = activeSourceLabel
        self.phase = phase
        self.updatedAt = updatedAt
    }

    public var byteFraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(downloadedBytes) / Double(totalBytes)))
    }

    public var fileFraction: Double {
        guard totalFileCount > 0 else { return 0 }
        return min(1, max(0, Double(completedFileCount) / Double(totalFileCount)))
    }

    public var combinedFraction: Double? {
        byteFraction ?? fileFraction
    }
}

public enum DownloadProgressPhase: String, Codable, Equatable, Sendable {
    case idle
    case preflighting
    case downloading
    case validating
    case paused
    case complete
    case failed
}
