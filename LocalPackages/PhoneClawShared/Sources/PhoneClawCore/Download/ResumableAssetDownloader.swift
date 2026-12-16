import CryptoKit
import Foundation
import os

public actor ResumableAssetDownloader {
    private let manifestStore: DownloadManifestStore
    private let observer: any DownloadObserver
    private let fileManager: FileManager
    private let urlSession: URLSession
    private let backgroundSession: BackgroundDownloadSession

    public init(
        manifestStore: DownloadManifestStore,
        observer: any DownloadObserver = NoopDownloadObserver(),
        fileManager: FileManager = .default,
        urlSession: URLSession = .shared,
        backgroundSession: BackgroundDownloadSession = .shared
    ) {
        self.manifestStore = manifestStore
        self.observer = observer
        self.fileManager = fileManager
        self.urlSession = urlSession
        self.backgroundSession = backgroundSession
    }

    public func download(asset: DownloadAsset) async throws -> DownloadProgressSnapshot {
        guard !asset.files.isEmpty else {
            throw DownloadFailure.invalidResponse("Download asset has no files")
        }
        guard DownloadPathSecurity.isValidAssetID(asset.id) else {
            throw DownloadFailure.fileSystem("Invalid download asset ID: \(asset.id)")
        }
        try validateAssetSecurity(asset)

        try fileManager.createDirectory(at: asset.destinationDirectory, withIntermediateDirectories: true)
        excludeFromBackup(asset.destinationDirectory)
        var manifest = try await readManifestOrRestart(assetID: asset.id)
            ?? freshManifest(for: asset, now: Date())
        try await preflightDiskSpace(for: asset, manifest: manifest)

        let totalBytes = totalExpectedBytes(for: asset)
        var completedFiles = 0
        var completedBytes: Int64 = 0

        for file in asset.files {
            let finalURL = try DownloadPathSecurity.containedFileURL(
                in: asset.destinationDirectory,
                relativePath: file.relativePath
            )
            if isCompletedDestinationFileUsable(
                finalURL,
                expectedSize: file.expectedSize,
                expectedSHA256: file.expectedSHA256
            ) {
                excludeFromBackup(finalURL)
                completedFiles += 1
                completedBytes += fileSize(finalURL)
                continue
            }

            let result = try await downloadFile(
                file,
                asset: asset,
                manifest: manifest,
                completedFiles: completedFiles,
                completedBytes: completedBytes,
                totalBytes: totalBytes
            )
            manifest = result.manifest
            completedFiles += 1
            completedBytes += result.bytesWritten
        }

        let snapshot = DownloadProgressSnapshot(
            assetID: asset.id,
            completedFileCount: completedFiles,
            totalFileCount: asset.files.count,
            downloadedBytes: completedBytes,
            totalBytes: completedBytes,
            bytesPerSecond: nil,
            activeFilePath: nil,
            activeSourceLabel: nil,
            phase: .complete,
            updatedAt: Date()
        )
        if !asset.preservesWorkspaceOnCompletion {
            try await manifestStore.purge(assetID: asset.id)
        }
        return snapshot
    }

    public func pause(assetID: String) async {
        // Cancellation is driven by the caller's Task. The downloader persists a
        // paused manifest when that cancellation is observed in the transfer loop.
    }

    public func purge(assetID: String) async throws {
        try await manifestStore.purge(assetID: assetID)
    }

    public func pruneOrphans(knownAssetIDs: Set<String>) async throws {
        try await manifestStore.pruneOrphans(knownAssetIDs: knownAssetIDs)
    }

    private func downloadFile(
        _ file: DownloadFile,
        asset: DownloadAsset,
        manifest: DownloadManifest,
        completedFiles: Int,
        completedBytes: Int64,
        totalBytes: Int64?
    ) async throws -> (manifest: DownloadManifest, bytesWritten: Int64) {
        let partialURL = try await manifestStore.partialFileURL(for: asset.id, relativePath: file.relativePath)
        let finalURL = try DownloadPathSecurity.containedFileURL(
            in: asset.destinationDirectory,
            relativePath: file.relativePath
        )
        try fileManager.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try DownloadPathSecurity.assertContained(finalURL, within: asset.destinationDirectory, label: file.relativePath)

        var currentManifest = manifest
        if let recovered = try await finalizeRecoveredPartialIfComplete(
            file: file,
            asset: asset,
            partialURL: partialURL,
            finalURL: finalURL,
            manifest: currentManifest
        ) {
            return recovered
        }
        var lastError: Error?
        var previousSource: DownloadFile.Source?
        var sources = orderedSources(file.sources)

        if let selectedSourceLabel = currentManifest.files.first(where: { $0.relativePath == file.relativePath })?.selectedSourceLabel,
           let index = sources.firstIndex(where: { $0.label == selectedSourceLabel }) {
            sources.insert(sources.remove(at: index), at: 0)
        }

        for (attempt, source) in sources.enumerated() {
            if let previousSource {
                await observer.onSourceSwitch(
                    assetID: asset.id,
                    filePath: file.relativePath,
                    from: previousSource,
                    to: source,
                    reason: lastError.map(downloadFailure(from:))
                )
            }
            previousSource = source

            do {
                let isLastSource = (attempt == sources.count - 1)
                let plan = try await resumePlan(
                    assetID: asset.id,
                    file: file,
                    source: source,
                    partialURL: partialURL,
                    manifest: currentManifest
                )

                if plan.restart {
                    try? fileManager.removeItem(at: partialURL)
                    if let resumeDataURL = try? await manifestStore.resumeDataURL(for: asset.id, relativePath: file.relativePath) {
                        try? fileManager.removeItem(at: resumeDataURL)
                    }
                }

                let result: (manifest: DownloadManifest, bytesWritten: Int64, expectedBytes: Int64?, metadata: DownloadFileMetadata?)
                do {
                    result = try await transfer(
                        file: file,
                        asset: asset,
                        source: source,
                        partialURL: partialURL,
                        initialOffset: plan.restart ? 0 : plan.offset,
                        metadata: plan.metadata,
                        manifest: currentManifest,
                        completedFiles: completedFiles,
                        completedBytes: completedBytes,
                        totalBytes: totalBytes,
                        allowsResumeData: !plan.restart,
                        acceptFull200OnRangeRequest: isLastSource
                    )
                } catch let failure as DownloadFailure where failure.isRecoverableRangeRestartFailure {
                    // Stale partial caused HTTP 416 or 206 Range/ETag TOCTOU mismatch:
                    // purge corrupted partial/resumeData and retry once cleanly from byte 0 on this source.
                    currentManifest = await resetCorruptedPartialArtifacts(
                        asset: asset,
                        file: file,
                        partialURL: partialURL,
                        manifest: currentManifest,
                        selectedSourceLabel: source.label
                    )
                    result = try await transfer(
                        file: file,
                        asset: asset,
                        source: source,
                        partialURL: partialURL,
                        initialOffset: 0,
                        metadata: plan.metadata,
                        manifest: currentManifest,
                        completedFiles: completedFiles,
                        completedBytes: completedBytes,
                        totalBytes: totalBytes,
                        allowsResumeData: false,
                        acceptFull200OnRangeRequest: true
                    )
                }
                currentManifest = result.manifest

                if let magicViolation = DownloadPathSecurity.nativeExecutableMagicViolation(inFileAt: partialURL) {
                    currentManifest = await resetCorruptedPartialArtifacts(
                        asset: asset,
                        file: file,
                        partialURL: partialURL,
                        manifest: currentManifest,
                        selectedSourceLabel: source.label
                    )
                    throw DownloadFailure.invalidResponse(
                        "DownloadAsset[\(asset.id)] rejected native executable content in '\(file.relativePath)': \(magicViolation)"
                    )
                }

                let verifiedSHA256 = try await verifyExpectedSHA256IfRequired(
                    file: file,
                    at: partialURL
                ) {
                    currentManifest = await resetCorruptedPartialArtifacts(
                        asset: asset,
                        file: file,
                        partialURL: partialURL,
                        manifest: currentManifest,
                        selectedSourceLabel: source.label
                    )
                }

                try DownloadPathSecurity.assertContained(finalURL, within: asset.destinationDirectory, label: file.relativePath)
                try replaceItemAtomically(at: finalURL, with: partialURL)
                excludeFromBackup(finalURL.deletingLastPathComponent())
                excludeFromBackup(finalURL)

                let finalMetadata: DownloadFileMetadata? = result.metadata.map { meta in
                    DownloadFileMetadata(
                        sourceURL: meta.sourceURL,
                        sourceHost: meta.sourceHost,
                        etag: meta.etag,
                        contentLength: meta.contentLength,
                        lastModified: meta.lastModified,
                        checksumSHA256: verifiedSHA256 ?? meta.checksumSHA256,
                        updatedAt: meta.updatedAt
                    )
                }

                currentManifest = updatedManifest(
                    currentManifest,
                    asset: asset,
                    replacing: DownloadManifestFile(
                        relativePath: file.relativePath,
                        state: .complete,
                        downloadedBytes: result.bytesWritten,
                        expectedBytes: result.expectedBytes,
                        selectedSourceLabel: source.label,
                        metadata: finalMetadata
                    )
                )
                try await manifestStore.writeManifest(currentManifest, for: asset.id)
                return (currentManifest, result.bytesWritten)
            } catch {
                if isCancellation(error) {
                    let latestManifest = (try? await manifestStore.readManifest(for: asset.id)) ?? currentManifest
                    let existingEntry = latestManifest.files.first(where: { $0.relativePath == file.relativePath })
                    let bytes = max(fileSize(partialURL), existingEntry?.downloadedBytes ?? 0)
                    currentManifest = updatedManifest(
                        latestManifest,
                        asset: asset,
                        replacing: DownloadManifestFile(
                            relativePath: file.relativePath,
                            state: .paused,
                            downloadedBytes: bytes,
                            expectedBytes: existingEntry?.expectedBytes ?? file.expectedSize,
                            selectedSourceLabel: source.label,
                            metadata: existingEntry?.metadata
                        )
                    )
                    try? await manifestStore.writeManifest(currentManifest, for: asset.id)
                    throw CancellationError()
                }

                lastError = error
                let failure = downloadFailure(from: error)
                await observer.onRetry(
                    assetID: asset.id,
                    filePath: file.relativePath,
                    source: source,
                    attempt: attempt + 1,
                    error: failure
                )
                let latestManifest = (try? await manifestStore.readManifest(for: asset.id)) ?? currentManifest
                let existingEntry = latestManifest.files.first(where: { $0.relativePath == file.relativePath })
                let bytes = max(fileSize(partialURL), existingEntry?.downloadedBytes ?? 0)
                currentManifest = updatedManifest(
                    latestManifest,
                    asset: asset,
                    replacing: DownloadManifestFile(
                        relativePath: file.relativePath,
                        state: .failed,
                        downloadedBytes: bytes,
                        expectedBytes: existingEntry?.expectedBytes ?? file.expectedSize,
                        selectedSourceLabel: source.label,
                        metadata: existingEntry?.metadata
                    )
                )
                try? await manifestStore.writeManifest(currentManifest, for: asset.id)
            }
        }

        let failure = downloadFailure(from: lastError ?? DownloadFailure.invalidResponse("No source succeeded"))
        await observer.onFailure(assetID: asset.id, failure: failure)
        throw lastError ?? failure
    }

    private func transfer(
        file: DownloadFile,
        asset: DownloadAsset,
        source: DownloadFile.Source,
        partialURL: URL,
        initialOffset: Int64,
        metadata: DownloadFileMetadata?,
        manifest: DownloadManifest,
        completedFiles: Int,
        completedBytes: Int64,
        totalBytes: Int64?,
        allowsResumeData: Bool = true,
        acceptFull200OnRangeRequest: Bool = false
    ) async throws -> (
        manifest: DownloadManifest,
        bytesWritten: Int64,
        expectedBytes: Int64?,
        metadata: DownloadFileMetadata?
    ) {
        var request = URLRequest(url: source.url)
        let offset = initialOffset
        let resumeDataURL = try await manifestStore.resumeDataURL(for: asset.id, relativePath: file.relativePath)
        let manifestEntry = manifest.files.first { $0.relativePath == file.relativePath }
        let knownExpectedBytes = manifestEntry?.metadata?.contentLength ?? manifestEntry?.expectedBytes ?? file.expectedSize
        let resumeDataSourceMatches =
            manifestEntry?.selectedSourceLabel == source.label &&
            (manifestEntry?.metadata?.sourceURL == nil || manifestEntry?.metadata?.sourceURL == source.url)
        let resumeData = allowsResumeData && offset == 0 && resumeDataSourceMatches
            ? (try? Data(contentsOf: resumeDataURL))
            : nil
        let usingResumeData = resumeData?.isEmpty == false
        let resumeDataProgressBase = usingResumeData
            ? clampedDownloadedBytes(max(offset, manifestEntry?.downloadedBytes ?? 0), expectedBytes: knownExpectedBytes)
            : 0
        if offset == 0 && (!allowsResumeData || !resumeDataSourceMatches) {
            try? fileManager.removeItem(at: resumeDataURL)
        }

        if offset > 0, !usingResumeData {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            if let ifRange = metadata?.etag ?? metadata?.lastModified {
                request.setValue(ifRange, forHTTPHeaderField: "If-Range")
            }
        }

        let normalizer = BackgroundDownloadProgressNormalizer(
            usingResumeData: usingResumeData,
            rangeOffset: offset,
            resumeBase: resumeDataProgressBase,
            expectedBytes: knownExpectedBytes
        )
        let tracker = DownloadProgressAccumulator(
            downloadedBytes: usingResumeData ? resumeDataProgressBase : offset,
            expectedBytes: knownExpectedBytes
        )
        let manifestURL = try await manifestStore.manifestURL(for: asset.id)
        let progressThrottler = ProgressPersistenceThrottler(
            assetID: asset.id,
            manifestStore: manifestStore,
            observer: observer,
            minimumPersistInterval: 0.25
        )
        let handle = backgroundSession.start(
            request: request,
            resumeData: resumeData,
            context: BackgroundDownloadTaskContext(
                assetID: asset.id,
                relativePath: file.relativePath,
                sourceLabel: source.label,
                sourceURL: source.url,
                partialFilePath: partialURL.path,
                resumeDataFilePath: resumeDataURL.path,
                manifestFilePath: manifestURL.path,
                rangeOffset: offset,
                usesResumeData: usingResumeData
            )
        ) { bytesWritten, totalBytesExpected in
            let expectedBytes: Int64? = {
                if totalBytesExpected > 0 {
                    if usingResumeData {
                        return expectedBytesForResumeDataProgress(
                            taskBytesExpected: totalBytesExpected,
                            resumeBase: resumeDataProgressBase,
                            declaredExpectedBytes: knownExpectedBytes
                        )
                    }
                    return offset + totalBytesExpected
                }
                return knownExpectedBytes
            }()
            let normalizedProgress = normalizer.progress(
                taskBytesWritten: bytesWritten,
                taskBytesExpected: totalBytesExpected,
                currentExpectedBytes: expectedBytes
            )
            let progress = tracker.update(
                downloadedBytes: normalizedProgress.downloadedBytes,
                expectedBytes: expectedBytes,
                resetBaseline: normalizedProgress.resetBaseline
            )
            let downloadedBytes = progress.downloadedBytes
            let bytesPerSecond = progress.bytesPerSecond

            let updated = updatedManifestForProgress(
                manifest,
                asset: asset,
                file: file,
                source: source,
                downloadedBytes: downloadedBytes,
                expectedBytes: expectedBytes,
                metadata: metadata
            )
            let snapshot = DownloadProgressSnapshot(
                assetID: asset.id,
                completedFileCount: completedFiles,
                totalFileCount: asset.files.count,
                downloadedBytes: completedBytes + downloadedBytes,
                totalBytes: adjustedTotalBytes(
                    configuredTotalBytes: totalBytes,
                    completedBytes: completedBytes,
                    file: file,
                    expectedBytes: expectedBytes
                ),
                bytesPerSecond: bytesPerSecond,
                activeFilePath: file.relativePath,
                activeSourceLabel: source.label,
                phase: .downloading,
                updatedAt: Date()
            )
            progressThrottler.enqueue(manifest: updated, snapshot: snapshot)
        }

        let result: BackgroundDownloadResult
        do {
            result = try await handle.wait()
            await progressThrottler.stop()
            try? fileManager.removeItem(at: resumeDataURL)
        } catch let error as BackgroundDownloadError {
            await progressThrottler.stop()
            if let resumeData = error.resumeData {
                try? resumeData.write(to: resumeDataURL, options: [.atomic])
            }
            if error.isCancellation {
                throw CancellationError()
            }
            throw error.underlyingError ?? error
        } catch {
            await progressThrottler.stop()
            throw error
        }

        let httpResponse = result.response
        guard let temporaryFileURL = result.fileURL else {
            throw DownloadFailure.invalidResponse("Missing downloaded file")
        }
        defer {
            try? fileManager.removeItem(at: temporaryFileURL)
        }

        if offset > 0, !usingResumeData, httpResponse.statusCode == 416 {
            throw DownloadFailure.validatorMismatch(
                expected: "valid byte range from \(offset)",
                actual: "HTTP 416",
                field: "Range"
            )
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw DownloadFailure.httpStatus(httpResponse.statusCode)
        }

        let serverReturnedFullBodyForRangeRequest = offset > 0 && !usingResumeData && httpResponse.statusCode == 200
        if offset > 0, !usingResumeData, httpResponse.statusCode != 206 {
            if !(serverReturnedFullBodyForRangeRequest && acceptFull200OnRangeRequest) {
                throw DownloadFailure.validatorMismatch(
                    expected: "206 Partial Content",
                    actual: "HTTP \(httpResponse.statusCode)",
                    field: "Range"
                )
            }
        }

        // resumeData 模式下我们不知道 URLSession 实际用的 offset, Content-Length
        // 是剩余字节数而非整文件长度; 必须 requireContentRangeForTotalLength
        // 把 contentLength 限定为只能来自 Content-Range total。
        let effectiveOffsetForMetadata: Int64 = (usingResumeData || serverReturnedFullBodyForRangeRequest) ? 0 : offset
        let responseMetadata = makeMetadata(
            from: httpResponse,
            source: source,
            offset: effectiveOffsetForMetadata,
            requireContentRangeForTotalLength: usingResumeData
        )

        // serverAuthoritativeBytes: 只接受这次下载里 HTTP 服务器给出的大小
        //   — 来自当前 GET 响应的 Content-Length / Content-Range
        //   — 或 resumePlan 阶段 HEAD probe 拿到的 metadata.contentLength
        // 绝不接受常量 (file.expectedSize) 或上一次 manifest 里的 stale 值。
        // 只有它非 nil 时才参与 finalSizeMismatch 硬校验, 不然信任下载字节数。
        let serverAuthoritativeBytes = responseMetadata.contentLength ?? metadata?.contentLength

        // expectedBytes: 给进度 UI / manifest 估算用, 允许常量兜底。
        // 这个值不参与硬校验。
        let expectedBytes = serverAuthoritativeBytes ?? tracker.expectedBytes ?? file.expectedSize

        if offset > 0, !usingResumeData, !serverReturnedFullBodyForRangeRequest {
            if let contentRange = header("Content-Range", from: httpResponse),
               let bounds = parseContentRangeBounds(contentRange),
               bounds.start != offset {
                throw DownloadFailure.validatorMismatch(
                    expected: "bytes \(offset)-...",
                    actual: contentRange,
                    field: "Content-Range"
                )
            }
            if let storedMeta = metadata,
               !validatorsCompatibleForRangeAppend(stored: storedMeta, current: responseMetadata) {
                throw DownloadFailure.validatorMismatch(
                    expected: storedMeta.etag ?? storedMeta.lastModified ?? storedMeta.checksumSHA256 ?? "matching validator",
                    actual: responseMetadata.etag ?? responseMetadata.lastModified ?? responseMetadata.checksumSHA256 ?? "mismatched validator",
                    field: "Range-Validator"
                )
            }
            try appendDownloadedFile(temporaryFileURL, to: partialURL)
        } else {
            try? fileManager.removeItem(at: partialURL)
            try fileManager.moveItem(at: temporaryFileURL, to: partialURL)
        }
        try? fileManager.removeItem(at: temporaryFileURL)

        let bytesReceived = fileSize(partialURL)
        // 硬校验只在我们有 server-authoritative 大小时才进行。
        // 没拿到 Content-Length (e.g. ModelScope 某些时段, 代理 strip)
        // 就信任下载字节数 — 比删了刚下完的文件再换源好得多。
        if let authBytes = serverAuthoritativeBytes,
           let sizeMismatch = finalSizeMismatch(bytesReceived, expectedBytes: authBytes) {
            BackgroundDownloadSession.logDebug("[ResumableAssetDownloader] file-size mismatch — deleting partial. " +
                  "source=\(source.label) actual=\(bytesReceived) expected=\(authBytes) " +
                  "tolerance_band=\(sizeMismatch.expected)")
            try? fileManager.removeItem(at: partialURL)
            try? fileManager.removeItem(at: resumeDataURL)
            let resetManifest = updatedManifest(
                (try? await manifestStore.readManifest(for: asset.id)) ?? manifest,
                asset: asset,
                replacing: DownloadManifestFile(
                    relativePath: file.relativePath,
                    state: .pending,
                    downloadedBytes: 0,
                    expectedBytes: expectedBytes,
                    selectedSourceLabel: source.label,
                    metadata: responseMetadata
                )
            )
            try? await manifestStore.writeManifest(resetManifest, for: asset.id)
            throw DownloadFailure.validatorMismatch(
                expected: sizeMismatch.expected,
                actual: sizeMismatch.actual,
                field: "file-size"
            )
        } else if serverAuthoritativeBytes == nil {
            BackgroundDownloadSession.logDebug("[ResumableAssetDownloader] no Content-Length from \(source.label) — " +
                  "skipping size validation, trusting received \(bytesReceived) bytes")
        }

        var currentManifest = (try? await manifestStore.readManifest(for: asset.id)) ?? manifest
        currentManifest = try await persistProgress(
            manifest: currentManifest,
            asset: asset,
            file: file,
            source: source,
            bytesReceived: bytesReceived,
            expectedBytes: expectedBytes,
            metadata: responseMetadata,
            completedFiles: completedFiles,
            completedBytes: completedBytes,
            totalBytes: totalBytes,
            bytesPerSecond: 0
        )

        return (currentManifest, bytesReceived, expectedBytes, responseMetadata)
    }

    private func persistProgress(
        manifest: DownloadManifest,
        asset: DownloadAsset,
        file: DownloadFile,
        source: DownloadFile.Source,
        bytesReceived: Int64,
        expectedBytes: Int64?,
        metadata: DownloadFileMetadata?,
        completedFiles: Int,
        completedBytes: Int64,
        totalBytes: Int64?,
        bytesPerSecond: Double
    ) async throws -> DownloadManifest {
        let updated = updatedManifest(
            manifest,
            asset: asset,
            replacing: DownloadManifestFile(
                relativePath: file.relativePath,
                state: .downloading,
                downloadedBytes: bytesReceived,
                expectedBytes: expectedBytes,
                selectedSourceLabel: source.label,
                metadata: metadata
            )
        )
        try await manifestStore.writeManifest(updated, for: asset.id)
        await observer.onProgress(
            DownloadProgressSnapshot(
                assetID: asset.id,
                completedFileCount: completedFiles,
                totalFileCount: asset.files.count,
                downloadedBytes: completedBytes + bytesReceived,
                totalBytes: adjustedTotalBytes(
                    configuredTotalBytes: totalBytes,
                    completedBytes: completedBytes,
                    file: file,
                    expectedBytes: expectedBytes
                ),
                bytesPerSecond: bytesPerSecond > 0 ? bytesPerSecond : nil,
                activeFilePath: file.relativePath,
                activeSourceLabel: source.label,
                phase: .downloading,
                updatedAt: Date()
            )
        )
        return updated
    }

    private func resumePlan(
        assetID: String,
        file: DownloadFile,
        source: DownloadFile.Source,
        partialURL: URL,
        manifest: DownloadManifest
    ) async throws -> (offset: Int64, metadata: DownloadFileMetadata?, restart: Bool) {
        let existingBytes = fileSize(partialURL)
        guard existingBytes > 0 else { return (0, nil, false) }

        // 早期 oversized partial 检测: 落盘字节比 expected 还多 → 必然是脏数据
        // (上一次 bug 导致写超 / 不同源拼接残留 / 手动写错). 直接 restart, 不依赖
        // 服务器 HEAD 校验 — HF mirror 经 CloudFront 重定向时 HEAD 不一定返回
        // Content-Length, 拿不到 currentLength 就漏检, 然后 Range: bytes=existing-
        // 落到服务器上是越界请求 → 416 死循环。
        if let expected = file.expectedSize, existingBytes > expected {
            return (0, nil, true)
        }

        guard let entry = manifest.files.first(where: { $0.relativePath == file.relativePath }) else {
            return (existingBytes, nil, false)
        }

        let headMetadata = try? await fetchHeadMetadata(for: source)

        guard let storedMetadata = entry.metadata else {
            if let headMetadata {
                if let currentLength = headMetadata.contentLength, currentLength < existingBytes {
                    return (0, headMetadata, true)
                }
                return (existingBytes, headMetadata, false)
            }

            return (existingBytes, nil, false)
        }

        if let headMetadata, validatorsMatch(stored: storedMetadata, current: headMetadata) {
            return (existingBytes, headMetadata, false)
        }

        if headMetadata == nil {
            return (existingBytes, storedMetadata.sourceURL == source.url ? storedMetadata : nil, false)
        }

        // storedMetadata != nil && headMetadata != nil && !validatorsMatch(...):
        // The remote object's strong validator (ETag / checksum / Last-Modified / Content-Length) changed.
        // Never concatenate an older partial prefix with a newer version's suffix — restart cleanly from byte 0.
        return (0, headMetadata, true)
    }

    private func finalizeRecoveredPartialIfComplete(
        file: DownloadFile,
        asset: DownloadAsset,
        partialURL: URL,
        finalURL: URL,
        manifest: DownloadManifest
    ) async throws -> (manifest: DownloadManifest, bytesWritten: Int64)? {
        let partialBytes = fileSize(partialURL)
        guard partialBytes > 0 else { return nil }

        let entry = manifest.files.first(where: { $0.relativePath == file.relativePath })
        let expectedBytes = entry?.metadata?.contentLength ?? entry?.expectedBytes ?? file.expectedSize
        guard let expectedBytes, expectedBytes > 0,
              finalSizeMismatch(partialBytes, expectedBytes: expectedBytes) == nil else {
            return nil
        }

        if let magicViolation = DownloadPathSecurity.nativeExecutableMagicViolation(inFileAt: partialURL) {
            _ = await resetCorruptedPartialArtifacts(
                asset: asset,
                file: file,
                partialURL: partialURL,
                manifest: manifest,
                selectedSourceLabel: entry?.selectedSourceLabel
            )
            throw DownloadFailure.invalidResponse(
                "DownloadAsset[\(asset.id)] rejected rehydrated native executable content in '\(file.relativePath)': \(magicViolation)"
            )
        }
        let verifiedSHA256 = try await verifyExpectedSHA256IfRequired(
            file: file,
            at: partialURL
        ) {
            _ = await resetCorruptedPartialArtifacts(
                asset: asset,
                file: file,
                partialURL: partialURL,
                manifest: manifest,
                selectedSourceLabel: entry?.selectedSourceLabel
            )
        }
        try DownloadPathSecurity.assertContained(finalURL, within: asset.destinationDirectory, label: file.relativePath)
        try replaceItemAtomically(at: finalURL, with: partialURL)
        excludeFromBackup(finalURL.deletingLastPathComponent())
        excludeFromBackup(finalURL)
        let recoveredMetadata: DownloadFileMetadata? = entry?.metadata.map { meta in
            DownloadFileMetadata(
                sourceURL: meta.sourceURL,
                sourceHost: meta.sourceHost,
                etag: meta.etag,
                contentLength: meta.contentLength,
                lastModified: meta.lastModified,
                checksumSHA256: verifiedSHA256 ?? meta.checksumSHA256,
                updatedAt: meta.updatedAt
            )
        }
        let updated = updatedManifest(
            manifest,
            asset: asset,
            replacing: DownloadManifestFile(
                relativePath: file.relativePath,
                state: .complete,
                downloadedBytes: partialBytes,
                expectedBytes: expectedBytes,
                selectedSourceLabel: entry?.selectedSourceLabel,
                metadata: recoveredMetadata
            )
        )
        try await manifestStore.writeManifest(updated, for: asset.id)
        BackgroundDownloadSession.logDebug("[Download] finalized rehydrated partial asset=\(asset.id) file=\(file.relativePath)")
        return (updated, partialBytes)
    }

    private func resetCorruptedPartialArtifacts(
        asset: DownloadAsset,
        file: DownloadFile,
        partialURL: URL,
        manifest: DownloadManifest,
        selectedSourceLabel: String?
    ) async -> DownloadManifest {
        try? fileManager.removeItem(at: partialURL)
        if let resumeDataURL = try? await manifestStore.resumeDataURL(for: asset.id, relativePath: file.relativePath) {
            try? fileManager.removeItem(at: resumeDataURL)
        }
        let latestManifest = (try? await manifestStore.readManifest(for: asset.id)) ?? manifest
        let existingEntry = latestManifest.files.first(where: { $0.relativePath == file.relativePath })
        let resetManifest = updatedManifest(
            latestManifest,
            asset: asset,
            replacing: DownloadManifestFile(
                relativePath: file.relativePath,
                state: .pending,
                downloadedBytes: 0,
                expectedBytes: existingEntry?.expectedBytes ?? file.expectedSize,
                selectedSourceLabel: selectedSourceLabel ?? existingEntry?.selectedSourceLabel,
                metadata: nil
            )
        )
        try? await manifestStore.writeManifest(resetManifest, for: asset.id)
        return resetManifest
    }

    private func fetchHeadMetadata(for source: DownloadFile.Source) async throws -> DownloadFileMetadata {
        var request = URLRequest(url: source.url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 20

        let (_, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DownloadFailure.invalidResponse("Missing HEAD response")
        }
        guard (200..<400).contains(httpResponse.statusCode) else {
            throw DownloadFailure.httpStatus(httpResponse.statusCode)
        }
        return makeMetadata(from: httpResponse, source: source, offset: 0)
    }

    private func validatorsCompatibleForRangeAppend(
        stored: DownloadFileMetadata,
        current: DownloadFileMetadata
    ) -> Bool {
        if let storedChecksum = stored.checksumSHA256,
           let currentChecksum = current.checksumSHA256,
           storedChecksum.caseInsensitiveCompare(currentChecksum) != .orderedSame {
            return false
        }
        if let storedETag = stored.etag,
           let currentETag = current.etag,
           storedETag != currentETag {
            return false
        }
        if let storedLength = stored.contentLength,
           let currentLength = current.contentLength,
           storedLength != currentLength {
            return false
        }
        if let storedModified = stored.lastModified,
           let currentModified = current.lastModified,
           storedModified != currentModified {
            return false
        }
        return true
    }

    private func validatorsMatch(stored: DownloadFileMetadata, current: DownloadFileMetadata) -> Bool {
        var comparedAnyValidator = false

        if let storedChecksum = stored.checksumSHA256,
           let currentChecksum = current.checksumSHA256 {
            comparedAnyValidator = true
            guard storedChecksum.caseInsensitiveCompare(currentChecksum) == .orderedSame else {
                return false
            }
            return true
        }
        if let storedETag = stored.etag, let currentETag = current.etag {
            comparedAnyValidator = true
            guard storedETag == currentETag else {
                return false
            }
        }
        if let storedLength = stored.contentLength,
           let currentLength = current.contentLength {
            comparedAnyValidator = true
            guard storedLength == currentLength else {
                return false
            }
        }
        if let storedModified = stored.lastModified,
           let currentModified = current.lastModified {
            comparedAnyValidator = true
            guard storedModified == currentModified else {
                return false
            }
        }
        return comparedAnyValidator
    }

    /// 把 HTTP 响应转换为 DownloadFileMetadata。
    ///
    /// **重要**: contentLength 字段只接受真正来自 HTTP 头 (Content-Length /
    /// Content-Range) 的值, **不会从常量回填**。如果服务器/镜像没给 Content-Length
    /// (e.g. 早期 ModelScope, 某些代理 strip 掉, chunked transfer encoding),
    /// 这里返回 contentLength = nil, 由调用方决定如何处理。
    ///
    /// 这条规则是 v1.3.2 修复的关键: 之前这里有 `?? fallbackExpectedSize` 兜底,
    /// 会把 PredefinedModels.swift 写死的"期望大小"(可能因 HF 重传而过时)
    /// 静默注入 contentLength, 导致下游 finalSizeMismatch 用陈旧常量做硬校验,
    /// 把刚下载完整的文件误判为大小不符 → 删除 partial → 自动换源重下 → 死循环。
    ///
    /// `requireContentRangeForTotalLength`: 当调用方使用 URLSession resumeData
    /// 续传时, 我们传的 `offset` 是 0 (因为真实 offset 由 URLSession 内部决定,
    /// 我们拿不到)。此时如果服务器只回 Content-Length 而没有 Content-Range,
    /// `offset + responseLength` 算出来的是 *剩余字节数*, 不是 *整文件长度*。
    /// 把这个错误值当 authoritative size 喂给 finalSizeMismatch, 会再次误删
    /// 完整下载。所以 resumeData 路径必须把这个标志置 true, 让此函数仅在拿到
    /// Content-Range total 时才填 contentLength, 避免被假权威污染。
    private func makeMetadata(
        from response: HTTPURLResponse,
        source: DownloadFile.Source,
        offset: Int64,
        requireContentRangeForTotalLength: Bool = false
    ) -> DownloadFileMetadata {
        let responseLength = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        let contentRangeTotal = header("Content-Range", from: response).flatMap(parseContentRangeTotal)
        // 严格 Content-Range 模式 (resumeData) — Content-Length 不可信, 只信 total。
        // 否则 (普通 GET / 已知 offset 的 Range GET) 用 offset + Content-Length 兜底。
        let totalLength: Int64? = requireContentRangeForTotalLength
            ? contentRangeTotal
            : (contentRangeTotal ?? responseLength.map { offset + $0 })

        let headerChecksum = normalizedHexSHA256(
            header("X-Amz-Checksum-SHA256", from: response)
                ?? header("X-Checksum-SHA256", from: response)
        )

        return DownloadFileMetadata(
            sourceURL: source.url,
            sourceHost: source.url.host,
            etag: header("ETag", from: response),
            contentLength: totalLength,
            lastModified: header("Last-Modified", from: response),
            checksumSHA256: headerChecksum,
            updatedAt: Date()
        )
    }

    private func parseContentRangeTotal(_ value: String) -> Int64? {
        guard let slashIndex = value.lastIndex(of: "/") else { return nil }
        let suffix = value[value.index(after: slashIndex)...]
        guard suffix != "*" else { return nil }
        return Int64(suffix)
    }

    private func parseContentRangeBounds(_ value: String) -> (start: Int64, end: Int64, total: Int64?)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard let slashIdx = rest.firstIndex(of: "/") else { return nil }
        let rangePart = rest[..<slashIdx]
        let totalPart = rest[rest.index(after: slashIdx)...]
        let endpoints = rangePart.split(separator: "-", maxSplits: 1)
        guard endpoints.count == 2,
              let start = Int64(endpoints[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(endpoints[1].trimmingCharacters(in: .whitespaces)),
              start >= 0,
              end >= start else {
            return nil
        }
        let total: Int64? = totalPart == "*" ? nil : Int64(totalPart.trimmingCharacters(in: .whitespaces))
        return (start, end, total)
    }

    private func header(_ name: String, from response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if String(describing: key).caseInsensitiveCompare(name) == .orderedSame {
                return String(describing: value)
            }
        }
        return nil
    }

    private func appendDownloadedFile(_ sourceURL: URL, to destinationURL: URL) throws {
        try fileManager.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: destinationURL.path) {
            fileManager.createFile(atPath: destinationURL.path, contents: nil)
        }

        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destinationURL)
        defer { try? output.close() }
        try output.seekToEnd()

        while true {
            let data = try input.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            try output.write(contentsOf: data)
        }
    }

    private func readManifestOrRestart(assetID: String) async throws -> DownloadManifest? {
        do {
            return try await manifestStore.readManifest(for: assetID)
        } catch let failure as DownloadFailure {
            if case .manifestCorrupt = failure {
                BackgroundDownloadSession.logDebug("[Download] Manifest corrupt for \(assetID); restarting asset download from 0")
                try await manifestStore.purge(assetID: assetID)
                return nil
            }
            throw failure
        }
    }

    private func validateAssetSecurity(_ asset: DownloadAsset) throws {
        var seenPaths = Set<String>()
        for file in asset.files {
            guard DownloadPathSecurity.isValidRelativePath(file.relativePath) else {
                throw DownloadFailure.fileSystem("Invalid relative download path: \(file.relativePath)")
            }
            guard seenPaths.insert(file.relativePath).inserted else {
                throw DownloadFailure.invalidResponse("Duplicate relative download path in asset[\(asset.id)]: \(file.relativePath)")
            }
            if let localViolation = DownloadPathSecurity.nativeBinaryViolationReason(forPath: file.relativePath) {
                throw DownloadFailure.invalidResponse(
                    "DownloadAsset[\(asset.id)] rejected native binary or unsafe path '\(file.relativePath)': \(localViolation)"
                )
            }
            guard !file.sources.isEmpty else {
                throw DownloadFailure.invalidResponse("DownloadAsset[\(asset.id)] file '\(file.relativePath)' has no sources")
            }
            for source in file.sources {
                guard DownloadPathSecurity.isValidHTTPSourceURL(source.url) else {
                    throw DownloadFailure.invalidURL(source.url.absoluteString)
                }
                let remotePath = source.url.path
                if !remotePath.isEmpty, remotePath != "/",
                   let remoteViolation = DownloadPathSecurity.nativeBinaryViolationReason(
                       forPath: remotePath,
                       allowLeadingSlash: true
                   ) {
                    throw DownloadFailure.invalidResponse(
                        "DownloadAsset[\(asset.id)] rejected native binary source '\(source.url.absoluteString)': \(remoteViolation)"
                    )
                }
            }
        }
    }

    private func isCompletedDestinationFileUsable(
        _ finalURL: URL,
        expectedSize: Int64?,
        expectedSHA256: String? = nil
    ) -> Bool {
        guard fileManager.fileExists(atPath: finalURL.path) else { return false }
        let size = fileSize(finalURL)
        if let expectedSize {
            guard size >= expectedSize * 9 / 10 else { return false }
        } else {
            guard size > 0 else { return false }
        }
        if let rawExpected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExpected.isEmpty {
            guard let expectedHash = normalizedHexSHA256(rawExpected),
                  let actualHash = try? streamingSHA256Hex(ofFileAt: finalURL),
                  actualHash == expectedHash else {
                return false
            }
        }
        return true
    }

    private func verifyExpectedSHA256IfRequired(
        file: DownloadFile,
        at fileURL: URL,
        onMismatch: () async -> Void
    ) async throws -> String? {
        guard let rawExpected = file.expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawExpected.isEmpty else {
            return nil
        }
        guard let expectedHash = normalizedHexSHA256(rawExpected) else {
            await onMismatch()
            throw DownloadFailure.validatorMismatch(
                expected: "64-character hex SHA-256",
                actual: rawExpected,
                field: "sha256"
            )
        }
        let actualHash = try streamingSHA256Hex(ofFileAt: fileURL)
        guard actualHash == expectedHash else {
            await onMismatch()
            throw DownloadFailure.validatorMismatch(
                expected: expectedHash,
                actual: actualHash,
                field: "sha256"
            )
        }
        return actualHash
    }

    private func normalizedHexSHA256(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 64,
              trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private func streamingSHA256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func replaceItemAtomically(at destinationURL: URL, with sourceURL: URL) throws {
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(
                destinationURL,
                withItemAt: sourceURL,
                backupItemName: nil,
                options: []
            )
        } else {
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
        }
    }

    private func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }
}

