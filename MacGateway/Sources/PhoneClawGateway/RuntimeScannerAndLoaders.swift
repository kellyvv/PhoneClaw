import Foundation
import SwiftUI

// MARK: - 本机运行环境扫描器与模型清单加载器

struct LocalRuntimeScan: Equatable {
    let executablePath: String?
    let appPath: String?

    var isInstalled: Bool {
        executablePath != nil || appPath != nil
    }
}

enum LocalRuntimeScanner {
    static func scan(kind: ProviderKind) -> LocalRuntimeScan {
        switch kind {
        case .codexCLI:
            return LocalRuntimeScan(
                executablePath: resolveExecutable("codex", extraPaths: codexExecutablePathsFromNVM()),
                appPath: nil
            )
        case .antigravityCLI:
            return LocalRuntimeScan(
                executablePath: resolveExecutable("agy", extraPaths: []),
                appPath: nil
            )
        case .ollama:
            return LocalRuntimeScan(
                executablePath: resolveExecutable("ollama", extraPaths: [
                    "/Applications/Ollama.app/Contents/Resources/ollama",
                ]),
                appPath: installedAppPath("Ollama.app")
            )
        default:
            return LocalRuntimeScan(executablePath: nil, appPath: nil)
        }
    }

    private static func resolveExecutable(_ command: String, extraPaths: [String] = []) -> String? {
        for candidate in commonExecutablePaths(for: command) + extraPaths {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        if let shellPath = shellCommandPath(command),
           FileManager.default.isExecutableFile(atPath: shellPath) {
            return shellPath
        }
        return nil
    }

    private static func commonExecutablePaths(for command: String) -> [String] {
        [
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
            "\(NSHomeDirectory())/.local/bin/\(command)",
        ]
    }

    private static func installedAppPath(_ appName: String) -> String? {
        let paths = [
            "/Applications/\(appName)",
            "\(NSHomeDirectory())/Applications/\(appName)",
        ]
        return paths.first { FileManager.default.fileExists(atPath: $0) }
    }

    private static func shellCommandPath(_ command: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v \(command)"]
        process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n")
            .first
            .map(String.init)
    }

    private static func codexExecutablePathsFromNVM() -> [String] {
        let versionsURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".nvm/versions/node")
        guard let versions = try? FileManager.default.contentsOfDirectory(
            at: versionsURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return versions
            .sorted { lhs, rhs in
                let leftDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rightDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return leftDate > rightDate
            }
            .flatMap { versionURL in
                [
                    versionURL.appendingPathComponent("bin/codex").path,
                    versionURL.appendingPathComponent("lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/codex/codex").path,
                ]
            }
    }
}

struct CodexCLIModelOption: Identifiable, Equatable {
    let id: String
    let title: String
    let priority: Int
}

enum CodexCLIModelListLoader {
    private struct ModelsCache: Decodable {
        let models: [ModelEntry]
    }

    private struct ModelEntry: Decodable {
        let slug: String
        let displayName: String?
        let visibility: String?
        let priority: Int?

        enum CodingKeys: String, CodingKey {
            case slug
            case displayName = "display_name"
            case visibility
            case priority
        }
    }

    static func load() -> [CodexCLIModelOption] {
        let cacheURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".codex/models_cache.json")
        if let data = try? Data(contentsOf: cacheURL),
           let cache = try? JSONDecoder().decode(ModelsCache.self, from: data) {
            let models = cache.models
                .filter { ($0.visibility ?? "list") == "list" }
                .sorted { ($0.priority ?? Int.max) < ($1.priority ?? Int.max) }
                .compactMap { entry -> CodexCLIModelOption? in
                    let id = entry.slug.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !id.isEmpty else { return nil }
                    let title = entry.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedTitle: String
                    if let title, !title.isEmpty {
                        resolvedTitle = title
                    } else {
                        resolvedTitle = id
                    }
                    return CodexCLIModelOption(
                        id: id,
                        title: resolvedTitle,
                        priority: entry.priority ?? Int.max
                    )
                }
            if !models.isEmpty { return models }
        }

        if let configured = configuredModelName() {
            return [CodexCLIModelOption(id: configured, title: configured, priority: 0)]
        }
        return []
    }

