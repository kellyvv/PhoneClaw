import Foundation
import PhoneClawCore

struct LiveAssetDownloadPlan: Sendable {
    let liveAsset: LiveModelAsset
    let files: [DownloadFile]
    let listingHost: String

    var totalBytes: Int64? {
        var total: Int64 = 0
        for file in files {
            guard let expectedSize = file.expectedSize else { return nil }
            total += expectedSize
        }
        return total
    }

    func downloadAsset(
        destinationDirectory: URL,
        preservesWorkspaceOnCompletion: Bool = false
    ) -> DownloadAsset {
        DownloadAsset(
            id: liveAsset.id,
            displayName: liveAsset.displayName,
            destinationDirectory: destinationDirectory,
            files: files,
            preservesWorkspaceOnCompletion: preservesWorkspaceOnCompletion
        )
    }
}

enum LiveDownloadPlanner {
    private static let huggingFaceFallbackHosts = [
        "huggingface.co"
    ]
    private static let treeRequestTimeout: TimeInterval = 12

    static func makePlans(
        for assets: [LiveModelAsset],
        session: URLSession = .shared
    ) async throws -> [LiveAssetDownloadPlan] {
        var plans: [LiveAssetDownloadPlan] = []
        for asset in assets {
            plans.append(try await makePlan(for: asset, session: session))
        }
        return plans
    }

    static func makePlan(
        for asset: LiveModelAsset,
        session: URLSession = .shared
    ) async throws -> LiveAssetDownloadPlan {
        // Baked manifest → 直连下载, 跳过 tree API (跟 LLM ModelDownloader 一致)。
        // 中英文/VAD 资产都在我们自己的 LIVE 仓库里有固定清单, 直接走:
        // ModelScope(kilywei/LIVE) → HuggingFace(kellyxiaowei/LIVE)。
        // 这避免每次安装前访问 HF tree API, 也是国内 LIVE 下载卡顿的主要优化点。
        if let manifest = asset.downloadManifest, !manifest.isEmpty {
            let scoped: [(remote: String, local: String, size: Int64?)] = manifest.map { entry in
                (
                    remote: LiveModelDefinition.remotePath(for: entry.path, in: asset),
                    local: entry.path,
                    size: entry.expectedSize
                )
            }
            try validateRequiredLocalFiles(asset, scoped: scoped)
            try assertNoNativeBinaryDownloads(asset: asset, scoped: scoped)
            let downloadFiles = scoped.map { entry in
                DownloadFile(
                    relativePath: entry.local,
                    expectedSize: normalizedExpectedSize(entry.size),
                    sources: downloadSources(for: asset, remoteFile: entry.remote)
                )
            }
            PCLog.debug("[LiveDL] \(asset.id) baked manifest: \(downloadFiles.count) files (no tree API)")
            return LiveAssetDownloadPlan(liveAsset: asset, files: downloadFiles, listingHost: "manifest")
        }

        var lastError: Error?

        for host in huggingFaceFallbackHosts {
            do {
                // 1. 拉 repo tree (full repo paths, 包含可能的 prefix)
                // 2. 用 LiveModelDefinition.localPath(...) 把每个 entry 映射成 (remote, local) tuple,
                //    不在 prefix 范围内的返回 nil 被过滤掉
                // 3. 应用 excludePatterns / requiredFiles 白名单（按剥离 prefix 后的 local 路径判断）
                // 4. validateRequiredFiles 用 local path 校验 (asset.requiredFiles 是 local 相对)
                let scoped: [(remote: String, local: String, size: Int64?)] = try await fetchTree(
                    host: host,
                    repo: asset.repositoryID,
                    session: session
                )
                    .compactMap { repoFile -> (remote: String, local: String, size: Int64?)? in
                        guard let local = LiveModelDefinition.localPath(forRepository: repoFile.path, in: asset) else {
                            return nil
                        }
                        guard LiveModelDefinition.shouldDownload(local, for: asset) else {
                            return nil
                        }
                        return (remote: repoFile.path, local: local, size: repoFile.size)
                    }
                    .sorted { $0.local < $1.local }

                try validateRequiredLocalFiles(asset, scoped: scoped)
                try assertNoNativeBinaryDownloads(asset: asset, scoped: scoped)

                guard !scoped.isEmpty else {
                    throw DownloadFailure.invalidResponse("\(asset.id) has no downloadable files")
                }

                let downloadFiles = scoped.map { entry in
                    DownloadFile(
                        relativePath: entry.local,
                        expectedSize: normalizedExpectedSize(entry.size),
                        sources: downloadSources(for: asset, remoteFile: entry.remote)
                    )
                }

                PCLog.debug("[LiveDL] \(host): \(asset.id) planned \(downloadFiles.count) files")
                return LiveAssetDownloadPlan(
                    liveAsset: asset,
                    files: downloadFiles,
                    listingHost: host
                )
            } catch {
                lastError = error
                PCLog.debug("[LiveDL] \(host) tree API failed for \(asset.id): \(error.localizedDescription)")
            }
        }

        throw lastError ?? DownloadFailure.invalidResponse("Unable to list \(asset.id)")
    }

