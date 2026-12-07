import Foundation

public actor DownloadManifestStore {
    public static let workspaceDirectoryName = ".downloads"
    public static let manifestFileName = ".download-manifest.json"

    private let rootDirectory: URL
    private let fileManager: FileManager

    public init(rootDirectory: URL, fileManager: FileManager = .default) {
        self.rootDirectory = rootDirectory
        self.fileManager = fileManager
        BackgroundDownloadSession.shared.registerManifestRoot(rootDirectory)
    }

    public func workspaceRootDirectory() throws -> URL {
        let url = rootDirectory.appendingPathComponent(Self.workspaceDirectoryName, isDirectory: true)
        try ensureDirectory(url, excludedFromBackup: true)
        return url
    }

    public func workspaceDirectory(for assetID: String) throws -> URL {
        let validID = try validatedAssetID(assetID)
        let workspaceRoot = try workspaceRootDirectory()
        let url = workspaceRoot.appendingPathComponent(validID, isDirectory: true)
        try DownloadPathSecurity.assertContained(url, within: workspaceRoot, label: assetID)
        try ensureDirectory(url, excludedFromBackup: true)
        try DownloadPathSecurity.assertContained(url, within: workspaceRoot, label: assetID)
        return url
    }

    public func manifestURL(for assetID: String) throws -> URL {
        let workspace = try workspaceDirectory(for: assetID)
        let url = workspace.appendingPathComponent(Self.manifestFileName, isDirectory: false)
        try DownloadPathSecurity.assertContained(url, within: workspace, label: Self.manifestFileName)
        return url
    }

    public func partialFileURL(for assetID: String, relativePath: String) throws -> URL {
        let workspace = try workspaceDirectory(for: assetID)
        let url = try DownloadPathSecurity.containedFileURL(
            in: workspace,
            relativePath: relativePath,
            appendingExtension: "part"
        )
        try ensureDirectory(url.deletingLastPathComponent(), excludedFromBackup: true)
        try DownloadPathSecurity.assertContained(url, within: workspace, label: relativePath)
        return url
    }

    public func resumeDataURL(for assetID: String, relativePath: String) throws -> URL {
        let workspace = try workspaceDirectory(for: assetID)
        let url = try DownloadPathSecurity.containedFileURL(
            in: workspace,
            relativePath: relativePath,
            appendingExtension: "resumeData"
        )
        try ensureDirectory(url.deletingLastPathComponent(), excludedFromBackup: true)
        try DownloadPathSecurity.assertContained(url, within: workspace, label: relativePath)
        return url
    }

    public func stagingDirectory(for assetID: String) throws -> URL {
        let workspace = try workspaceDirectory(for: assetID)
        let url = workspace.appendingPathComponent("staging", isDirectory: true)
        try DownloadPathSecurity.assertContained(url, within: workspace, label: "staging")
        try ensureDirectory(url, excludedFromBackup: true)
        try DownloadPathSecurity.assertContained(url, within: workspace, label: "staging")
        return url
    }

    public func readManifest(for assetID: String) throws -> DownloadManifest? {
        let url = try rawManifestURL(for: assetID)
        guard fileManager.fileExists(atPath: url.path) else { return nil }

        do {
            let data = try Data(contentsOf: url)
            let manifest = try JSONDecoder.downloadManifestDecoder.decode(DownloadManifest.self, from: data)
            guard manifest.schemaVersion <= DownloadManifest.currentSchemaVersion else {
                throw DownloadFailure.manifestCorrupt(
                    "schema v\(manifest.schemaVersion) > v\(DownloadManifest.currentSchemaVersion)"
                )
            }
            var seenRelativePaths = Set<String>()
            for file in manifest.files {
                guard DownloadPathSecurity.isValidRelativePath(file.relativePath) else {
                    throw DownloadFailure.manifestCorrupt("invalid relative path in manifest: \(file.relativePath)")
                }
                guard seenRelativePaths.insert(file.relativePath).inserted else {
                    throw DownloadFailure.manifestCorrupt("duplicate relative path in manifest: \(file.relativePath)")
                }
            }
            return manifest
        } catch let failure as DownloadFailure {
            throw failure
        } catch {
            throw DownloadFailure.manifestCorrupt(error.localizedDescription)
        }
    }

    public func resumeState(for assetID: String) throws -> DownloadResumeState? {
        guard let manifest = try readManifest(for: assetID) else { return nil }

        var downloadedBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var hasUnknownTotal = false
        var resumableFileCount = 0

        for file in manifest.files where file.state != .complete {
            let partialURL = try partialFileURL(for: assetID, relativePath: file.relativePath)
            let partialBytes = fileSize(at: partialURL)
            let expectedBytes = file.metadata?.contentLength ?? file.expectedBytes
            let bytes = clampedResumeBytes(max(partialBytes, file.downloadedBytes), expectedBytes: expectedBytes)
            guard bytes > 0 else { continue }

            downloadedBytes += bytes
            resumableFileCount += 1

            if let expected = expectedBytes, expected > 0 {
                totalBytes += expected
            } else {
                hasUnknownTotal = true
            }
        }

        guard resumableFileCount > 0 else { return nil }
        return DownloadResumeState(
            downloadedBytes: downloadedBytes,
            totalBytes: hasUnknownTotal ? nil : totalBytes,
            resumableFileCount: resumableFileCount
        )
    }

    public func writeManifest(_ manifest: DownloadManifest, for assetID: String) throws {
        let url = try manifestURL(for: assetID)
        let data = try JSONEncoder.downloadManifestEncoder.encode(manifest)
        try atomicWrite(data, to: url)
    }

    public func purge(assetID: String) throws {
        let validID = try validatedAssetID(assetID)
        let workspaceRoot = try workspaceRootDirectory()
        let url = workspaceRoot.appendingPathComponent(validID, isDirectory: true)
        try DownloadPathSecurity.assertContained(url, within: workspaceRoot, label: assetID)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    public func pruneOrphans(knownAssetIDs: Set<String>) throws {
        let workspaceRoot = try workspaceRootDirectory()
        let knownDirectoryNames = Set(knownAssetIDs.map(sanitizedAssetID))
        guard let children = try? fileManager.contentsOfDirectory(
            at: workspaceRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for child in children {
            let values = try child.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { continue }
            guard !knownDirectoryNames.contains(child.lastPathComponent) else { continue }
            try fileManager.removeItem(at: child)
        }
    }

    private func ensureDirectory(_ url: URL, excludedFromBackup: Bool) throws {
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }

        guard excludedFromBackup else { return }
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutableURL.setResourceValues(values)
    }

    private func rawWorkspaceDirectory(for assetID: String) throws -> URL {
        let validID = try validatedAssetID(assetID)
        let workspaceRoot = rootDirectory.appendingPathComponent(Self.workspaceDirectoryName, isDirectory: true)
        let url = workspaceRoot.appendingPathComponent(validID, isDirectory: true)
        try DownloadPathSecurity.assertContained(url, within: workspaceRoot, label: assetID)
        return url
    }

    private func rawManifestURL(for assetID: String) throws -> URL {
        let workspace = try rawWorkspaceDirectory(for: assetID)
        let url = workspace.appendingPathComponent(Self.manifestFileName, isDirectory: false)
        try DownloadPathSecurity.assertContained(url, within: workspace, label: Self.manifestFileName)
        return url
    }

    private func fileSize(at url: URL) -> Int64 {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            return 0
        }
        if let number = attributes[.size] as? NSNumber {
            return number.int64Value
        }
        return (attributes[.size] as? Int64) ?? 0
    }

    private func clampedResumeBytes(_ bytes: Int64, expectedBytes: Int64?) -> Int64 {
        let positiveBytes = max(0, bytes)
        guard let expectedBytes, expectedBytes > 0 else { return positiveBytes }
        return min(positiveBytes, expectedBytes)
    }

    private func atomicWrite(_ data: Data, to destinationURL: URL) throws {
        let parentDirectory = destinationURL.deletingLastPathComponent()
        try ensureDirectory(parentDirectory, excludedFromBackup: true)

        let temporaryURL = parentDirectory
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")

        do {
            try data.write(to: temporaryURL, options: [.completeFileProtectionUntilFirstUserAuthentication])
            if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: destinationURL)
            }
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw DownloadFailure.fileSystem(error.localizedDescription)
        }
    }

    private func validatedAssetID(_ assetID: String) throws -> String {
        guard DownloadPathSecurity.isValidAssetID(assetID) else {
            throw DownloadFailure.fileSystem("Invalid download asset ID: \(assetID)")
        }
        return assetID
    }

    private func sanitizedAssetID(_ assetID: String) -> String {
        if DownloadPathSecurity.isValidAssetID(assetID) {
            return assetID
        }
        let scalars = assetID.unicodeScalars.map { scalar -> String in
            let v = scalar.value
            let isDigit = v >= 0x30 && v <= 0x39
            let isUpper = v >= 0x41 && v <= 0x5A
            let isLower = v >= 0x61 && v <= 0x7A
            let isSymbol = v == 0x2E || v == 0x5F || v == 0x2D
            return (isDigit || isUpper || isLower || isSymbol) ? String(scalar) : "_"
        }
        let sanitized = scalars.joined()
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." || sanitized.allSatisfy({ $0 == "." }) {
            return "_invalid_asset_"
        }
        return sanitized
    }
}

public extension JSONEncoder {
    static var downloadManifestEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

public extension JSONDecoder {
    static var downloadManifestDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
