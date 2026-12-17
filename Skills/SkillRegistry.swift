import Foundation
import PhoneClawCore

// MARK: - Skill Registry (有状态: 注册/查询/启用/保存)
//
// 对称 ToolRegistry。持有 [id: SkillDefinition], 提供注册制 API。
// 解析和 bundle 读取由无状态的 SkillLoader (SkillLoader.swift) 提供。

enum SkillSaveError: LocalizedError, Equatable {
    case invalidSkillID(String)
    case invalidFormat
    case unknownAllowedTools([String])

    var errorDescription: String? {
        switch self {
        case .invalidSkillID(let id):
            return tr(
                "无效的技能标识：\(id)",
                "Invalid skill identifier: \(id)",
                "無効なスキル識別子です：\(id)"
            )
        case .invalidFormat:
            return tr(
                "SKILL.md 格式无效：缺少合法的 YAML Frontmatter 或名称。",
                "Invalid SKILL.md format: missing valid YAML frontmatter or name.",
                "SKILL.md の形式が無効です。有効な YAML フロントマターまたは名前がありません。"
            )
        case .unknownAllowedTools(let tools):
            let joined = tools.joined(separator: ", ")
            return tr(
                "包含未注册的工具名：\(joined)",
                "Contains unregistered tool name(s): \(joined)",
                "未登録のツール名が含まれています：\(joined)"
            )
        }
    }
}

class SkillRegistry {
    static let disabledSkillIDsDefaultsKey = DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey
    static let enabledSkillIDsDefaultsKey = DisabledSkillDefaultsStore.defaultEnabledSkillIDsKey

    private static var didLogSuccessfulValidation = false

    private static let skillAliases: [String: String] = DisabledSkillDefaultsStore.defaultSkillAliases

    /// 用户编辑的 override 目录 (runtime 可写)
    let overridesDirectory: URL

    private var disabledSkillStore: DisabledSkillDefaultsStore
    private let toolExists: (String) -> Bool

    /// Registry: skill id -> SkillDefinition (唯一事实源)
    private var skills: [String: SkillDefinition] = [:]