    /// 用 local 相对路径校验 requiredFiles (asset.requiredFiles 写的是 local 路径,
    /// 即 prefix 已剥掉的版本)。
    private static func validateRequiredLocalFiles(
        _ asset: LiveModelAsset,
        scoped: [(remote: String, local: String, size: Int64?)]
    ) throws {
        let localPaths = scoped.map(\.local)
        let missing = asset.requiredFiles.filter { required in
            !localPathsContain(required, in: localPaths)
        }
        guard missing.isEmpty else {
            throw DownloadFailure.invalidResponse(
                "\(asset.id) repository schema changed; missing required files: \(missing.joined(separator: ", "))"
            )
        }
    }

    private static func localPathsContain(_ requiredPath: String, in paths: [String]) -> Bool {
        if paths.contains(where: { $0 == requiredPath }) {
            return true
        }
        let directoryPrefix = requiredPath.hasSuffix("/") ? requiredPath : "\(requiredPath)/"
        return paths.contains { $0.hasPrefix(directoryPrefix) }
    }

    // MARK: - App Store 红线防御
    //
    // App Store Review Guidelines 2.5.2 禁止下载并执行可执行代码 (native binary)。
    // Live 模型清单从 HF tree API 动态发现 — 如果 repo 里夹带 .framework / .dylib / .so 等,
    // 这里对远端路径与本地相对路径的全部路径段进行严格拦截，避免被下到本地后加载导致拒包或目录穿越。
    // 见 Docs/RUNTIME_ARCHITECTURE_PLAN.md §10.3。

    static func assertNoNativeBinaryDownloads(
        asset: LiveModelAsset,
        scoped: [(remote: String, local: String, size: Int64?)]
    ) throws {
        for entry in scoped {
            if let remoteViolation = DownloadPathSecurity.nativeBinaryViolationReason(forPath: entry.remote) {
                let detail = "LiveModelAsset[\(asset.id)] download plan rejected remote path '\(entry.remote)' (\(remoteViolation)). " +
                             "Native runtime (frameworks/dylibs/shared objects) and traversal segments must not be downloaded. " +
                             "See App Store Review Guidelines 2.5.2 / RUNTIME_ARCHITECTURE_PLAN.md §10.3."
                PCLog.debug("[LiveDL] \(detail)")
                throw DownloadFailure.invalidResponse(detail)
            }
            if !DownloadPathSecurity.isValidRelativePath(entry.local) {
                let detail = "LiveModelAsset[\(asset.id)] download plan contained invalid local relative path '\(entry.local)'."
                PCLog.debug("[LiveDL] \(detail)")
                throw DownloadFailure.invalidResponse(detail)
            }
            if let localViolation = DownloadPathSecurity.nativeBinaryViolationReason(forPath: entry.local) {
                let detail = "LiveModelAsset[\(asset.id)] download plan rejected local path '\(entry.local)' (\(localViolation)). " +
                             "Native runtime (frameworks/dylibs/shared objects) and traversal segments must not be downloaded. " +
                             "See App Store Review Guidelines 2.5.2 / RUNTIME_ARCHITECTURE_PLAN.md §10.3."
                PCLog.debug("[LiveDL] \(detail)")
                throw DownloadFailure.invalidResponse(detail)
            }
        }
    }

    private static func fetchTree(
        host: String,
        repo: String,
        session: URLSession
    ) async throws -> [RepositoryFile] {
        do {
            let files = try await fetchTreeRecursiveQuery(host: host, repo: repo, session: session)
            if !files.isEmpty {
                return files
            }
        } catch {
            PCLog.debug("[LiveDL] \(host) recursive tree API unavailable for \(repo): \(error.localizedDescription)")
        }
        var visitedDirectories = Set<String>()
        return try await fetchTreeByWalkingDirectories(
            host: host,
            repo: repo,
            path: "",
            depth: 0,
            visitedDirectories: &visitedDirectories,
            session: session
        )
    }

