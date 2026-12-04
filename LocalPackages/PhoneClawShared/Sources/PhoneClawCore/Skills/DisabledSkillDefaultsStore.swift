import Foundation

/// 跨平台禁用技能集合持久化存储（纯 Foundation，不引入任何 UI 框架）。
/// 作为 `SkillRegistry` 启用态的持久化基石，统一承担键名管理、别名归一化、排序写回与启用态计算。
public struct DisabledSkillDefaultsStore {
    public static let defaultDisabledSkillIDsKey = "PhoneClaw.disabledSkillIDs"

    public static let defaultSkillAliases: [String: String] = [
        "contacts_delete": "contacts",
        "contacts-delete": "contacts"
    ]

    public let defaultsKey: String
    public let aliases: [String: String]
    private let userDefaults: UserDefaults

    public private(set) var disabledSkillIDs: Set<String>

    public init(
        userDefaults: UserDefaults = .standard,
        defaultsKey: String = DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey,
        aliases: [String: String] = DisabledSkillDefaultsStore.defaultSkillAliases
    ) {
        self.userDefaults = userDefaults
        self.defaultsKey = defaultsKey
        self.aliases = aliases
        let rawList = userDefaults.stringArray(forKey: defaultsKey) ?? []
        self.disabledSkillIDs = Self.normalizedIDSet(from: rawList, aliases: aliases)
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
        return !metadataDisabled && !disabledSkillIDs.contains(canonicalID)
    }

    @discardableResult
    public mutating func setEnabled(_ skillID: String, enabled: Bool) -> String {
        let canonicalID = canonicalSkillID(for: skillID)
        guard !canonicalID.isEmpty else { return canonicalID }
        if enabled {
            disabledSkillIDs.remove(canonicalID)
        } else {
            disabledSkillIDs.insert(canonicalID)
        }
        userDefaults.set(disabledSkillIDs.sorted(), forKey: defaultsKey)
        return canonicalID
    }
}
