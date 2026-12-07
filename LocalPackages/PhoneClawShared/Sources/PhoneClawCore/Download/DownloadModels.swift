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
        DownloadPathSecurity.isValidAssetID(id)
    }
}

/// 下载路径安全与原生二进制全路径段拦截守卫。
public enum DownloadPathSecurity: Sendable {
    /// 禁止在任何路径段出现的原生包/目录后缀（小写）。
    public static let forbiddenBundleDirectorySuffixes: [String] = [
        ".framework",
        ".xcframework",
        ".bundle",
        ".app",
        ".kext",
        ".dsym",
    ]

    /// 禁止下载的原生可执行/动态库文件后缀（小写）。
    public static let forbiddenBinaryFileSuffixes: [String] = [
        ".dylib",
        ".so",
        ".dll",
        ".exe",
        ".a",
        ".o",
        ".macho",
    ]

    /// 严格校验资产 ID：拒绝空串、`.`/`..`、路径分隔符、控制字符及非 ASCII 标识符字符。
    public static func isValidAssetID(_ id: String) -> Bool {
        guard !id.isEmpty, id != ".", id != ".." else { return false }
        guard !id.hasPrefix("/"), !id.hasPrefix("\\") else { return false }
        if id.allSatisfy({ $0 == "." }) || id.contains("..") { return false }
        for scalar in id.unicodeScalars {
            let v = scalar.value
            if v == 0 || v < 0x20 || v == 0x7F { return false }
            let isDigit = v >= 0x30 && v <= 0x39
            let isUpper = v >= 0x41 && v <= 0x5A
            let isLower = v >= 0x61 && v <= 0x7A
            let isSymbol = v == 0x2E || v == 0x5F || v == 0x2D // . _ -
            guard isDigit || isUpper || isLower || isSymbol else {
                return false
            }
        }
        return true
    }

