import Foundation
import SwiftUI

// MARK: - 桌面网关核心数据模型与配置契约

struct ProviderStatus: Identifiable {
    let id: String
    let reachable: Bool
    let modelCount: Int
    let detail: String?
}

enum ProviderKind: String, Codable, CaseIterable, Identifiable {
    case codexCLI
    case antigravityCLI
    case ollama
    case openai
    case openRouter
    case deepSeek
    case miniMax
    case miMo
    case aiHubMix
    case senseAudio
    case lmStudio
    case liteLLM
    case vLLM
    case openAICompatible
    case echo

    var id: String { rawValue }

    static var catalogCases: [ProviderKind] {
        [.codexCLI, .antigravityCLI, .ollama]
    }

    var title: String {
        switch self {
        case .codexCLI: return "Codex CLI"
        case .antigravityCLI: return "Antigravity CLI"
        case .ollama: return "Ollama"
        case .openai: return "OpenAI"
        case .openRouter: return "OpenRouter"
        case .deepSeek: return "DeepSeek"
        case .miniMax: return "MiniMax"
        case .miMo: return "MiMo"
        case .aiHubMix: return "AIHubMix"
        case .senseAudio: return "SenseAudio"
        case .lmStudio: return "LM Studio"
        case .liteLLM: return "LiteLLM"
        case .vLLM: return "vLLM"
        case .openAICompatible: return "OpenAI 兼容"
        case .echo: return "诊断 Echo"
        }
    }

    var systemImage: String {
        switch self {
        case .codexCLI: return "chevron.left.forwardslash.chevron.right"
        case .antigravityCLI: return "sparkle.magnifyingglass"
        case .ollama: return "circle.hexagongrid"
        case .openai: return "sparkles"
        case .openRouter: return "point.3.connected.trianglepath.dotted"
        case .deepSeek: return "waveform.path.ecg"
        case .miniMax: return "bolt.horizontal"
        case .miMo: return "m.circle"
        case .aiHubMix: return "square.grid.2x2"
        case .senseAudio: return "waveform"
        case .lmStudio: return "desktopcomputer"
        case .liteLLM: return "switch.2"
        case .vLLM: return "cpu"
        case .openAICompatible: return "globe"
        case .echo: return "wrench.and.screwdriver"
        }
    }

    var shortDescription: String {
        switch self {
        case .codexCLI: return "本机 Codex 命令"
        case .antigravityCLI: return "本机 Antigravity 命令"
        case .ollama: return "本机 Ollama 服务"
        case .openai: return "OpenAI 官方 API"
        case .openRouter: return "多模型聚合路由"
        case .deepSeek: return "DeepSeek API"
        case .miniMax: return "MiniMax API"
        case .miMo: return "小米 MiMo API"
        case .aiHubMix: return "AIHubMix 聚合"
        case .senseAudio: return "SenseAudio API"
        case .lmStudio: return "本机 LM Studio"
        case .liteLLM: return "自托管 LiteLLM"
        case .vLLM: return "自托管 vLLM"
        case .openAICompatible: return "兼容接口"
        case .echo: return "本地诊断"
        }
    }

    var defaultID: String {
        switch self {
        case .codexCLI: return "codex"
        case .antigravityCLI: return "antigravity"
        case .ollama: return "ollama"
        case .openai: return "openai"
        case .openRouter: return "openrouter"
        case .deepSeek: return "deepseek"
        case .miniMax: return "minimax"
        case .miMo: return "mimo"
        case .aiHubMix: return "aihubmix"
        case .senseAudio: return "senseaudio"
        case .lmStudio: return "lmstudio"
        case .liteLLM: return "litellm"
        case .vLLM: return "vllm"
        case .openAICompatible: return "custom"
        case .echo: return "echo"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .codexCLI: return "codex"
        case .antigravityCLI: return "agy"
        case .ollama: return "http://127.0.0.1:11434"
        case .openai: return "https://api.openai.com/v1"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .deepSeek: return "https://api.deepseek.com"
        case .miniMax: return "https://api.minimaxi.com/v1"
        case .miMo: return "https://token-plan-cn.xiaomimimo.com/v1"
        case .aiHubMix: return "https://aihubmix.com/v1"
        case .senseAudio: return "https://api.senseaudio.cn"
        case .lmStudio: return "http://127.0.0.1:1234"
        case .liteLLM: return "http://127.0.0.1:4000"
        case .vLLM: return "http://127.0.0.1:8000"
        case .openAICompatible: return "https://"
        case .echo: return ""
        }
    }

    var needsAPIKey: Bool {
        switch self {
        case .openai, .openRouter, .deepSeek, .miniMax, .miMo, .aiHubMix, .senseAudio: return true
        case .codexCLI, .antigravityCLI, .ollama, .lmStudio, .liteLLM, .vLLM, .openAICompatible, .echo: return false
        }
    }

