import Foundation

// MARK: - Install State

public enum ModelInstallState: Equatable, Sendable {
    case notInstalled
    case checkingSource
    case downloading(completedFiles: Int, totalFiles: Int, currentFile: String)
    case downloaded
    case bundled
    case failed(String)
}

public struct ModelDownloadMetrics: Equatable, Sendable {
    public let bytesReceived: Int64
    public let totalBytes: Int64?
    public let bytesPerSecond: Double?
    public let sourceLabel: String?

    public init(
        bytesReceived: Int64,
        totalBytes: Int64?,
        bytesPerSecond: Double?,
        sourceLabel: String?
    ) {
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.sourceLabel = sourceLabel
    }
}