    /// 严格校验相对文件路径：拒绝空串、绝对路径、反斜杠、空路径段、`.`/`..` 段、空字节与控制字符。
    public static func isValidRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        guard !path.hasPrefix("/"), !path.hasPrefix("\\") else { return false }
        for scalar in path.unicodeScalars {
            let v = scalar.value
            if v == 0 || v < 0x20 || v == 0x7F || v == 0x5C {
                return false
            }
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                return false
            }
        }
        return true
    }

    /// 检查路径是否包含非法路径段（`..`、空段、控制字符）或任何受禁的原生二进制包目录/动态库后缀。
    /// 返回非 nil 字符串表示命中拦截规则的具体原因。
    public static func nativeBinaryViolationReason(
        forPath path: String,
        allowLeadingSlash: Bool = false
    ) -> String? {
        guard !path.isEmpty else {
            return "empty download path"
        }
        for scalar in path.unicodeScalars {
            let v = scalar.value
            if v == 0 || v < 0x20 || v == 0x7F || v == 0x5C {
                return "illegal control or backslash character in '\(path)'"
            }
        }

        let normalizedInput: Substring
        if allowLeadingSlash, path.hasPrefix("/") {
            normalizedInput = path.dropFirst()
        } else {
            normalizedInput = path[...]
        }
        guard !normalizedInput.isEmpty else {
            return "empty download path in '\(path)'"
        }

        let segments = normalizedInput.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else {
            return "empty path segments in '\(path)'"
        }

        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                return "illegal path traversal or empty segment in '\(path)'"
            }
            let lowered = segment.lowercased()
            for bundleSuffix in forbiddenBundleDirectorySuffixes where lowered.hasSuffix(bundleSuffix) {
                return "forbidden native bundle segment '\(segment)' in '\(path)'"
            }
            for binarySuffix in forbiddenBinaryFileSuffixes where lowered.hasSuffix(binarySuffix) {
                return "forbidden native binary '\(segment)' in '\(path)'"
            }
            if isVersionedSharedObjectFileName(lowered) {
                return "forbidden versioned shared library '\(segment)' in '\(path)'"
            }
        }
        return nil
    }

    /// 识别 `libfoo.so.1`、`libfoo.so.1.2.3` 等带数字版本号的共享库文件名。
    private static func isVersionedSharedObjectFileName(_ loweredSegment: String) -> Bool {
        let parts = loweredSegment.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return false }
        for index in 1..<(parts.count - 1) where parts[index] == "so" {
            let trailing = parts[(index + 1)...]
            let allNumeric = trailing.allSatisfy { part in
                !part.isEmpty && part.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
            }
            if allNumeric {
                return true
            }
        }
        return false
    }

    /// 将经过校验的相对路径拼接到基准目录下，并执行标准化父目录前缀与符号链接包含断言，物理封死目录穿越。
    public static func containedFileURL(
        in baseDirectory: URL,
        relativePath: String,
        appendingExtension extraExtension: String? = nil
    ) throws -> URL {
        guard isValidRelativePath(relativePath) else {
            throw DownloadFailure.fileSystem("Invalid relative download path: \(relativePath)")
        }
        let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let lastSegment = segments.last else {
            throw DownloadFailure.fileSystem("Empty relative download path")
        }

        var candidate = baseDirectory
        for dirSegment in segments.dropLast() {
            candidate.appendPathComponent(dirSegment, isDirectory: true)
        }
        let finalFileName: String
        if let extraExtension, !extraExtension.isEmpty {
            finalFileName = "\(lastSegment).\(extraExtension)"
        } else {
            finalFileName = lastSegment
        }
        candidate.appendPathComponent(finalFileName, isDirectory: false)

        try assertContained(candidate, within: baseDirectory, label: relativePath)
        return candidate
    }

    /// 严格校验远端下载源 URL：仅允许携带非空主机的 `http` 或 `https` 协议，拒绝 `file://` 等本地或自定义协议。
    public static func isValidHTTPSourceURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return true
    }

    /// 检查落盘文件头部前 4 字节是否命中 ELF 或 Mach-O（含 32/64 位与通用 Fat 二进制）原生可执行文件魔数。
    public static func nativeExecutableMagicViolation(inFileAt fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else {
            return nil
        }
        let b0 = header[header.startIndex]
        let b1 = header[header.startIndex + 1]
        let b2 = header[header.startIndex + 2]
        let b3 = header[header.startIndex + 3]

        // ELF: 0x7F 'E' 'L' 'F'
        if b0 == 0x7F && b1 == 0x45 && b2 == 0x4C && b3 == 0x46 {
            return "ELF executable header detected"
        }

        let magic32 = (UInt32(b0) << 24) | (UInt32(b1) << 16) | (UInt32(b2) << 8) | UInt32(b3)
        switch magic32 {
        case 0xFEEDFACE, 0xCEFAEDFE, // Mach-O 32-bit
             0xFEEDFACF, 0xCFFAEDFE, // Mach-O 64-bit
             0xCAFEBABE, 0xBEBAFECA, // Mach-O Universal / Fat (32-bit offset)
             0xCAFEBABF, 0xBFBAFECA: // Mach-O Universal / Fat (64-bit offset)
            return String(format: "Mach-O binary header detected (0x%08X)", magic32)
        default:
            return nil
        }
    }

    /// 断言候选 URL 在标准化路径、逐级子段符号链接检查（含悬空符号链接与目标自身）及真实祖先路径上均严格位于基准目录内部。
    public static func assertContained(_ candidateURL: URL, within baseDirectory: URL, label: String) throws {
        let standardizedBaseURL = baseDirectory.standardizedFileURL
        let standardizedBase = standardizedBaseURL.path
        let basePrefix = standardizedBase.hasSuffix("/") ? standardizedBase : standardizedBase + "/"
        let standardizedCandidateURL = candidateURL.standardizedFileURL
        let standardizedCandidate = standardizedCandidateURL.path
        guard standardizedCandidate.hasPrefix(basePrefix) else {
            throw DownloadFailure.fileSystem("Path escapes workspace directory: \(label)")
        }

        let fm = FileManager.default
        // 逐级检查基准目录之下的每一个相对子段（包含目标文件自身）：
        // attributesOfItem 使用 lstat 语义，即使遇到指向外部不存在路径的悬空符号链接也能准确识别为 .typeSymbolicLink。
        let relativeSuffix = String(standardizedCandidate.dropFirst(basePrefix.count))
        var currentURL = standardizedBaseURL
        for component in relativeSuffix.split(separator: "/", omittingEmptySubsequences: true) {
            currentURL.appendPathComponent(String(component), isDirectory: false)
            if let attrs = try? fm.attributesOfItem(atPath: currentURL.path),
               let fileType = attrs[.type] as? FileAttributeType,
               fileType == .typeSymbolicLink {
                throw DownloadFailure.fileSystem("Symlink is not allowed inside download directory: \(label)")
            }
        }

        if fm.fileExists(atPath: standardizedBase) {
            let realBase = standardizedBaseURL.resolvingSymlinksInPath().standardizedFileURL.path
            let realBasePrefix = realBase.hasSuffix("/") ? realBase : realBase + "/"
            var probe = standardizedCandidateURL
            while !fm.fileExists(atPath: probe.path) {
                let parent = probe.deletingLastPathComponent()
                if parent.path == probe.path { break }
                probe = parent
            }
            if fm.fileExists(atPath: probe.path) {
                let realProbe = probe.resolvingSymlinksInPath().standardizedFileURL.path
                guard realProbe == realBase || realProbe.hasPrefix(realBasePrefix) else {
                    throw DownloadFailure.fileSystem("Symlink path escapes workspace directory: \(label)")
                }
            }
        }
    }
}

/// 命名空间兼容入口，便于统一调用 ID 与相对路径安全校验。
public enum DownloadModels: Sendable {
    public static func isValidID(_ id: String) -> Bool {
        DownloadPathSecurity.isValidAssetID(id)
    }

    public static func isValidRelativePath(_ relativePath: String) -> Bool {
        DownloadPathSecurity.isValidRelativePath(relativePath)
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

    public static func isValidRelativePath(_ relativePath: String) -> Bool {
        DownloadPathSecurity.isValidRelativePath(relativePath)
    }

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
