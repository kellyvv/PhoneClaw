import Foundation
import PhoneClawCore

// MARK: - LIVE Model Store
//
// Orchestrates the three LIVE voice assets on top of ResumableAssetDownloader.
// Intermediate state lives under Documents/models/.downloads/<assetID>/ and is
// finalized into Documents/models/<directoryName>/ only after required files pass.

@Observable
@MainActor
final class LiveModelStore {
    static let shared = LiveModelStore()

    private(set) var installState: ModelInstallState = .notInstalled
    private(set) var downloadMetrics: ModelDownloadMetrics?
    private(set) var resumableAssetCount: Int = 0

    private var currentTask: Task<Void, Never>?
    private var activeTasks: [String: Task<DownloadProgressSnapshot, Error>] = [:]
    private var activePlans: [String: LiveAssetDownloadPlan] = [:]
    private var progressSnapshots: [String: DownloadProgressSnapshot] = [:]

    @ObservationIgnored private let assetsProvider: @Sendable () -> [LiveModelAsset]
    @ObservationIgnored private let checksAuxiliaryResources: Bool
    @ObservationIgnored private let downloadSession: URLSession
    @ObservationIgnored private let backgroundSession: BackgroundDownloadSession
    @ObservationIgnored private let plannerSession: URLSession

    init(
        assetsProvider: @escaping @Sendable () -> [LiveModelAsset] = { LiveModelDefinition.all },
        checksAuxiliaryResources: Bool = true,
        downloadSession: URLSession = .shared,
        backgroundSession: BackgroundDownloadSession = .shared,
        plannerSession: URLSession = .shared
    ) {
        self.assetsProvider = assetsProvider
        self.checksAuxiliaryResources = checksAuxiliaryResources
        self.downloadSession = downloadSession
        self.backgroundSession = backgroundSession
        self.plannerSession = plannerSession
    }

    var isAvailable: Bool {
        let assetsAvailable = assetsProvider().allSatisfy { LiveModelDefinition.resolve(for: $0) != nil }
        if checksAuxiliaryResources {
            return assetsAvailable && LiveModelDefinition.requiredAuxiliaryResourcesAvailable
        }
        return assetsAvailable
    }

    var completedAssetCount: Int {
        assetsProvider().filter { LiveModelDefinition.resolve(for: $0) != nil }.count
    }

    func refreshState() {
        let assets = assetsProvider()
        if FileManager.default.fileExists(atPath: ModelPaths.documentsRoot().path) {
            ModelPaths.excludeFromBackup(ModelPaths.documentsRoot())
        }
        Task.detached(priority: .utility) {
            Self.cleanupLegacyPartialsWithoutManifest(for: assets)
        }
        if isAvailable {
            installState = .downloaded
            downloadMetrics = nil
            resumableAssetCount = 0
        } else if case .downloading = installState {
            return
        } else if case .checkingSource = installState {
            return
        } else {
            installState = .notInstalled
            refreshResumableStates()
        }
    }

    func downloadAll() async {
        guard currentTask == nil else { return }
        if isAvailable {
            refreshState()
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runDownloadAllOffMainActor()
        }
        currentTask = task
        await task.value
    }

    func cancelDownload() {
        currentTask?.cancel()
        for task in activeTasks.values {
            task.cancel()
        }
    }

    func removeAll() async throws {
        let inFlightTask = currentTask
        cancelDownload()
        await inFlightTask?.value
        try await Self.removeAllAssetsOffMainActor(assets: assetsProvider())
        installState = .notInstalled
        downloadMetrics = nil
        resumableAssetCount = 0
    }

