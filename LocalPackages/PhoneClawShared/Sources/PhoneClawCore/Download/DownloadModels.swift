import Foundation

public struct DownloadAsset: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let destinationDirectory: URL
    public let files: [DownloadFile]
    public let preservesWorkspaceOnCompletion: Bool

    public init(
        id: String,
        displayName: String,
        destinationDirectory: URL,
        files: [DownloadFile],
        preservesWorkspaceOnCompletion: Bool = false
    ) {
        precondition(Self.isValidID(id), "DownloadAsset.id may only contain letters, digits, '.', '_', or '-'")
        self.id = id
        self.displayName = displayName
        self.destinationDirectory = destinationDirectory
        self.files = files
        self.preservesWorkspaceOnCompletion = preservesWorkspaceOnCompletion
    }

    public static func isValidID(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return id.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }
}

public struct DownloadFile: Codable, Equatable, Identifiable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public let label: String
        public let url: URL
        /// Lower values are tried first. `0` is the default highest priority.
        public let priority: Int

        public init(label: String, url: URL, priority: Int = 0) {
            self.label = label
            self.url = url
            self.priority = priority
        }
    }

    public let relativePath: String
    public let expectedSize: Int64?
    public let expectedSHA256: String?
    public let sources: [Source]

    public var id: String { relativePath }

    public init(
        relativePath: String,
        expectedSize: Int64? = nil,
        expectedSHA256: String? = nil,
        sources: [Source]
    ) {
        self.relativePath = relativePath
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
        self.sources = sources
    }
}

public struct DownloadManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let assetID: String
    public let createdAt: Date
    public let updatedAt: Date
    public let files: [DownloadManifestFile]

    public init(
        schemaVersion: Int = DownloadManifest.currentSchemaVersion,
        assetID: String,
        createdAt: Date,
        updatedAt: Date,
        files: [DownloadManifestFile]
    ) {
        self.schemaVersion = schemaVersion
        self.assetID = assetID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.files = files
    }
}

public struct DownloadManifestFile: Codable, Equatable, Sendable {
    public let relativePath: String
    public let state: DownloadManifestFileState
    public let downloadedBytes: Int64
    public let expectedBytes: Int64?
    public let selectedSourceLabel: String?
    public let metadata: DownloadFileMetadata?

    public init(
        relativePath: String,
        state: DownloadManifestFileState,
        downloadedBytes: Int64,
        expectedBytes: Int64? = nil,
        selectedSourceLabel: String? = nil,
        metadata: DownloadFileMetadata? = nil
    ) {
        self.relativePath = relativePath
        self.state = state
        self.downloadedBytes = downloadedBytes
        self.expectedBytes = expectedBytes
        self.selectedSourceLabel = selectedSourceLabel
        self.metadata = metadata
    }
}

public enum DownloadManifestFileState: String, Codable, Equatable, Sendable {
    case pending
    case downloading
    case paused
    case complete
    case failed
}

public struct DownloadFileMetadata: Codable, Equatable, Sendable {
    public let sourceURL: URL?
    public let sourceHost: String?
    public let etag: String?
    public let contentLength: Int64?
    public let lastModified: String?
    public let checksumSHA256: String?
    public let updatedAt: Date?

    public init(
        sourceURL: URL? = nil,
        sourceHost: String? = nil,
        etag: String? = nil,
        contentLength: Int64? = nil,
        lastModified: String? = nil,
        checksumSHA256: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.sourceURL = sourceURL
        self.sourceHost = sourceHost
        self.etag = etag
        self.contentLength = contentLength
        self.lastModified = lastModified
        self.checksumSHA256 = checksumSHA256
        self.updatedAt = updatedAt
    }
}

public struct DownloadResumeState: Equatable, Sendable {
    public let downloadedBytes: Int64
    public let totalBytes: Int64?
    public let resumableFileCount: Int

    public init(downloadedBytes: Int64, totalBytes: Int64?, resumableFileCount: Int) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.resumableFileCount = resumableFileCount
    }
}
