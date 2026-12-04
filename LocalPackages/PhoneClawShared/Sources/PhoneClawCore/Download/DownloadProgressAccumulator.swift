import Foundation

struct NormalizedDownloadProgress: Sendable {
    let downloadedBytes: Int64
    let resetBaseline: Bool
}

struct BackgroundDownloadProgressNormalizer: Sendable {
    let usingResumeData: Bool
    let rangeOffset: Int64
    let resumeBase: Int64
    let expectedBytes: Int64?

    func progress(
        taskBytesWritten: Int64,
        taskBytesExpected: Int64,
        currentExpectedBytes: Int64?
    ) -> NormalizedDownloadProgress {
        let expectedBytes = currentExpectedBytes ?? self.expectedBytes

        if usingResumeData {
            let resumeProgress = resumeDataProgress(
                taskBytesWritten: taskBytesWritten,
                taskBytesExpected: taskBytesExpected,
                expectedBytes: expectedBytes
            )
            return NormalizedDownloadProgress(
                downloadedBytes: clampedDownloadedBytes(resumeProgress.downloadedBytes, expectedBytes: expectedBytes),
                resetBaseline: resumeProgress.resetBaseline
            )
        } else {
            return NormalizedDownloadProgress(
                downloadedBytes: clampedDownloadedBytes(rangeOffset + taskBytesWritten, expectedBytes: expectedBytes),
                resetBaseline: false
            )
        }
    }

    private func resumeDataProgress(
        taskBytesWritten: Int64,
        taskBytesExpected: Int64,
        expectedBytes: Int64?
    ) -> (downloadedBytes: Int64, resetBaseline: Bool) {
        guard resumeBase > 0 else { return (taskBytesWritten, false) }

        if let expectedBytes, expectedBytes > 0, taskBytesExpected > 0 {
            let tolerance = progressTolerance(for: expectedBytes)

            if taskBytesExpected >= expectedBytes - tolerance {
                return (taskBytesWritten, taskBytesWritten < resumeBase)
            }

            if resumeBase + taskBytesExpected <= expectedBytes + tolerance {
                return (resumeBase + taskBytesWritten, false)
            }
        }

        if taskBytesWritten >= resumeBase {
            return (taskBytesWritten, false)
        }

        return (resumeBase + taskBytesWritten, false)
    }
}

final class DownloadProgressAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var storedDownloadedBytes: Int64
    private var storedExpectedBytes: Int64?
    private var lastSpeedUpdate: CFAbsoluteTime
    private var lastSpeedBytes: Int64
    private var smoothedBytesPerSecond: Double = 0

    init(downloadedBytes: Int64, expectedBytes: Int64?) {
        self.storedDownloadedBytes = clampedDownloadedBytes(downloadedBytes, expectedBytes: expectedBytes)
        self.storedExpectedBytes = expectedBytes
        self.lastSpeedUpdate = CFAbsoluteTimeGetCurrent()
        self.lastSpeedBytes = self.storedDownloadedBytes
    }

    var downloadedBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return storedDownloadedBytes
    }

    var expectedBytes: Int64? {
        lock.lock()
        defer { lock.unlock() }
        return storedExpectedBytes
    }

    func update(
        downloadedBytes: Int64,
        expectedBytes: Int64?,
        resetBaseline: Bool = false
    ) -> (downloadedBytes: Int64, bytesPerSecond: Double?) {
        lock.lock()
        let effectiveDownloadedBytes = clampedDownloadedBytes(downloadedBytes, expectedBytes: expectedBytes)
        let nextDownloadedBytes = resetBaseline
            ? effectiveDownloadedBytes
            : max(storedDownloadedBytes, effectiveDownloadedBytes)
        storedDownloadedBytes = nextDownloadedBytes
        if let expectedBytes {
            storedExpectedBytes = expectedBytes
        }
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastSpeedUpdate
        if resetBaseline {
            smoothedBytesPerSecond = 0
            lastSpeedUpdate = now
            lastSpeedBytes = nextDownloadedBytes
        } else if elapsed > 0.5 {
            let delta = nextDownloadedBytes - lastSpeedBytes
            if delta > 0 {
                let instantSpeed = Double(delta) / elapsed
                smoothedBytesPerSecond = smoothedBytesPerSecond > 0
                    ? smoothedBytesPerSecond * 0.7 + instantSpeed * 0.3
                    : instantSpeed
            }
            lastSpeedUpdate = now
            lastSpeedBytes = nextDownloadedBytes
        }
        let speed = smoothedBytesPerSecond > 0 ? smoothedBytesPerSecond : nil
        lock.unlock()
        return (nextDownloadedBytes, speed)
    }
}

func clampedDownloadedBytes(_ bytes: Int64, expectedBytes: Int64?) -> Int64 {
    let positiveBytes = max(0, bytes)
    guard let expectedBytes, expectedBytes > 0 else { return positiveBytes }
    return min(positiveBytes, expectedBytes)
}

func expectedBytesForResumeDataProgress(
    taskBytesExpected: Int64,
    resumeBase: Int64,
    declaredExpectedBytes: Int64?
) -> Int64 {
    guard taskBytesExpected > 0 else {
        return declaredExpectedBytes ?? max(0, resumeBase)
    }

    guard let declaredExpectedBytes, declaredExpectedBytes > 0, resumeBase > 0 else {
        return taskBytesExpected
    }

    let fullTransferDelta = abs(taskBytesExpected - declaredExpectedBytes)
    let incrementalTransferTotal = resumeBase + taskBytesExpected
    let incrementalTransferDelta = abs(incrementalTransferTotal - declaredExpectedBytes)
    return fullTransferDelta <= incrementalTransferDelta
        ? taskBytesExpected
        : incrementalTransferTotal
}

func adjustedTotalBytes(
    configuredTotalBytes: Int64?,
    completedBytes: Int64,
    file: DownloadFile,
    expectedBytes: Int64?
) -> Int64? {
    guard let expectedBytes, expectedBytes > 0 else {
        return configuredTotalBytes
    }
    guard let configuredTotalBytes, let configuredFileBytes = file.expectedSize, configuredFileBytes > 0 else {
        return completedBytes + expectedBytes
    }
    return max(0, configuredTotalBytes - configuredFileBytes + expectedBytes)
}

func progressTolerance(for expectedBytes: Int64) -> Int64 {
    max(1, min(Int64(1_048_576), expectedBytes / 1000))
}

func updatedManifestForProgress(
    _ manifest: DownloadManifest,
    asset: DownloadAsset,
    file: DownloadFile,
    source: DownloadFile.Source,
    downloadedBytes: Int64,
    expectedBytes: Int64?,
    metadata: DownloadFileMetadata?
) -> DownloadManifest {
    let replacement = DownloadManifestFile(
        relativePath: file.relativePath,
        state: .downloading,
        downloadedBytes: downloadedBytes,
        expectedBytes: expectedBytes,
        selectedSourceLabel: source.label,
        metadata: metadata
    )
    let existing = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.relativePath, $0) })
    let files = asset.files.map { candidate -> DownloadManifestFile in
        if candidate.relativePath == file.relativePath {
            return replacement
        }
        return existing[candidate.relativePath] ?? DownloadManifestFile(
            relativePath: candidate.relativePath,
            state: .pending,
            downloadedBytes: 0,
            expectedBytes: candidate.expectedSize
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