    var commonlyUsesAPIKey: Bool {
        switch self {
        case .openai, .openRouter, .deepSeek, .miniMax, .miMo, .aiHubMix, .senseAudio, .liteLLM, .openAICompatible: return true
        case .codexCLI, .antigravityCLI, .ollama, .lmStudio, .vLLM, .echo: return false
        }
    }

    var isMainRuntimeSource: Bool {
        switch self {
        case .codexCLI, .antigravityCLI, .ollama: return true
        default: return false
        }
    }

    var usesCommand: Bool {
        switch self {
        case .codexCLI, .antigravityCLI: return true
        default: return false
        }
    }

    var canSelectAsRuntimeSource: Bool {
        isMainRuntimeSource
    }

    var defaultModelsText: String {
        switch self {
        case .codexCLI:
            return ""
        case .antigravityCLI:
            return ""
        case .ollama:
            return ""
        case .openai:
            return "gpt-4o-mini, gpt-4o"
        case .openRouter:
            return "anthropic/claude-3.7-sonnet, google/gemini-2.5-flash, openai/gpt-4o"
        case .deepSeek:
            return "deepseek-chat, deepseek-reasoner"
        case .miniMax:
            return "MiniMax-M2.7-highspeed, MiniMax-M2.7"
        case .miMo:
            return "mimo-v2.5-pro"
        case .aiHubMix:
            return "gpt-5.5, gpt-4o-mini, claude-sonnet-4-5, gemini-2.0-flash, deepseek-chat"
        case .senseAudio:
            return "senseaudio-s2, senseaudio-s2-flash, deepseek-v4-flash"
        case .lmStudio, .liteLLM, .vLLM, .openAICompatible:
            return ""
        case .echo:
            return "echo"
        }
    }
}

/// 用户可配置的提供方配置。`name` 是路由标识符，保留全量编解码键保障历史配置兼容性。
struct ProviderConfig: Codable, Identifiable, Equatable {
    /// 仅在钥匙串迁移/保存失败需要保底保留旧明文字段时，由 `GatewayModel` 注入的受保护账号 UUID 集合。
    /// 普通 `JSONEncoder().encode` 不携带此键，默认严格省略 `.apiKey` 字段。
    static let preservedPlaintextAccountsUserInfoKey = CodingUserInfoKey(
        rawValue: "ai.phoneclaw.gateway.preservedPlaintextAccounts"
    )!

    var uuid = UUID()
    var name: String
    var baseURL: String
    var kind: ProviderKind
    var apiKey: String
    var modelsText: String
    var enabled: Bool
    var id: UUID { uuid }

    init(
        uuid: UUID = UUID(),
        name: String,
        baseURL: String,
        kind: ProviderKind = .openAICompatible,
        apiKey: String = "",
        modelsText: String = "",
        enabled: Bool
    ) {
        self.uuid = uuid
        self.name = name
        self.baseURL = baseURL
        self.kind = kind
        self.apiKey = apiKey
        self.modelsText = modelsText
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case uuid, name, baseURL, kind, apiKey, modelsText, enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uuid = try c.decodeIfPresent(UUID.self, forKey: .uuid) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        kind = try c.decodeIfPresent(ProviderKind.self, forKey: .kind) ?? (baseURL.isEmpty ? .echo : .openAICompatible)
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        modelsText = try c.decodeIfPresent(String.self, forKey: .modelsText) ?? ""
        enabled = try c.decode(Bool.self, forKey: .enabled)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(uuid, forKey: .uuid)
        try c.encode(name, forKey: .name)
        try c.encode(baseURL, forKey: .baseURL)
        try c.encode(kind, forKey: .kind)
        if let preservedIDs = encoder.userInfo[Self.preservedPlaintextAccountsUserInfoKey] as? Set<UUID>,
           preservedIDs.contains(uuid) {
            let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanKey.isEmpty {
                try c.encode(cleanKey, forKey: .apiKey)
            }
        }
        try c.encode(modelsText, forKey: .modelsText)
        try c.encode(enabled, forKey: .enabled)
    }
}

/// 一条待审批的配对请求，通过续体把网关线程的等待恢复起来。
struct ApprovalRequest: Identifiable {
    let id = UUID()
    let name: String
    let resume: (Bool) -> Void
}

struct RuntimeEvent: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
}

enum GatewaySection: String, CaseIterable, Identifiable {
    case providers
    case devices
    case logs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .providers: return "运行源"
        case .devices: return "设备"
        case .logs: return "日志"
        }
    }

    var subtitle: String {
        switch self {
        case .providers: return "Local private runtime"
        case .devices: return "Paired iPhone clients"
        case .logs: return "Recent events"
        }
    }

    var systemImage: String {
        switch self {
        case .providers: return "point.topleft.down.curvedto.point.bottomright.up"
        case .devices: return "iphone"
        case .logs: return "list.bullet.rectangle"
        }
    }
}

struct RuntimeModelOption: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let badge: String?
    let badgeColor: Color
    let trailing: String?
}