    private static let maxDirectoryWalkDepth = 8

    private static func fetchTreeRecursiveQuery(
        host: String,
        repo: String,
        session: URLSession
    ) async throws -> [RepositoryFile] {
        guard let url = URL(string: "https://\(host)/api/models/\(repo)/tree/main?recursive=true") else {
            throw DownloadFailure.invalidURL("https://\(host)/api/models/\(repo)/tree/main?recursive=true")
        }

        let items = try await fetchTreeItems(url: url, session: session)
        return items.compactMap { item in
            guard item.type == "file" else { return nil }
            return RepositoryFile(path: item.path, size: item.size)
        }
    }

    private static func fetchTreeByWalkingDirectories(
        host: String,
        repo: String,
        path: String,
        depth: Int,
        visitedDirectories: inout Set<String>,
        session: URLSession
    ) async throws -> [RepositoryFile] {
        guard depth <= maxDirectoryWalkDepth else {
            throw DownloadFailure.invalidResponse("Repository directory nesting exceeded maximum depth (\(maxDirectoryWalkDepth)) at '\(path)'")
        }
        if !path.isEmpty {
            guard DownloadPathSecurity.isValidRelativePath(path) else {
                throw DownloadFailure.invalidResponse("Repository directory walk rejected unsafe path '\(path)'")
            }
            guard visitedDirectories.insert(path).inserted else {
                return []
            }
        }

        let urlPath = path.isEmpty
            ? "https://\(host)/api/models/\(repo)/tree/main"
            : "https://\(host)/api/models/\(repo)/tree/main/\(encodedPath(path))"

        guard let url = URL(string: urlPath) else {
            throw DownloadFailure.invalidURL(urlPath)
        }

        let items = try await fetchTreeItems(url: url, session: session)
        var files: [RepositoryFile] = []
        for item in items {
            guard DownloadPathSecurity.isValidRelativePath(item.path) else {
                throw DownloadFailure.invalidResponse("Repository tree item contained unsafe path '\(item.path)'")
            }
            if item.type == "file" {
                files.append(RepositoryFile(path: item.path, size: item.size))
            } else if item.type == "directory" {
                let subFiles = try await fetchTreeByWalkingDirectories(
                    host: host,
                    repo: repo,
                    path: item.path,
                    depth: depth + 1,
                    visitedDirectories: &visitedDirectories,
                    session: session
                )
                files.append(contentsOf: subFiles)
            }
        }
        return files
    }

    private static func fetchTreeItems(url: URL, session: URLSession) async throws -> [TreeItem] {
        var request = URLRequest(url: url)
        request.timeoutInterval = treeRequestTimeout
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DownloadFailure.invalidResponse("Missing HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw DownloadFailure.httpStatus(http.statusCode)
        }

        return try JSONDecoder().decode([TreeItem].self, from: data)
    }

    /// 拼下载 URL 用 **repository 相对路径** (含 prefix), 跟远端文件实际位置对应。
    private static func downloadSources(
        for asset: LiveModelAsset,
        remoteFile: String
    ) -> [DownloadFile.Source] {
        let encodedFile = encodedPath(remoteFile)
        var sources: [DownloadFile.Source] = []

        if let modelScopeRepositoryID = asset.modelScopeRepositoryID,
           let url = URL(string: "https://modelscope.cn/models/\(modelScopeRepositoryID)/resolve/master/\(encodedFile)") {
            sources.append(DownloadFile.Source(label: "modelscope.cn", url: url, priority: sources.count))
        }

        for host in huggingFaceFallbackHosts {
            if let url = URL(string: "https://\(host)/\(asset.repositoryID)/resolve/main/\(encodedFile)") {
                sources.append(DownloadFile.Source(label: host, url: url, priority: sources.count))
            }
        }

        return sources
    }

    private static func encodedPath(_ path: String) -> String {
        path.components(separatedBy: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0 }
            .joined(separator: "/")
    }

    private static func normalizedExpectedSize(_ size: Int64?) -> Int64? {
        guard let size, size > 0 else { return nil }
        return size
    }

    private struct TreeItem: Decodable {
        let type: String
        let path: String
        let size: Int64?
    }

    private struct RepositoryFile: Sendable {
        let path: String
        let size: Int64?
    }

}