    private static func configuredModelName() -> String? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("model ") || line.hasPrefix("model=") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let value = parts[1]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !value.isEmpty { return value }
        }
        return nil
    }
}

enum OllamaModelListLoader {
    static func fetch(baseURL: String) async throws -> [String] {
        try await fetchOptions(baseURL: baseURL).map(\.id)
    }

    static func fetchOptions(baseURL: String) async throws -> [RuntimeModelOption] {
        do {
            return try await fetchNativeTagOptions(baseURL: baseURL)
        } catch {
            return try await fetchOpenAICompatibleModels(baseURL: baseURL).map {
                RuntimeModelOption(
                    id: $0,
                    title: $0,
                    subtitle: "Ollama 模型",
                    badge: nil,
                    badgeColor: GatewayTheme.accentGreen,
                    trailing: nil
                )
            }
        }
    }

    private static func fetchOpenAICompatibleModels(baseURL: String) async throws -> [String] {
        guard let url = openAIEndpointURL(baseURL: baseURL, endpoint: "models") else {
            throw GatewayProviderError.invalidBaseURL(baseURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = json["data"] as? [[String: Any]] else {
            throw GatewayProviderError.invalidResponse
        }
        return cleanModels(arr.compactMap { $0["id"] as? String })
    }

    private static func fetchNativeTags(baseURL: String) async throws -> [String] {
        try await fetchNativeTagOptions(baseURL: baseURL).map(\.id)
    }

    private static func fetchNativeTagOptions(baseURL: String) async throws -> [RuntimeModelOption] {
        guard let url = rootEndpointURL(baseURL: baseURL, endpoint: "api/tags") else {
            throw GatewayProviderError.invalidBaseURL(baseURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = json["models"] as? [[String: Any]] else {
            throw GatewayProviderError.invalidResponse
        }
        var seen = Set<String>()
        return arr.compactMap { item -> RuntimeModelOption? in
            let rawID = (item["name"] as? String) ?? (item["model"] as? String)
            guard let rawID else { return nil }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            let details = item["details"] as? [String: Any]
            let parameterSize = (details?["parameter_size"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isCloud = item["remote_host"] != nil || item["remote_model"] != nil || id.lowercased().contains("-cloud")
            let subtitleParts = [
                parameterSize?.isEmpty == false ? "\(parameterSize!) 参数" : nil,
                isCloud ? "云端模型" : "本地模型",
            ].compactMap { $0 }
            let capabilities = item["capabilities"] as? [String] ?? []
            let badge: String?
            let badgeColor: Color
            if !isCloud, capabilities.contains(where: { $0.lowercased() == "tools" }) {
                badge = "推荐"
                badgeColor = GatewayTheme.accentGreen
            } else if isCloud {
                badge = "云端"
                badgeColor = GatewayTheme.accentPurple
            } else {
                badge = nil
                badgeColor = GatewayTheme.accentGreen
            }
            return RuntimeModelOption(
                id: id,
                title: id,
                subtitle: subtitleParts.joined(separator: " · "),
                badge: badge,
                badgeColor: badgeColor,
                trailing: formattedSize(item["size"] as? NSNumber)
            )
        }
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw GatewayProviderError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw GatewayProviderError.httpStatus(http.statusCode)
        }
    }

    private static func openAIEndpointURL(baseURL: String, endpoint: String) -> URL? {
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanEndpoint = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path == "v1" || path.hasSuffix("/v1") {
            components.path = "/" + [path, cleanEndpoint].joined(separator: "/")
        } else {
            components.path = "/" + [path, "v1", cleanEndpoint].filter { !$0.isEmpty }.joined(separator: "/")
        }
        return components.url
    }

    private static func rootEndpointURL(baseURL: String, endpoint: String) -> URL? {
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        var pathParts = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        if pathParts.last?.lowercased() == "v1" {
            pathParts.removeLast()
        }
        pathParts.append(contentsOf: endpoint
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty })
        components.path = "/" + pathParts.joined(separator: "/")
        return components.url
    }

    private static func cleanModels(_ models: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for model in models {
            let clean = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    private static func formattedSize(_ number: NSNumber?) -> String? {
        guard let number else { return nil }
        let bytes = number.doubleValue
        guard bytes >= 1_000_000 else { return nil }
        let gb = bytes / 1_000_000_000
        return String(format: "%.1f GB", gb)
    }
}
