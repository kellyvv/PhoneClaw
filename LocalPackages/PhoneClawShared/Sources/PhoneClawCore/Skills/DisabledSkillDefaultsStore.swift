import Foundation

/// 跨平台禁用技能集合持久化存储（纯 Foundation，不引入任何 UI 框架）。
/// 作为 `SkillRegistry` 启用态的持久化基石，统一承担键名管理、别名归一化、排序写回与启用态计算。
public struct DisabledSkillDefaultsStore {
    public static let defaultDisabledSkillIDsKey = PhoneClawDefaultsKeys.disabledSkillIDs
    public static let defaultEnabledSkillIDsKey = PhoneClawDefaultsKeys.enabledSkillIDs

    public static let defaultSkillAliases: [String: String] = [
        "contacts_delete": "contacts",
        "contacts-delete": "contacts"
    ]

    public let defaultsKey: String
    public let enabledDefaultsKey: String
    public let aliases: [String: String]
    private let userDefaults: UserDefaults

    public private(set) var disabledSkillIDs: Set<String>
    public private(set) var enabledSkillIDs: Set<String>

    public init(
        userDefaults: UserDefaults = .standard,
        defaultsKey: String = DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey,
        aliases: [String: String] = DisabledSkillDefaultsStore.defaultSkillAliases,
        enabledDefaultsKey: String? = nil
    ) {
        self.userDefaults = userDefaults
        self.defaultsKey = defaultsKey
        let resolvedEnabledKey: String
        if let enabledDefaultsKey, !enabledDefaultsKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedEnabledKey = enabledDefaultsKey
        } else if defaultsKey == Self.defaultDisabledSkillIDsKey {
            resolvedEnabledKey = Self.defaultEnabledSkillIDsKey
        } else {
            resolvedEnabledKey = "\(defaultsKey).enabled"
        }
        self.enabledDefaultsKey = resolvedEnabledKey
        self.aliases = aliases

        let rawDisabledList = userDefaults.stringArray(forKey: defaultsKey) ?? []
        self.disabledSkillIDs = Self.normalizedIDSet(from: rawDisabledList, aliases: aliases)

        let rawEnabledList = userDefaults.stringArray(forKey: resolvedEnabledKey) ?? []
        self.enabledSkillIDs = Self.normalizedIDSet(from: rawEnabledList, aliases: aliases)
            .subtracting(self.disabledSkillIDs)
    }

    public static func canonicalSkillID(
        for skillID: String,
        aliases: [String: String] = defaultSkillAliases
    ) -> String {
        let trimmed = skillID.trimmingCharacters(in: .whitespacesAndNewlines)
        return aliases[trimmed] ?? trimmed
    }

    public static func normalizedIDSet(
        from rawIDs: [String],
        aliases: [String: String] = defaultSkillAliases
    ) -> Set<String> {
        Set(
            rawIDs.compactMap { rawID in
                let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return canonicalSkillID(for: trimmed, aliases: aliases)
            }
        )
    }

    public func canonicalSkillID(for skillID: String) -> String {
        Self.canonicalSkillID(for: skillID, aliases: aliases)
    }

    public func isSkillEnabled(skillID: String, metadataDisabled: Bool) -> Bool {
        let canonicalID = canonicalSkillID(for: skillID)
        if disabledSkillIDs.contains(canonicalID) {
            return false
        }
        if enabledSkillIDs.contains(canonicalID) {
            return true
        }
        return !metadataDisabled
    }

    @discardableResult
    public mutating func setEnabled(
        _ skillID: String,
        enabled: Bool,
        metadataDisabled: Bool? = nil
    ) -> String {
        let canonicalID = canonicalSkillID(for: skillID)
        guard !canonicalID.isEmpty else { return canonicalID }
        if enabled {
            disabledSkillIDs.remove(canonicalID)
            if metadataDisabled == false {
                // 默认启用技能切回启用时仅撤销禁用覆盖，不写入强制启用集合，
                // 确保未来 SKILL.md 调整为默认禁用时仍能对未显式开启实验开关的用户生效。
                enabledSkillIDs.remove(canonicalID)
            } else {
                enabledSkillIDs.insert(canonicalID)
            }
        } else {
            enabledSkillIDs.remove(canonicalID)
            if metadataDisabled == true {
                // 默认禁用技能切回禁用时恢复跟随元数据默认禁用即可。
                disabledSkillIDs.remove(canonicalID)
            } else {
                disabledSkillIDs.insert(canonicalID)
            }
        }
        userDefaults.set(disabledSkillIDs.sorted(), forKey: defaultsKey)
        userDefaults.set(enabledSkillIDs.sorted(), forKey: enabledDefaultsKey)
        return canonicalID
    }
}
