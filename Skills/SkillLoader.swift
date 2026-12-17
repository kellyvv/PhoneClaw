import Foundation
import PhoneClawCore
import Yams

// MARK: - SKILL.md 解析 + Skill Registry 主工程适配

struct SkillMetadata {
    let id: String              // 目录名 "clipboard"
    let name: String            // 默认英文名 / 回退显示名
    let localizedNameZh: String?
    let description: String
    let version: String
    let icon: String
    let disabled: Bool
    let type: SkillType         // 类别 (frontmatter `type:` 必填, 缺省视为 .device)
    let activationMode: SkillActivationMode
    let history: SkillHistoryPolicy
    let sideEffects: SkillSideEffectPolicy
    let requiresTimeAnchor: Bool
    let triggers: [String]
    let allowedTools: [String]
    let examples: [SkillExample]
    let chipPrompt: String?
    let chipLabel: String?

    init(from parsed: ParsedSkillMetadata) {
        self.id = parsed.id
        self.name = parsed.name
        self.localizedNameZh = parsed.localizedNameZh
        self.description = parsed.description
        self.version = parsed.version
        self.icon = parsed.icon
        self.disabled = parsed.disabled
        self.type = parsed.type
        self.activationMode = parsed.activationMode
        self.history = parsed.history
        self.sideEffects = parsed.sideEffects
        self.requiresTimeAnchor = parsed.requiresTimeAnchor
        self.triggers = parsed.triggers
        self.allowedTools = parsed.allowedTools
        self.examples = parsed.examples
        self.chipPrompt = parsed.chipPrompt
        self.chipLabel = parsed.chipLabel
    }

    var displayName: String {
        if LanguageService.shared.current.isChinese,
           let localizedNameZh,
           !localizedNameZh.isEmpty {
            return localizedNameZh
        }
        return name
    }
}

struct SkillDefinition: Identifiable {
    let id: String
    let filePath: URL           // 内容来源 URL (bundle 或 override)
    let metadata: SkillMetadata
    var body: String?           // Markdown body (register 时已解析填充)
    var isEnabled: Bool

    /// 完整的 SKILL.md 原始内容
    var rawContent: String? {
        try? String(contentsOf: filePath, encoding: .utf8)
    }
}

// MARK: - Skill Loader (无状态: 解析 + bundle 读取)

enum SkillLoader {

    static func loadFromBundle(id: String) -> SkillDefinition? {
        let libraryURL = Bundle.main.bundleURL.appendingPathComponent("Library/\(id)", isDirectory: true)

        let candidateFile: URL = {
            let candidates: [String]
            switch LanguageService.shared.current.resolved {
            case .ja:
                candidates = ["SKILL.ja.md", "SKILL.en.md", "SKILL.md"]
            case .en:
                candidates = ["SKILL.en.md", "SKILL.md"]
            default:
                candidates = ["SKILL.md"]
            }
            for name in candidates {
                let url = libraryURL.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    return url
                }
            }
            return libraryURL.appendingPathComponent("SKILL.md")
        }()

        guard FileManager.default.fileExists(atPath: candidateFile.path) else {
            print("[SkillLoader] skill '\(id)' 未找到: \(candidateFile.path)")
            return nil
        }
        guard let content = try? String(contentsOf: candidateFile, encoding: .utf8) else {
            print("[SkillLoader] skill '\(id)' 读取失败")
            return nil
        }
        return parseDefinition(id: id, content: content, filePath: candidateFile)
    }

    /// 从任意 URL 读取并解析
    static func loadFromFile(id: String, url: URL) -> SkillDefinition? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parseDefinition(id: id, content: content, filePath: url)
    }

    /// 仅解析 SKILL.md 的 YAML Frontmatter 字典（供保存前严格校验使用）。
    static func parseFrontmatter(_ content: String) -> [String: Any]? {
        SkillMarkdownParser.parseFrontmatter(
            content,
            frontmatterYAMLParser: { yamlString in
                try? Yams.load(yaml: yamlString) as? [String: Any]
            }
        )
    }

    /// 解析 SKILL.md 文本为 SkillDefinition（委托 PhoneClawCore 共享解析器 + Yams）
    static func parseDefinition(id: String, content: String, filePath: URL) -> SkillDefinition? {
        guard let parsed = SkillMarkdownParser.parse(
            id: id,
            content: content,
            frontmatterYAMLParser: { yamlString in
                try? Yams.load(yaml: yamlString) as? [String: Any]
            }
        ) else {
            return nil
        }

        let metadata = SkillMetadata(from: parsed.metadata)
        // 默认启用态仅基于 frontmatter；进入 SkillRegistry.register(_:) 后会叠加持久化禁用集合收敛为唯一事实源
        return SkillDefinition(
            id: id,
            filePath: filePath,
            metadata: metadata,
            body: parsed.body,
            isEnabled: !metadata.disabled
        )
    }
}