private extension DownloadFailure {
    var isRecoverableRangeRestartFailure: Bool {
        if case let .validatorMismatch(_, actual, field) = self {
            if field == "Range" && actual == "HTTP 416" {
                return true
            }
            if field == "Content-Range" || field == "Range-Validator" {
                return true
            }
        }
        return false
    }
}

extension ResumableAssetDownloader {

    /// 计算资产下载所需的峰值可用磁盘空间（包含 Range 续传期间临时文件与已有 `.part` 分片追加合并前的瞬时双倍剩余空间开销）。
    public func estimatedRequiredDiskBytes(for asset: DownloadAsset) async throws -> Int64 {
        let manifest = try? await manifestStore.readManifest(for: asset.id)
        return try await remainingExpectedBytes(for: asset, manifest: manifest)
    }

    private func preflightDiskSpace(for asset: DownloadAsset, manifest: DownloadManifest?) async throws {
        let required = try await remainingExpectedBytes(for: asset, manifest: manifest)
        guard required > 0 else { return }
        try DownloadPreflight.validateDiskSpace(requiredBytes: required, at: asset.destinationDirectory)
    }

    func remainingExpectedBytes(for asset: DownloadAsset, manifest: DownloadManifest?) async throws -> Int64 {
        let manifestEntries = Dictionary(
            (manifest?.files ?? []).map { ($0.relativePath, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        var required: Int64 = 0
        var maxRangeMergeScratchBytes: Int64 = 0
        for file in asset.files {
            guard let expected = file.expectedSize, expected > 0 else { continue }
            let finalURL = try DownloadPathSecurity.containedFileURL(
                in: asset.destinationDirectory,
                relativePath: file.relativePath
            )
            if isCompletedDestinationFileUsable(
                finalURL,
                expectedSize: expected,
                expectedSHA256: file.expectedSHA256
            ) {
                continue
            }

            let partialURL = try await manifestStore.partialFileURL(for: asset.id, relativePath: file.relativePath)
            let partialBytes = fileSize(partialURL)
            let alreadyOnDisk: Int64
            let usesRangeAppendMerge: Bool
            if partialBytes > expected {
                // 超出期望大小的异常脏分片会在续传计划中重置重下，不计入可复用空间。
                alreadyOnDisk = 0
                usesRangeAppendMerge = false
            } else if partialBytes > 0 {
                // 当磁盘已有非空 .part 分片时（无论是否残留旧 resumeData），transfer 均忽略 resumeData
                // 直接从 partialBytes 走 Range 续传并经临时文件追加合并，必须严格按 partialBytes 核算剩余量与合并峰值空间。
                alreadyOnDisk = partialBytes
                usesRangeAppendMerge = true
            } else {
                let resumeDataURL = try await manifestStore.resumeDataURL(for: asset.id, relativePath: file.relativePath)
                let hasResumeData = fileSize(resumeDataURL) > 0
                let recordedResumeBytes = hasResumeData ? max(0, manifestEntries[file.relativePath]?.downloadedBytes ?? 0) : 0
                alreadyOnDisk = min(expected, recordedResumeBytes)
                usesRangeAppendMerge = false
            }
            let remaining = max(0, expected - alreadyOnDisk)
            required += remaining
            if usesRangeAppendMerge {
                maxRangeMergeScratchBytes = max(maxRangeMergeScratchBytes, remaining)
            }
        }
        return required + maxRangeMergeScratchBytes
    }

    private func totalExpectedBytes(for asset: DownloadAsset) -> Int64? {
        var total: Int64 = 0
        for file in asset.files {
            guard let expected = file.expectedSize, expected > 0 else { return nil }
            total += expected
        }
        return total
    }

    private func freshManifest(for asset: DownloadAsset, now: Date) -> DownloadManifest {
        DownloadManifest(
            assetID: asset.id,
            createdAt: now,
            updatedAt: now,
            files: asset.files.map {
                DownloadManifestFile(
                    relativePath: $0.relativePath,
                    state: .pending,
                    downloadedBytes: 0,
                    expectedBytes: $0.expectedSize
                )
            }
        )
    }

    private func updatedManifest(
        _ manifest: DownloadManifest,
        asset: DownloadAsset,
        replacing replacement: DownloadManifestFile
    ) -> DownloadManifest {
        let existing = Dictionary(
            manifest.files.map { ($0.relativePath, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let files = asset.files.map { file -> DownloadManifestFile in
            if file.relativePath == replacement.relativePath {
                return replacement
            }
            return existing[file.relativePath] ?? DownloadManifestFile(
                relativePath: file.relativePath,
                state: .pending,
                downloadedBytes: 0,
                expectedBytes: file.expectedSize
            )
        }

        return DownloadManifest(
            schemaVersion: manifest.schemaVersion,
            assetID: manifest.assetID,
            createdAt: manifest.createdAt,
            updatedAt: Date(),
            files: files
        )
    }

    private func orderedSources(_ sources: [DownloadFile.Source]) -> [DownloadFile.Source] {
        sources.sorted {
            if $0.priority == $1.priority {
                return $0.label < $1.label
            }
            return $0.priority < $1.priority
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path) else { return 0 }
        if let number = attrs[.size] as? NSNumber {
            return number.int64Value
        }
        return (attrs[.size] as? Int64) ?? 0
    }

    private func finalSizeMismatch(_ bytes: Int64, expectedBytes: Int64?) -> (expected: String, actual: String)? {
        guard let expectedBytes, expectedBytes > 0 else { return nil }
        let tolerance = progressTolerance(for: expectedBytes)
        let lowerBound = max(0, expectedBytes - tolerance)
        let upperBound = expectedBytes + tolerance
        guard bytes < lowerBound || bytes > upperBound else { return nil }
        return ("\(lowerBound)...\(upperBound)", "\(bytes)")
    }

    private func downloadFailure(from error: Error) -> DownloadFailure {
        if let failure = error as? DownloadFailure {
            return failure
        }
        if isCancellation(error) {
            return .cancelled
        }
        return .invalidResponse(error.localizedDescription)
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        return false
    }
}

/// 单传输串行进度协调器：将高频网络包回调合并为单条异步流水线，并对 Manifest 写盘实施时间窗口节流。
private final class ProgressPersistenceThrottler: @unchecked Sendable {
    private let assetID: String
    private let manifestStore: DownloadManifestStore
    private let observer: any DownloadObserver
    private let minimumPersistInterval: TimeInterval

    private let lock = NSLock()
    private var pendingSnapshot: DownloadProgressSnapshot?
    private var pendingManifest: DownloadManifest?
    private var lastPersistedAt: TimeInterval?
    private var workerTask: Task<Void, Never>?
    private var isStopped = false

    init(
        assetID: String,
        manifestStore: DownloadManifestStore,
        observer: any DownloadObserver,
        minimumPersistInterval: TimeInterval
    ) {
        self.assetID = assetID
        self.manifestStore = manifestStore
        self.observer = observer
        self.minimumPersistInterval = minimumPersistInterval
    }

    func enqueue(manifest: DownloadManifest, snapshot: DownloadProgressSnapshot) {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        pendingSnapshot = snapshot
        pendingManifest = manifest
        if workerTask == nil {
            workerTask = Task { [weak self] in
                await self?.drainLoop()
            }
        }
        lock.unlock()
    }

    func stop() async {
        let (runningWorker, finalManifestToFlush) = takeRunningWorkerAndStop()
        await runningWorker?.value
        if let finalManifestToFlush {
            try? await manifestStore.writeManifest(finalManifestToFlush, for: assetID)
        }
    }

    private func takeRunningWorkerAndStop() -> (Task<Void, Never>?, DownloadManifest?) {
        lock.lock()
        defer { lock.unlock() }
        isStopped = true
        let unpersistedManifest = pendingManifest
        pendingManifest = nil
        pendingSnapshot = nil
        let task = workerTask
        task?.cancel()
        return (task, unpersistedManifest)
    }

    private enum DrainBatch {
        case exit
        case work(snapshot: DownloadProgressSnapshot?, manifest: DownloadManifest?, waitSeconds: TimeInterval)
    }

    private func takeNextDrainBatch() -> DrainBatch {
        lock.lock()
        defer { lock.unlock() }

        if isStopped || Task.isCancelled {
            workerTask = nil
            return .exit
        }
        let snapshotToEmit = pendingSnapshot
        pendingSnapshot = nil

        var manifestToPersist: DownloadManifest?
        var waitSeconds: TimeInterval = 0

        if let candidateManifest = pendingManifest {
            let now = ProcessInfo.processInfo.systemUptime
            if let previous = lastPersistedAt, now >= previous {
                let elapsed = now - previous
                if elapsed >= minimumPersistInterval {
                    manifestToPersist = candidateManifest
                    pendingManifest = nil
                    lastPersistedAt = now
                } else {
                    waitSeconds = min(minimumPersistInterval, max(0, minimumPersistInterval - elapsed))
                }
            } else {
                manifestToPersist = candidateManifest
                pendingManifest = nil
                lastPersistedAt = now
            }
        }

        if snapshotToEmit == nil && manifestToPersist == nil && waitSeconds <= 0 {
            workerTask = nil
            return .exit
        }
        return .work(snapshot: snapshotToEmit, manifest: manifestToPersist, waitSeconds: waitSeconds)
    }

    private func drainLoop() async {
        while true {
            guard case let .work(snapshotToEmit, manifestToPersist, waitSeconds) = takeNextDrainBatch() else {
                return
            }

            if let manifestToPersist, !isCurrentlyStopped() {
                try? await manifestStore.writeManifest(manifestToPersist, for: assetID)
            }
            if let snapshotToEmit, !isCurrentlyStopped() {
                await observer.onProgress(snapshotToEmit)
            }
            if waitSeconds > 0, !isCurrentlyStopped() {
                let ns = UInt64(max(1_000_000, waitSeconds * 1_000_000_000))
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    private func isCurrentlyStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped || Task.isCancelled
    }
}
