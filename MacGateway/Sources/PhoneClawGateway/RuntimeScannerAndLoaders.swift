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
        scan(
            kind: kind,
            homeDirectory: URL(fileURLWithPath: NSHomeDirectory()),
            systemBinDirectories: ["/opt/homebrew/bin", "/usr/local/bin"],
            applicationDirectories: ["/Applications"],
            fileManager: .default,
            shellLookup: { shellCommandPath($0) }
        )
    }

    static func scan(
        kind: ProviderKind,
        homeDirectory: URL,
        systemBinDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin"],
        applicationDirectories: [String] = ["/Applications"],
        fileManager: FileManager = .default,
        shellLookup: ((String) -> String?)? = nil
    ) -> LocalRuntimeScan {
        switch kind {
        case .codexCLI:
            return LocalRuntimeScan(
                executablePath: resolveExecutable(
                    "codex",
                    homeDirectory: homeDirectory,
                    systemBinDirectories: systemBinDirectories,
                    extraPaths: codexExecutablePathsFromNVM(homeDirectory: homeDirectory, fileManager: fileManager),
                    fileManager: fileManager,
                    shellLookup: shellLookup
                ),
                appPath: nil
            )
        case .antigravityCLI:
            return LocalRuntimeScan(
                executablePath: resolveExecutable(
                    "agy",
                    homeDirectory: homeDirectory,
                    systemBinDirectories: systemBinDirectories,
                    extraPaths: [],
                    fileManager: fileManager,
                    shellLookup: shellLookup
                ),
                appPath: nil
            )
        case .ollama:
            let ollamaAppPaths = applicationDirectories.map { "\($0)/Ollama.app/Contents/Resources/ollama" }
            return LocalRuntimeScan(
                executablePath: resolveExecutable(
                    "ollama",
                    homeDirectory: homeDirectory,
                    systemBinDirectories: systemBinDirectories,
                    extraPaths: ollamaAppPaths,
                    fileManager: fileManager,
                    shellLookup: shellLookup
                ),
                appPath: installedAppPath(
                    "Ollama.app",
                    homeDirectory: homeDirectory,
                    applicationDirectories: applicationDirectories,
                    fileManager: fileManager
                )
            )
        default:
            return LocalRuntimeScan(executablePath: nil, appPath: nil)
        }
    }

    private static func resolveExecutable(
        _ command: String,
        homeDirectory: URL,
        systemBinDirectories: [String],
        extraPaths: [String] = [],
        fileManager: FileManager = .default,
        shellLookup: ((String) -> String?)? = nil
    ) -> String? {
        for candidate in commonExecutablePaths(
            for: command,
            homeDirectory: homeDirectory,
            systemBinDirectories: systemBinDirectories
        ) + extraPaths {
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        if let shellPath = shellLookup?(command),
           fileManager.isExecutableFile(atPath: shellPath) {
            return shellPath
        }
        return nil
    }

    private static func commonExecutablePaths(
        for command: String,
        homeDirectory: URL,
        systemBinDirectories: [String]
    ) -> [String] {
        systemBinDirectories.map { "\($0)/\(command)" } + [
            homeDirectory.appendingPathComponent(".local/bin/\(command)").path,
        ]
    }

    private static func installedAppPath(
        _ appName: String,
        homeDirectory: URL,
        applicationDirectories: [String],
        fileManager: FileManager
    ) -> String? {
        let paths = applicationDirectories.map { "\($0)/\(appName)" } + [
            homeDirectory.appendingPathComponent("Applications/\(appName)").path,
        ]
        return paths.first { fileManager.fileExists(atPath: $0) }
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

    static func codexExecutablePathsFromNVM(
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory()),
        fileManager: FileManager = .default
    ) -> [String] {
        let versionsURL = homeDirectory
            .appendingPathComponent(".nvm/versions/node")
        guard let versions = try? fileManager.contentsOfDirectory(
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

    static func load(homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory())) -> [CodexCLIModelOption] {
        let cacheURL = homeDirectory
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

        if let configured = configuredModelName(homeDirectory: homeDirectory) {
            return [CodexCLIModelOption(id: configured, title: configured, priority: 0)]
        }
        return []
    }

    private static func configuredModelName(homeDirectory: URL) -> String? {
        let url = homeDirectory
            .appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = stripTOMLInlineComment(String(rawLine))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            // 进入任意 TOML [table] 段后不再属于顶层默认配置，停止扫描防止误读子 profile 的 model。
            if line.hasPrefix("[") { break }
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces) == "model" else {
                continue
            }
            let value = parseTOMLStringValue(parts[1])
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func parseTOMLStringValue(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 6, trimmed.hasPrefix("\"\"\""), trimmed.hasSuffix("\"\"\"") {
            let inner = String(trimmed.dropFirst(3).dropLast(3))
            return unescapeTOMLBasicString(inner)
        }
        if trimmed.count >= 6, trimmed.hasPrefix("'''"), trimmed.hasSuffix("'''") {
            return String(trimmed.dropFirst(3).dropLast(3))
        }
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            let inner = String(trimmed.dropFirst().dropLast())
            return unescapeTOMLBasicString(inner)
        }
        if trimmed.count >= 2, trimmed.hasPrefix("'"), trimmed.hasSuffix("'") {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func unescapeTOMLBasicString(_ content: String) -> String {
        var result = String.UnicodeScalarView()
        let scalars = content.unicodeScalars
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let ch = scalars[idx]
            if ch == "\\" {
                let next = scalars.index(after: idx)
                guard next < scalars.endIndex else {
                    result.append(ch)
                    break
                }
                let esc = scalars[next]
                switch esc {
                case "\\": result.append("\\")
                case "\"": result.append("\"")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                case "b": result.append(UnicodeScalar(0x08))
                case "f": result.append(UnicodeScalar(0x0C))
                default: result.append(esc)
                }
                idx = scalars.index(after: next)
            } else {
                result.append(ch)
                idx = scalars.index(after: idx)
            }
        }
        return String(result)
    }

    static func stripTOMLInlineComment(_ line: String) -> String {
        enum QuoteMode {
            case none
            case single
            case double
            case tripleSingle
            case tripleDouble
        }

        let scalars = line.unicodeScalars
        func matchThree(_ target: UnicodeScalar, at start: String.UnicodeScalarView.Index) -> String.UnicodeScalarView.Index? {
            guard start < scalars.endIndex, scalars[start] == target else { return nil }
            let second = scalars.index(after: start)
            guard second < scalars.endIndex, scalars[second] == target else { return nil }
            let third = scalars.index(after: second)
            guard third < scalars.endIndex, scalars[third] == target else { return nil }
            return scalars.index(after: third)
        }

        var mode: QuoteMode = .none
        var escaped = false
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let ch = scalars[idx]
            switch mode {
            case .none:
                if ch == "#" {
                    return String(scalars[..<idx])
                } else if let afterThree = matchThree("\"", at: idx) {
                    mode = .tripleDouble
                    idx = afterThree
                } else if ch == "\"" {
                    mode = .double
                    idx = scalars.index(after: idx)
                } else if let afterThree = matchThree("'", at: idx) {
                    mode = .tripleSingle
                    idx = afterThree
                } else if ch == "'" {
                    mode = .single
                    idx = scalars.index(after: idx)
                } else {
                    idx = scalars.index(after: idx)
                }
            case .double:
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    mode = .none
                }
                idx = scalars.index(after: idx)
            case .single:
                if ch == "'" {
                    mode = .none
                }
                idx = scalars.index(after: idx)
            case .tripleDouble:
                if escaped {
                    escaped = false
                    idx = scalars.index(after: idx)
                } else if ch == "\\" {
                    escaped = true
                    idx = scalars.index(after: idx)
                } else if let afterThree = matchThree("\"", at: idx) {
                    if afterThree < scalars.endIndex, scalars[afterThree] == "\"" {
                        idx = scalars.index(after: idx)
                    } else {
                        mode = .none
                        idx = afterThree
                    }
                } else {
                    idx = scalars.index(after: idx)
                }
            case .tripleSingle:
                if let afterThree = matchThree("'", at: idx) {
                    if afterThree < scalars.endIndex, scalars[afterThree] == "'" {
                        idx = scalars.index(after: idx)
                    } else {
                        mode = .none
                        idx = afterThree
                    }
                } else {
                    idx = scalars.index(after: idx)
                }
            }
        }
        return line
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
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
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
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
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