    init(
        userDefaults: UserDefaults = .standard,
        overridesDirectory: URL? = nil,
        registerBuiltIns: Bool = true,
        toolExists: @escaping (String) -> Bool = { ToolRegistry.shared.hasToolNamed($0) }
    ) {
        self.disabledSkillStore = DisabledSkillDefaultsStore(
            userDefaults: userDefaults,
            defaultsKey: Self.disabledSkillIDsDefaultsKey,
            aliases: Self.skillAliases,
            enabledDefaultsKey: Self.enabledSkillIDsDefaultsKey
        )
        self.toolExists = toolExists

        if let overridesDirectory {
            self.overridesDirectory = overridesDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.overridesDirectory = appSupport.appendingPathComponent("PhoneClaw/skills", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.overridesDirectory, withIntermediateDirectories: true)
        if registerBuiltIns {
            registerBuiltInSkills()
        }
    }

    // MARK: - 公开 API

    /// 返回所有已注册的 skill。
    /// 名字沿用 discoverSkills() 以保持向后兼容, 实际是 "all registered"。
    func discoverSkills() -> [SkillDefinition] {
        Array(skills.values).sorted { $0.id < $1.id }
    }

    /// 返回当前已启用的技能定义列表。
    func enabledDefinitions() -> [SkillDefinition] {
        discoverSkills().filter { isSkillEnabled($0.id) }
    }

    /// 唯一权威的技能启用态查询入口。
    func isSkillEnabled(_ skillId: String) -> Bool {
        let id = canonicalSkillId(for: skillId)
        guard let def = skills[id] else { return false }
        return disabledSkillStore.isSkillEnabled(skillID: id, metadataDisabled: def.metadata.disabled)
    }

    /// 返回 skill body (register 时已解析, 直接从 cache 返回)
    func loadBody(skillId: String) -> String? {
        let id = canonicalSkillId(for: skillId)
        return skills[id]?.body
    }

    /// 按当前界面语言隔离 override 文件名，避免在中文下保存覆盖后切英文/日文继续被中文文件劫持。
    static func overrideFilename(for language: AppLanguage = LanguageService.shared.current.resolved) -> String {
        switch language {
        case .ja:
            return "SKILL.ja.md"
        case .en:
            return "SKILL.en.md"
        default:
            return "SKILL.md"
        }
    }

    func overrideFileURL(
        for skillId: String,
        language: AppLanguage = LanguageService.shared.current.resolved
    ) -> URL {
        let canonicalID = canonicalSkillId(for: skillId)
        return overridesDirectory
            .appendingPathComponent(canonicalID, isDirectory: true)
            .appendingPathComponent(Self.overrideFilename(for: language))
    }

    /// 用户保存 SKILL.md：先完整解析并校验 frontmatter 与 allowed-tools，通过后再原子落盘并注册。
    func saveSkill(
        skillId: String,
        content: String,
        language: AppLanguage = LanguageService.shared.current.resolved
    ) throws {
        let canonicalID = canonicalSkillId(for: skillId).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonicalID.isEmpty,
              !canonicalID.contains("/"),
              !canonicalID.contains("\\"),
              !canonicalID.contains(".."),
              canonicalID != "." else {
            throw SkillSaveError.invalidSkillID(skillId)
        }

        let dir = overridesDirectory.appendingPathComponent(canonicalID, isDirectory: true)
        let file = dir.appendingPathComponent(Self.overrideFilename(for: language))

        // 1. 落盘前严格校验：必须具备合法 YAML Frontmatter、显式非空 name，且 allowed-tools 类型合法，绝不污染磁盘
        guard let frontmatter = SkillLoader.parseFrontmatter(content),
              let explicitName = frontmatter["name"] as? String,
              !explicitName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SkillSaveError.invalidFormat
        }
        if let rawAllowedTools = frontmatter["allowed-tools"], !(rawAllowedTools is NSNull) {
            guard rawAllowedTools is [String] else {
                throw SkillSaveError.invalidFormat
            }
        }
        guard let parsed = SkillLoader.parseDefinition(id: canonicalID, content: content, filePath: file) else {
            throw SkillSaveError.invalidFormat
        }

        // 2. 校验 allowed-tools 均存在于工具注册表
        let unknownTools = parsed.metadata.allowedTools.filter { !toolExists($0) }
        if !unknownTools.isEmpty {
            throw SkillSaveError.unknownAllowedTools(unknownTools)
        }

        // 3. 校验全部通过后才原子落盘并注册
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: file, atomically: true, encoding: .utf8)
        register(parsed)
    }

    /// 重载所有 (清空 registry 并重新注册，启用态自动沿用唯一事实源计算)
    func reloadAll() -> [SkillDefinition] {
        skills.removeAll()
        registerBuiltInSkills()
        return discoverSkills()
    }

    /// 根据工具名反查 skill id（按技能 ID 字典序排序后确定性匹配）
    func findSkillId(forTool toolName: String) -> String? {
        for id in skills.keys.sorted() {
            if let def = skills[id], def.metadata.allowedTools.contains(toolName) {
                return id
            }
        }
        return nil
    }

    /// 获取注册的 SkillDefinition
    func getDefinition(_ skillId: String) -> SkillDefinition? {
        skills[canonicalSkillId(for: skillId)]
    }

    /// 更新启用状态并立即原子持久化至 UserDefaults
    func setEnabled(_ skillId: String, enabled: Bool) {
        let lookupID = canonicalSkillId(for: skillId)
        let metadataDisabled = skills[lookupID]?.metadata.disabled
        let canonicalID = disabledSkillStore.setEnabled(
            skillId,
            enabled: enabled,
            metadataDisabled: metadataDisabled
        )
        if var def = skills[canonicalID] {
            def.isEnabled = disabledSkillStore.isSkillEnabled(
                skillID: canonicalID,
                metadataDisabled: def.metadata.disabled
            )
            skills[canonicalID] = def
        }
    }

    /// 别名归一化 (例如 "contacts_delete" -> "contacts")
    func canonicalSkillId(for skillId: String) -> String {
        disabledSkillStore.canonicalSkillID(for: skillId)
    }

    // MARK: - 注册 API (core)

    /// 核心注册 API。传入一个 SkillDefinition 就注册进 registry。
    ///
    /// 来源无感知: bundle / 下载 / import / in-app 创建 都走同一个入口，
    /// 并统一通过 `disabledSkillStore.isSkillEnabled`（优先遵从用户显式开关偏好，未操作时回退 `metadata.disabled`）计算启用态。
    func register(_ definition: SkillDefinition) {
        let canonicalID = canonicalSkillId(for: definition.id)
        var resolvedDefinition = definition
        resolvedDefinition.isEnabled = disabledSkillStore.isSkillEnabled(
            skillID: canonicalID,
            metadataDisabled: definition.metadata.disabled
        )
        skills[canonicalID] = resolvedDefinition
    }

    // MARK: - Built-in 注册 (从 bundle)

    /// 注册一个内置 skill: 优先当前语言对应的用户 override, 否则从 bundle 加载对应语言版本。
    private func registerBuiltIn(id: String) {
        let resolvedLanguage = LanguageService.shared.current.resolved
        // 1. 优先当前语言的 override，绝不拿中文 override 劫持英文/日文界面
        let overrideFile = overridesDirectory
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(Self.overrideFilename(for: resolvedLanguage))

        if FileManager.default.fileExists(atPath: overrideFile.path),
           let def = SkillLoader.loadFromFile(id: id, url: overrideFile) {
            register(def)
            return
        }

        // 2. 从 bundle 读取
        if let def = SkillLoader.loadFromBundle(id: id) {
            register(def)
        }
    }

    /// Built-in skill 注册列表。对称 ToolRegistry.registerBuiltInTools 的模式:
    /// 显式声明要启用什么, 数据在 SKILL.md, 这里只是"加这一行让它被加载"。
    ///
    /// 加新内置 skill 的流程:
    ///   1. 在 `Skills/Library/<new-id>/` 创建 SKILL.md
    ///   2. 在 Xcode 里把 Library/<new-id>/ 加进 PhoneClaw target (bundle)
    ///   3. 在下面加一行 `registerBuiltIn(id: "<new-id>")`
    private func registerBuiltInSkills() {
        registerBuiltIn(id: "clipboard")
        registerBuiltIn(id: "calendar")
        registerBuiltIn(id: "reminders")
        registerBuiltIn(id: "contacts")
        registerBuiltIn(id: "translate")
        registerBuiltIn(id: "health")
        registerBuiltIn(id: "web-search")

        validateRegisteredSkills()
    }

    // MARK: - Load-time validation
    //
    // 校验所有 SKILL.md 的 `allowed-tools` 字段引用的 tool 名都真实存在于
    // ToolRegistry。SKILL.md 是手工维护的 frontmatter, 没有编译时检查;
    // 这里在启动时一次性 cross-check, 写错的 tool 名会立刻在控制台暴露,
    // 而不是等运行时模型 emit tool_call 然后被 cage 静默丢弃。
    //
    // 这是 ToolRegistry "白名单"角色的另一个体现: 不只在运行时丢弃非法
    // 调用, 也在加载时拒绝非法引用。

    private func validateRegisteredSkills() {
        let registry = ToolRegistry.shared
        var hadError = false
        for id in skills.keys.sorted() {
            guard let def = skills[id] else { continue }
            for toolName in def.metadata.allowedTools {
                if registry.find(name: toolName) == nil {
                    print("[SkillRegistry] ⚠️ skill '\(id)' 的 allowed-tools 引用了未注册的工具 '\(toolName)'")
                    hadError = true
                }
            }
        }
        if !hadError && !Self.didLogSuccessfulValidation {
            Self.didLogSuccessfulValidation = true
            print("[SkillRegistry] ✓ 所有 \(skills.count) 个 skill 的 allowed-tools 校验通过")
        }
    }
}