    nonisolated private static func isInsideDocumentsRoot(_ url: URL) -> Bool {
        let candidatePath = url.standardizedFileURL.path
        let rootPath = ModelPaths.documentsRoot().standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPrefix)
    }

    nonisolated private static func removeAllAssetsOffMainActor(
        assets: [LiveModelAsset] = LiveModelDefinition.all
    ) async throws {
        let manifestStore = Self.makeManifestStore()
        for asset in assets {
            if let resolved = LiveModelDefinition.resolve(for: asset),
               isInsideDocumentsRoot(resolved) {
                try? FileManager.default.removeItem(at: resolved)
            }
            try? FileManager.default.removeItem(at: LiveModelDefinition.partialDirectory(for: asset))
            try await manifestStore.purge(assetID: asset.id)
        }
    }

    nonisolated private func runDownloadAllOffMainActor() async {
        do {
            try Task.checkCancellation()
            let assets = assetsProvider()
            let fm = FileManager.default
            let modelsRoot = ModelPaths.documentsRoot()
            if !fm.fileExists(atPath: modelsRoot.path) {
                try fm.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            }
            Self.cleanupLegacyPartialsWithoutManifest(for: assets)

            await MainActor.run {
                self.installState = .checkingSource
                self.downloadMetrics = nil
            }

            let missingAssets = assets.filter {
                LiveModelDefinition.resolve(for: $0) == nil
            }
            guard !missingAssets.isEmpty else {
                await MainActor.run {
                    self.installState = .downloaded
                    self.downloadMetrics = nil
                    self.currentTask = nil
                }
                return
            }

            let plans = try await LiveDownloadPlanner.makePlans(for: missingAssets, session: plannerSession)
            let manifestStore = Self.makeManifestStore()
            let downloader = ResumableAssetDownloader(
                manifestStore: manifestStore,
                observer: LiveDownloadObserver(store: self),
                urlSession: downloadSession,
                backgroundSession: backgroundSession
            )
            let seededSnapshots = await Self.initialResumeSnapshots(for: plans, manifestStore: manifestStore)
            await MainActor.run {
                self.configureAggregate(plans, seededSnapshots: seededSnapshots)
            }

            for plan in plans {
                try Task.checkCancellation()
                let stagingDirectory = try await manifestStore.stagingDirectory(for: plan.liveAsset.id)
                let asset = plan.downloadAsset(
                    destinationDirectory: stagingDirectory,
                    preservesWorkspaceOnCompletion: true
                )

                let task = Task<DownloadProgressSnapshot, Error> {
                    try await downloader.download(asset: asset)
                }
                await MainActor.run {
                    self.activeTasks[plan.liveAsset.id] = task
                }
                let snapshot = try await task.value
                await MainActor.run {
                    self.activeTasks[plan.liveAsset.id] = nil
                }

                try LiveModelInstallFinalizer.validateRequiredFiles(
                    requiredFiles: plan.liveAsset.requiredFiles,
                    assetID: plan.liveAsset.id,
                    at: stagingDirectory
                )
                try LiveModelInstallFinalizer.finalize(
                    stagingDirectory: stagingDirectory,
                    finalDirectory: LiveModelDefinition.downloadedDirectory(for: plan.liveAsset)
                )
                try await manifestStore.purge(assetID: plan.liveAsset.id)

                await MainActor.run {
                    self.applyCompletedSnapshot(snapshot)
                }
            }

            await MainActor.run {
                self.installState = .downloaded
                self.downloadMetrics = nil
                self.currentTask = nil
                self.activePlans = [:]
                self.progressSnapshots = [:]
                self.refreshState()
            }
        } catch is CancellationError {
            await MainActor.run {
                self.installState = .notInstalled
                self.downloadMetrics = nil
                self.currentTask = nil
                self.activeTasks.removeAll()
                self.refreshState()
            }
        } catch DownloadFailure.cancelled {
            await MainActor.run {
                self.installState = .notInstalled
                self.downloadMetrics = nil
                self.currentTask = nil
                self.activeTasks.removeAll()
                self.refreshState()
            }
        } catch {
            let message = await MainActor.run {
                self.userVisibleErrorMessage(for: error)
            }
            await MainActor.run {
                self.downloadMetrics = nil
                self.installState = .failed(message)
                self.currentTask = nil
                self.activeTasks.removeAll()
            }
        }
    }

    private func configureAggregate(
        _ plans: [LiveAssetDownloadPlan],
        seededSnapshots: [String: DownloadProgressSnapshot]
    ) {
        activePlans = Dictionary(uniqueKeysWithValues: plans.map { ($0.liveAsset.id, $0) })
        progressSnapshots = seededSnapshots
        resumableAssetCount = seededSnapshots.count
        applyAggregateProgress(activeSnapshot: nil)
    }

    @MainActor
    fileprivate func applyDownloadProgress(_ snapshot: DownloadProgressSnapshot) {
        guard currentTask != nil, activeTasks[snapshot.assetID] != nil else { return }

        progressSnapshots[snapshot.assetID] = snapshot
        applyAggregateProgress(activeSnapshot: snapshot)
    }

    private func applyCompletedSnapshot(_ snapshot: DownloadProgressSnapshot) {
        progressSnapshots[snapshot.assetID] = snapshot
        applyAggregateProgress(activeSnapshot: nil)
    }

    private func applyAggregateProgress(activeSnapshot: DownloadProgressSnapshot?) {
        let totalFiles = activePlans.values.reduce(0) { $0 + $1.files.count }
        var completedFiles = 0
        var downloadedBytes: Int64 = 0

        for plan in activePlans.values {
            if let snapshot = progressSnapshots[plan.liveAsset.id] {
                completedFiles += min(snapshot.completedFileCount, snapshot.totalFileCount)
                downloadedBytes += snapshot.downloadedBytes
            }
        }

        let currentFile = activeSnapshot.flatMap { snapshot -> String? in
            guard let plan = activePlans[snapshot.assetID] else { return snapshot.activeFilePath }
            guard let activeFilePath = snapshot.activeFilePath else { return plan.liveAsset.displayName }
            return "\(plan.liveAsset.displayName) / \(activeFilePath)"
        }

        installState = .downloading(
            completedFiles: completedFiles,
            totalFiles: max(totalFiles, 1),
            currentFile: currentFile ?? ""
        )
        downloadMetrics = ModelDownloadMetrics(
            bytesReceived: downloadedBytes,
            totalBytes: aggregateTotalBytes(),
            bytesPerSecond: activeSnapshot?.bytesPerSecond,
            sourceLabel: activeSnapshot?.activeSourceLabel
        )
    }

    private func aggregateTotalBytes() -> Int64? {
        var total: Int64 = 0
        for plan in activePlans.values {
            guard let bytes = plan.totalBytes else { return nil }
            total += bytes
        }
        return total
    }

    nonisolated private static func initialResumeSnapshots(
        for plans: [LiveAssetDownloadPlan],
        manifestStore: DownloadManifestStore
    ) async -> [String: DownloadProgressSnapshot] {
        var snapshots: [String: DownloadProgressSnapshot] = [:]
        for plan in plans {
            guard let state = try? await manifestStore.resumeState(for: plan.liveAsset.id),
                  state.downloadedBytes > 0 else {
                continue
            }

            snapshots[plan.liveAsset.id] = DownloadProgressSnapshot(
                assetID: plan.liveAsset.id,
                completedFileCount: 0,
                totalFileCount: plan.files.count,
                downloadedBytes: state.downloadedBytes,
                totalBytes: state.totalBytes ?? plan.totalBytes,
                bytesPerSecond: nil,
                activeFilePath: nil,
                activeSourceLabel: nil,
                phase: .paused,
                updatedAt: Date()
            )
        }
        return snapshots
    }

    func refreshResumableStates() {
        let assets = assetsProvider()
        Task.detached(priority: .utility) { [weak self] in
            var count = 0
            var downloadedBytes: Int64 = 0
            var totalBytes: Int64 = 0
            var hasUnknownTotal = false
            let manifestStore = Self.makeManifestStore()

            for asset in assets where LiveModelDefinition.resolve(for: asset) == nil {
                guard let state = try? await manifestStore.resumeState(for: asset.id) else {
                    continue
                }
                count += 1
                downloadedBytes += state.downloadedBytes
                if let total = state.totalBytes {
                    totalBytes += total
                } else {
                    hasUnknownTotal = true
                }
            }

            await MainActor.run {
                guard let self else { return }
                guard !self.isAvailable else {
                    self.resumableAssetCount = 0
                    self.downloadMetrics = nil
                    return
                }

                self.resumableAssetCount = count
                guard case .notInstalled = self.installState else { return }

                if count > 0 {
                    self.downloadMetrics = ModelDownloadMetrics(
                        bytesReceived: downloadedBytes,
                        totalBytes: hasUnknownTotal ? nil : totalBytes,
                        bytesPerSecond: nil,
                        sourceLabel: nil
                    )
                } else {
                    self.downloadMetrics = nil
                }
            }
        }
    }

    nonisolated static func cleanupLegacyPartialsWithoutManifest(
        for assets: [LiveModelAsset] = LiveModelDefinition.all
    ) {
        for asset in assets {
            let partial = LiveModelDefinition.partialDirectory(for: asset)
            guard FileManager.default.fileExists(atPath: partial.path) else { continue }
            if !FileManager.default.fileExists(atPath: manifestPath(for: asset.id).path) {
                try? FileManager.default.removeItem(at: partial)
            }
        }
    }

    nonisolated private static func manifestPath(for assetID: String) -> URL {
        ModelPaths.documentsRoot()
            .appendingPathComponent(DownloadManifestStore.workspaceDirectoryName, isDirectory: true)
            .appendingPathComponent(assetID, isDirectory: true)
            .appendingPathComponent(DownloadManifestStore.manifestFileName, isDirectory: false)
    }

    nonisolated private static func makeManifestStore() -> DownloadManifestStore {
        DownloadManifestStore(rootDirectory: ModelPaths.documentsRoot())
    }

    func userVisibleErrorMessage(for error: Error) -> String {
        if let failure = error as? DownloadFailure {
            switch failure {
            case .httpStatus(let code):
                return tr("LIVE 模型下载失败：HTTP \(code)", "LIVE model download failed: HTTP \(code)", "LIVE モデルのダウンロードに失敗しました：HTTP \(code)")
            case .insufficientDiskSpace(let required, let available):
                return tr(
                    "磁盘空间不足：需要 \(formatBytes(required))，可用 \(formatBytes(available))",
                    "Not enough storage: needs \(formatBytes(required)), available \(formatBytes(available))",
                    "ストレージの空き容量が足りません：必要 \(formatBytes(required))、空き \(formatBytes(available))"
                )
            case .manifestCorrupt:
                return tr("下载记录损坏，已重新开始下载。", "Download record was corrupt and has been restarted.", "ダウンロード記録が破損していたため、ダウンロードを最初からやり直しました。")
            case .cancelled:
                return tr("下载已取消", "Download cancelled", "ダウンロードをキャンセルしました")
            case .invalidURL, .invalidResponse, .validatorMismatch, .fileSystem:
                return tr("LIVE 模型下载失败，请检查网络后重试。", "LIVE model download failed. Check your network and retry.", "LIVE モデルのダウンロードに失敗しました。ネットワークを確認してからやり直してください。")
            }
        }
        return error.localizedDescription
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB, .useKB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

private actor LiveDownloadObserver: DownloadObserver {
    weak var store: LiveModelStore?

    init(store: LiveModelStore) {
        self.store = store
    }

    func onProgress(_ snapshot: DownloadProgressSnapshot) async {
        await store?.applyDownloadProgress(snapshot)
    }

    func onRetry(
        assetID: String,
        filePath: String,
        source: DownloadFile.Source,
        attempt: Int,
        error: DownloadFailure
    ) async {
        PCLog.debug("[LiveDL] \(source.label) attempt \(attempt) failed for \(assetID)/\(filePath): \(error)")
    }

    func onSourceSwitch(
        assetID: String,
        filePath: String,
        from: DownloadFile.Source?,
        to: DownloadFile.Source,
        reason: DownloadFailure?
    ) async {
        let fromLabel = from?.label ?? "none"
        if let reason {
            PCLog.debug("[LiveDL] Switching source for \(assetID)/\(filePath): \(fromLabel) -> \(to.label), reason=\(reason)")
        } else {
            PCLog.debug("[LiveDL] Switching source for \(assetID)/\(filePath): \(fromLabel) -> \(to.label)")
        }
    }

    func onFailure(assetID: String, failure: DownloadFailure) async {
        PCLog.debug("[LiveDL] asset \(assetID) failed: \(failure)")
    }
}
