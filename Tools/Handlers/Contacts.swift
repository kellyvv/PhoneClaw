import Contacts
import Foundation
import PhoneClawCore

enum ContactsTools {
    /// Shipping iOS builds do not request Apple's restricted `com.apple.developer.contacts.notes` entitlement.
    static let supportsContactNotesEntitlement = false

    private static let contactsContract = PhoneGroundToolContract(
        evidenceTypes: [.contacts],
        answerContract: .none,
        freshness: .userScopedData
    )

    static func register(into registry: ToolRegistry) {

        // ── contacts-upsert ──
        registry.register(RegisteredTool(
            name: "contacts-upsert",
            description: tr(
                "创建或更新联系人；若提供手机号则优先按手机号查重再更新",
                "Create or update a contact; when a phone number is provided, dedupe by phone first and update the matching contact",
                "連絡先を作成または更新します。電話番号が指定された場合は、まず電話番号で重複を確認してから更新します"
            ),
            parameters: tr(
                "name: 联系人姓名, phone: 手机号（可选）, company: 公司（可选）, email: 邮箱（可选）, notes: 备注（可选）",
                "name: contact name, phone: phone number (optional), company: company (optional), email: email address (optional), notes: notes (optional)",
                "name: 連絡先の名前, phone: 電話番号（任意）, company: 会社（任意）, email: メールアドレス（任意）, notes: メモ（任意）"
            ),
            phoneGroundContract: contactsContract,
            requiredParameters: ["name"],
            aliases: ["contacts_upsert"],
            execute: { args in
                try await upsertCanonical(args).detail
            },
            executeCanonical: { args in
                try await upsertCanonical(args)
            }
        ))

        // ── contacts-search ──
        registry.register(RegisteredTool(
            name: "contacts-search",
            description: tr(
                "搜索联系人，可按姓名、手机号、邮箱、identifier 或关键词查询联系方式",
                "Search contacts; look up contact info by name, phone, email, identifier or a free-text query",
                "連絡先を検索します。名前、電話番号、メールアドレス、identifier、またはキーワードで連絡先情報を調べられます"
            ),
            parameters: tr(
                "query: 搜索关键词（可选）, identifier: 联系人标识（可选）, name: 姓名（可选）, phone: 手机号（可选）, email: 邮箱（可选）",
                "query: search keyword (optional), identifier: contact identifier (optional), name: name (optional), phone: phone number (optional), email: email address (optional)",
                "query: 検索キーワード（任意）, identifier: 連絡先の識別子（任意）, name: 名前（任意）, phone: 電話番号（任意）, email: メールアドレス（任意）"
            ),
            phoneGroundContract: contactsContract,
            requiredAnyOfParameters: ["query", "identifier", "name", "phone", "email"],
            aliases: ["contacts_search"],
            execute: { args in
                try await searchCanonical(args).detail
            },
            executeCanonical: { args in
                try await searchCanonical(args)
            }
        ))

        // ── contacts-delete ──
        registry.register(RegisteredTool(
            name: "contacts-delete",
            description: tr(
                "删除联系人，可按姓名、手机号、邮箱、identifier 或关键词匹配后删除；匹配多个时必须继续消歧，不能批量删除",
                "Delete a contact matched by name, phone, email, identifier or a free-text query; when multiple contacts match, the caller must disambiguate instead of deleting in bulk",
                "連絡先を削除します。名前、電話番号、メールアドレス、identifier、またはキーワードで一致した連絡先を削除します。複数一致した場合は一括削除せず、必ず絞り込んでください"
            ),
            parameters: tr(
                "query: 搜索关键词（可选）, identifier: 联系人标识（可选）, name: 姓名（可选）, phone: 手机号（可选）, email: 邮箱（可选）",
                "query: search keyword (optional), identifier: contact identifier (optional), name: name (optional), phone: phone number (optional), email: email address (optional)",
                "query: 検索キーワード（任意）, identifier: 連絡先の識別子（任意）, name: 名前（任意）, phone: 電話番号（任意）, email: メールアドレス（任意）"
            ),
            phoneGroundContract: contactsContract,
            requiredAnyOfParameters: ["query", "identifier", "name", "phone", "email"],
            aliases: ["contacts_delete", "contacts-delete-contact"],
            execute: { args in
                try await deleteCanonical(args).detail
            },
            executeCanonical: { args in
                try await deleteCanonical(args)
            }
        ))
    }

    // MARK: - Testing Hook

    #if os(iOS)
    /// Thin store override for simulator white-box tests (never enabled in production).
    struct StoreOverride: @unchecked Sendable {
        var contactsByPhone: (_ phone: String) throws -> [CNContact]
        var contactsByIdentifier: (_ identifier: String) throws -> [CNContact]
        var allContacts: () throws -> [CNContact]
        var addContact: (_ contact: CNMutableContact) throws -> Void
        var updateContact: (_ contact: CNMutableContact) throws -> Void
        var deleteContact: (_ contact: CNContact) throws -> Void
    }

    private static let storeOverrideLock = NSLock()
    private static var _storeOverride: StoreOverride?
    static var storeOverride: StoreOverride? {
        get { storeOverrideLock.withLock { _storeOverride } }
        set { storeOverrideLock.withLock { _storeOverride = newValue } }
    }
    #endif

    // MARK: - Private Helpers

    private static func contactKeysToFetch() -> [CNKeyDescriptor] {
        [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactMiddleNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactJobTitleKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]
    }

    private static func findExistingContact(phone: String) throws -> CNContact? {
        let trimmed = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        #if os(iOS)
        if let override = storeOverride {
            return try override.contactsByPhone(trimmed).first
        }
        #endif

        let predicate = CNContact.predicateForContacts(
            matching: CNPhoneNumber(stringValue: trimmed)
        )
        return try SystemStores.contacts.unifiedContacts(
            matching: predicate,
            keysToFetch: contactKeysToFetch()
        ).first
    }

    private static func allContacts() throws -> [CNContact] {
        #if os(iOS)
        if let override = storeOverride {
            return try override.allContacts()
        }
        #endif
        var contacts: [CNContact] = []
        let request = CNContactFetchRequest(keysToFetch: contactKeysToFetch())
        request.sortOrder = .userDefault
        try SystemStores.contacts.enumerateContacts(with: request) { contact, _ in
            contacts.append(contact)
        }
        return contacts
    }

    static func formattedContactName(_ contact: CNContact) -> String {
        let manual = [contact.familyName, contact.middleName, contact.givenName]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined()
        if !manual.isEmpty {
            return manual
        }

        let nickname = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nickname.isEmpty {
            return nickname
        }

        let organization = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !organization.isEmpty {
            return organization
        }

        return tr("未命名联系人", "Unnamed contact", "名称未設定の連絡先")
    }

    static func contactSearchTexts(_ contact: CNContact) -> [String] {
        [
            formattedContactName(contact),
            contact.familyName,
            contact.middleName,
            contact.givenName,
            contact.nickname,
            contact.organizationName,
            contact.jobTitle
        ]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    }

    static func relaxedSearchAliases(for raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var aliases = [trimmed]
        let suffixes = ["总经理", "经理", "总监", "老板", "老师", "医生", "主任", "总", "哥", "姐"]
        for suffix in suffixes where trimmed.hasSuffix(suffix) {
            let candidate = String(trimmed.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.count >= 2 {
                aliases.append(candidate)
            }
        }

        let prefixes = ["老", "小", "阿"]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            let candidate = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.count >= 2 {
                aliases.append(candidate)
            }
        }

        return Array(NSOrderedSet(array: aliases)) as? [String] ?? aliases
    }

    static func normalizedPhoneDigits(_ raw: String) -> String {
        raw.compactMap { character -> String? in
            guard let value = character.wholeNumberValue else { return nil }
            return String(value)
        }.joined()
    }

    static func displayPhoneNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let digits = normalizedPhoneDigits(trimmed)
        let localDigits: String
        if digits.count == 13, digits.hasPrefix("86") {
            localDigits = String(digits.dropFirst(2))
        } else if trimmed.hasPrefix("+") {
            // 非 +86 的国际号码（如 +1 (415) 555-0199）严禁按中国 11 位手机号重排
            return trimmed
        } else {
            localDigits = digits
        }

        if localDigits.count == 11,
           localDigits.hasPrefix("1"),
           let secondDigit = localDigits.dropFirst().first,
           ("3"..."9").contains(secondDigit) {
            let first = localDigits.prefix(3)
            let middle = localDigits.dropFirst(3).prefix(4)
            let last = localDigits.suffix(4)
            return "\(first)-\(middle)-\(last)"
        }

        return trimmed
    }

    static func phoneMatches(_ stored: String, query: String) -> Bool {
        let stored = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty, !query.isEmpty else { return false }

        if stored.localizedCaseInsensitiveContains(query) {
            return true
        }

        let storedDigits = normalizedPhoneDigits(stored)
        let queryDigits = normalizedPhoneDigits(query)
        guard !storedDigits.isEmpty, !queryDigits.isEmpty else { return false }

        return storedDigits.contains(queryDigits) || queryDigits.contains(storedDigits)
    }

    static func primaryPhone(_ contact: CNContact) -> String? {
        contact.phoneNumbers
            .map { displayPhoneNumber($0.value.stringValue) }
            .first(where: { !$0.isEmpty })
    }

    static func primaryEmail(_ contact: CNContact) -> String? {
        contact.emailAddresses
            .map { String($0.value).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }

    static func contactSummaryDictionary(_ contact: CNContact) -> [String: Any] {
        [
            "identifier": contact.identifier,
            "name": formattedContactName(contact),
            "phone": primaryPhone(contact) ?? "",
            "company": contact.organizationName,
            "email": primaryEmail(contact) ?? ""
        ]
    }

    static func contactSummaryText(_ contact: CNContact) -> String {
        var parts = [formattedContactName(contact)]
        if let phone = primaryPhone(contact) {
            parts.append(tr("电话 \(phone)", "phone \(phone)", "電話 \(phone)"))
        }
        if let email = primaryEmail(contact) {
            parts.append(tr("邮箱 \(email)", "email \(email)", "メール \(email)"))
        }
        let company = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !company.isEmpty {
            parts.append(tr("公司 \(company)", "company \(company)", "会社 \(company)"))
        }
        return parts.joined(separator: tr("，", ", ", "、"))
    }

    private static func searchContacts(
        identifier: String? = nil,
        name: String? = nil,
        phone: String? = nil,
        email: String? = nil,
        query: String? = nil
    ) throws -> [CNContact] {
        let identifier = identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = phone?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = query?.trimmingCharacters(in: .whitespacesAndNewlines)

        let candidates: [CNContact]
        if let identifier, !identifier.isEmpty {
            #if os(iOS)
            if let override = storeOverride {
                candidates = try override.contactsByIdentifier(identifier)
            } else {
                candidates = try SystemStores.contacts.unifiedContacts(
                    matching: CNContact.predicateForContacts(withIdentifiers: [identifier]),
                    keysToFetch: contactKeysToFetch()
                )
            }
            #else
            candidates = try SystemStores.contacts.unifiedContacts(
                matching: CNContact.predicateForContacts(withIdentifiers: [identifier]),
                keysToFetch: contactKeysToFetch()
            )
            #endif
        } else {
            candidates = try allContacts()
        }

        let matches = candidates.filter { contact in
            if let identifier, !identifier.isEmpty, contact.identifier != identifier {
                return false
            }

            if let name, !name.isEmpty {
                let aliases = relaxedSearchAliases(for: name)
                let searchTexts = contactSearchTexts(contact)
                let matched = aliases.contains { alias in
                    searchTexts.contains { $0.localizedCaseInsensitiveContains(alias) }
                }
                if !matched {
                    return false
                }
            }

            if let phone, !phone.isEmpty,
               !contact.phoneNumbers.contains(where: {
                   phoneMatches($0.value.stringValue, query: phone)
               }) {
                return false
            }

            if let email, !email.isEmpty,
               !contact.emailAddresses.contains(where: {
                   String($0.value).localizedCaseInsensitiveContains(email)
               }) {
                return false
            }

            if let query, !query.isEmpty {
                let aliases = relaxedSearchAliases(for: query)
                let textMatch = aliases.contains { alias in
                    contactSearchTexts(contact).contains {
                        $0.localizedCaseInsensitiveContains(alias)
                    }
                }
                let phoneMatch = contact.phoneNumbers.contains {
                    phoneMatches($0.value.stringValue, query: query)
                }
                let emailMatch = contact.emailAddresses.contains {
                    String($0.value).localizedCaseInsensitiveContains(query)
                }
                if !(textMatch || phoneMatch || emailMatch) {
                    return false
                }
            }

            return true
        }

        return matches.sorted {
            formattedContactName($0).localizedCaseInsensitiveCompare(formattedContactName($1)) == .orderedAscending
        }
    }

    // 约定:
    // - 业务失败不抛出, 统一返回 CanonicalToolResult(success: false, ...)
    // - 系统失败才 throw, 由上层 ToolChain / Planner 的 catch 统一兜底
    static func upsertCanonical(_ args: [String: Any]) async throws -> CanonicalToolResult {
        guard let rawName = args["name"] as? String else {
            return contactsFailure(
                summary: tr("联系人叫什么名字?", "What is the contact's name?", "連絡先の名前は何ですか?"),
                detail: tr("缺少 name 参数", "Missing 'name' parameter", "name パラメータがありません"),
                errorCode: "NAME_MISSING"
            )
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return contactsFailure(
                summary: tr("联系人叫什么名字?", "What is the contact's name?", "連絡先の名前は何ですか?"),
                detail: tr("缺少 name 参数", "Missing 'name' parameter", "name パラメータがありません"),
                errorCode: "NAME_MISSING"
            )
        }

        let phone = (args["phone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let company = (args["company"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = (args["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = (args["notes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        #if !os(iOS)
        let result = MacContactsMock.upsert(name: name, phone: phone, company: company, email: email, notes: notes)
        let summary: String = {
            if result.action == "updated" {
                return tr("已更新联系人\u{201C}\(name)\u{201D}。", "Updated contact \u{201C}\(name)\u{201D}.", "連絡先\u{201C}\(name)\u{201D}を更新しました。")
            } else {
                return tr("已创建联系人\u{201C}\(name)\u{201D}。", "Created contact \u{201C}\(name)\u{201D}.", "連絡先\u{201C}\(name)\u{201D}を作成しました。")
            }
        }()
        let detail = successPayload(
            result: summary,
            extras: [
                "action": result.action,
                "name": result.entry.name,
                "phone": ContactsTools.displayPhoneNumber(result.entry.phone),
                "company": result.entry.company,
                "email": result.entry.email,
                "notes": result.entry.notes,
                "_macMock": true
            ]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #else
        guard try await ToolRegistry.shared.requestAccess(for: .contacts) else {
            return contactsFailure(
                summary: tr(
                    "请先在系统设置里允许通讯录权限。",
                    "Please grant Contacts access in System Settings first.",
                    "先にシステム設定で連絡先へのアクセスを許可してください。"
                ),
                detail: tr("未获得通讯录权限", "Contacts permission not granted", "連絡先へのアクセス権限がありません"),
                errorCode: "CONTACTS_PERMISSION_DENIED"
            )
        }

        let existingContact: CNContact?
        if let phone, !phone.isEmpty {
            existingContact = try findExistingContact(phone: phone)
        } else {
            existingContact = nil
        }

        let mutableContact: CNMutableContact
        let action: String
        if let existingContact {
            mutableContact = existingContact.mutableCopy() as! CNMutableContact
            action = "updated"
            applyUpdatedContactName(name, to: mutableContact, existing: existingContact)
        } else {
            mutableContact = CNMutableContact()
            action = "created"
            mutableContact.givenName = name
            mutableContact.familyName = ""
        }

        if let phone, !phone.isEmpty {
            if existingContact != nil {
                let alreadyHasPhone = mutableContact.phoneNumbers.contains {
                    phoneMatches($0.value.stringValue, query: phone)
                }
                if !alreadyHasPhone {
                    var updatedPhones = mutableContact.phoneNumbers
                    updatedPhones.append(
                        CNLabeledValue(
                            label: CNLabelPhoneNumberMobile,
                            value: CNPhoneNumber(stringValue: phone)
                        )
                    )
                    mutableContact.phoneNumbers = updatedPhones
                }
            } else {
                mutableContact.phoneNumbers = [
                    CNLabeledValue(
                        label: CNLabelPhoneNumberMobile,
                        value: CNPhoneNumber(stringValue: phone)
                    )
                ]
            }
        }
        if let company, !company.isEmpty {
            mutableContact.organizationName = company
        }
        if let email, !email.isEmpty {
            if existingContact != nil {
                let alreadyHasEmail = mutableContact.emailAddresses.contains {
                    String($0.value).trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(email) == .orderedSame
                }
                if !alreadyHasEmail {
                    var updatedEmails = mutableContact.emailAddresses
                    updatedEmails.append(CNLabeledValue(label: CNLabelWork, value: email as NSString))
                    mutableContact.emailAddresses = updatedEmails
                }
            } else {
                mutableContact.emailAddresses = [
                    CNLabeledValue(label: CNLabelWork, value: email as NSString)
                ]
            }
        }
        var notesOmitted = false
        if let notes, !notes.isEmpty {
            // iOS 13+ restricts writing CNContact.note unless the app holds Apple's special
            // com.apple.developer.contacts.notes entitlement; mutating it without the entitlement
            // fails CNSaveRequest with CNErrorCodeUnauthorized on real devices.
            if Self.supportsContactNotesEntitlement {
                mutableContact.note = notes
            } else {
                notesOmitted = true
            }
        }

        if let override = storeOverride {
            if existingContact != nil {
                try override.updateContact(mutableContact)
            } else {
                try override.addContact(mutableContact)
            }
        } else {
            let saveRequest = CNSaveRequest()
            if existingContact != nil {
                saveRequest.update(mutableContact)
            } else {
                saveRequest.add(mutableContact, toContainerWithIdentifier: nil)
            }
            try SystemStores.contacts.execute(saveRequest)
        }

        let summary: String = {
            let base: String
            if action == "updated" {
                base = tr("已更新联系人\u{201C}\(name)\u{201D}。", "Updated contact \u{201C}\(name)\u{201D}.", "連絡先\u{201C}\(name)\u{201D}を更新しました。")
            } else {
                base = tr("已创建联系人\u{201C}\(name)\u{201D}。", "Created contact \u{201C}\(name)\u{201D}.", "連絡先\u{201C}\(name)\u{201D}を作成しました。")
            }
            guard notesOmitted else { return base }
            return base + tr(
                "（iOS 限制第三方应用写入联系人备注，已保存其余信息。）",
                " (iOS restricts third-party apps from writing contact notes; all other fields were saved.)",
                "（iOS の制限により連絡先メモは保存できませんが、その他の項目は保存しました。）"
            )
        }()
        var extras: [String: Any] = [
            "action": action,
            "name": name,
            "phone": phone.map(ContactsTools.displayPhoneNumber) ?? "",
            "company": company ?? "",
            "email": email ?? "",
            "notes": notesOmitted ? "" : (notes ?? "")
        ]
        if notesOmitted {
            extras["notes_omitted"] = true
        }
        let detail = successPayload(
            result: summary,
            extras: extras
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #endif
    }

    #if os(iOS)
    /// 更新已有联系人姓名时保留未变更的姓氏拆分，避免按手机号补充字段时清空原有 familyName。
    static func applyUpdatedContactName(
        _ newName: String,
        to mutableContact: CNMutableContact,
        existing: CNContact
    ) {
        let family = existing.familyName.trimmingCharacters(in: .whitespacesAndNewlines)
        let middle = existing.middleName.trimmingCharacters(in: .whitespacesAndNewlines)
        let given = existing.givenName.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [family, middle, given].filter { !$0.isEmpty }
        let westernParts = [given, middle, family].filter { !$0.isEmpty }
        let candidateFullNames = Set([
            formattedContactName(existing),
            parts.joined(),
            parts.joined(separator: " "),
            westernParts.joined(separator: " ")
        ].filter { !$0.isEmpty })

        if candidateFullNames.contains(where: { $0.caseInsensitiveCompare(newName) == .orderedSame }) {
            return
        }

        if !family.isEmpty, newName.hasPrefix(family) {
            let remainder = String(newName.dropFirst(family.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty {
                mutableContact.familyName = family
                mutableContact.middleName = ""
                mutableContact.givenName = remainder
                return
            }
        }

        mutableContact.givenName = newName
        mutableContact.middleName = ""
        mutableContact.familyName = ""
    }
    #endif

    private static func searchCanonical(_ args: [String: Any]) async throws -> CanonicalToolResult {
        let identifier = (args["identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = (args["phone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = (args["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard identifier?.isEmpty == false
            || name?.isEmpty == false
            || phone?.isEmpty == false
            || email?.isEmpty == false
            || query?.isEmpty == false else {
            return contactsFailure(
                summary: tr(
                    "您想查谁呢? 请提供姓名、电话、邮箱或关键词。",
                    "Who are you looking for? Please provide a name, phone, email, or keyword.",
                    "どなたをお探しですか? 名前、電話番号、メールアドレス、またはキーワードを指定してください。"
                ),
                detail: tr(
                    "请至少提供 query、name、phone、email 或 identifier 其中一个参数",
                    "Please supply at least one of query, name, phone, email, or identifier",
                    "query、name、phone、email、identifier のうち少なくとも 1 つのパラメータを指定してください"
                ),
                errorCode: "CONTACTS_QUERY_MISSING"
            )
        }

        #if !os(iOS)
        let matches = Array(MacContactsMock.search(
            identifier: identifier,
            name: name,
            phone: phone,
            email: email,
            query: query
        ).prefix(5))
        let items = matches.map(MacContactsMock.summaryDict)
        if matches.isEmpty {
            let summary = tr("未找到匹配的联系人。", "No matching contact was found.", "一致する連絡先が見つかりませんでした。")
            let detail = successPayload(
                result: summary,
                extras: ["count": 0, "items": items, "_macMock": true]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)
        }
        let lines = matches.map(MacContactsMock.summaryText)
        let summary = tr(
            "找到 \(matches.count) 个联系人：\(lines.joined(separator: "；"))。",
            "Found \(matches.count) contact\(matches.count == 1 ? "" : "s"): \(lines.joined(separator: "; ")).",
            "\(matches.count) 件の連絡先が見つかりました：\(lines.joined(separator: "、"))。"
        )
        let detail = successPayload(
            result: summary,
            extras: ["count": matches.count, "items": items, "_macMock": true]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #else
        guard try await ToolRegistry.shared.requestAccess(for: .contacts) else {
            return contactsFailure(
                summary: tr(
                    "请先在系统设置里允许通讯录权限。",
                    "Please grant Contacts access in System Settings first.",
                    "先にシステム設定で連絡先へのアクセスを許可してください。"
                ),
                detail: tr("未获得通讯录权限", "Contacts permission not granted", "連絡先へのアクセス権限がありません"),
                errorCode: "CONTACTS_PERMISSION_DENIED"
            )
        }

        let matches = Array(try searchContacts(
            identifier: identifier,
            name: name,
            phone: phone,
            email: email,
            query: query
        ).prefix(5))
        let items = matches.map(contactSummaryDictionary)
        if matches.isEmpty {
            let summary = tr("未找到匹配的联系人。", "No matching contact was found.", "一致する連絡先が見つかりませんでした。")
            let detail = successPayload(
                result: summary,
                extras: ["count": 0, "items": items]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)
        }

        let lines = matches.map(contactSummaryText)
        let summary = tr(
            "找到 \(matches.count) 个联系人：\(lines.joined(separator: "；"))。",
            "Found \(matches.count) contact\(matches.count == 1 ? "" : "s"): \(lines.joined(separator: "; ")).",
            "\(matches.count) 件の連絡先が見つかりました：\(lines.joined(separator: "、"))。"
        )
        let detail = successPayload(
            result: summary,
            extras: ["count": matches.count, "items": items]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #endif
    }

    private static func deleteCanonical(_ args: [String: Any]) async throws -> CanonicalToolResult {
        let identifier = (args["identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = (args["phone"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = (args["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName?.trimmingCharacters(in: CharacterSet(charactersIn: "，。,？！!? "))
        guard identifier?.isEmpty == false
            || name?.isEmpty == false
            || phone?.isEmpty == false
            || email?.isEmpty == false
            || query?.isEmpty == false else {
            return contactsFailure(
                summary: tr(
                    "您想删谁呢? 请提供姓名、电话、邮箱或关键词。",
                    "Who do you want to delete? Please provide a name, phone, email, or keyword.",
                    "どなたを削除しますか? 名前、電話番号、メールアドレス、またはキーワードを指定してください。"
                ),
                detail: tr(
                    "请至少提供 query、name、phone、email 或 identifier 其中一个参数",
                    "Please supply at least one of query, name, phone, email, or identifier",
                    "query、name、phone、email、identifier のうち少なくとも 1 つのパラメータを指定してください"
                ),
                errorCode: "CONTACTS_QUERY_MISSING"
            )
        }

        #if !os(iOS)
        let matches = MacContactsMock.search(identifier: identifier, name: name, phone: phone, email: email, query: query)
        if matches.isEmpty {
            let summary = tr("未找到匹配的联系人。", "No matching contact was found.", "一致する連絡先が見つかりませんでした。")
            let detail = successPayload(
                result: summary,
                extras: ["count": 0, "deletedCount": "0", "_macMock": true]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)
        }
        if matches.count > 1 {
            let previews = matches.prefix(5).map(MacContactsMock.summaryText).joined(separator: "；")
            return contactsFailure(
                summary: tr(
                    "匹配到多个联系人，请提供更具体的信息，例如电话、邮箱或联系人标识。",
                    "Multiple contacts matched. Please narrow the query with a phone number, email address, or contact identifier.",
                    "複数の連絡先が一致しました。電話番号、メールアドレス、または連絡先識別子で絞り込んでください。"
                ),
                detail: tr(
                    "匹配到多个联系人，破坏性操作不会批量删除，请提供电话、邮箱或 identifier 消歧：\(previews)",
                    "Multiple contacts matched. Destructive operations will not delete in bulk; provide a phone, email, or identifier to disambiguate: \(previews)",
                    "複数の連絡先が一致しました。破壊的操作では一括削除しません。電話番号、メールアドレス、または identifier で絞り込んでください：\(previews)"
                ),
                errorCode: "CONTACTS_AMBIGUOUS_MATCH"
            )
        }

        let contact = matches[0]
        MacContactsMock.delete([contact])
        let summary = tr(
            "已删除联系人\u{201C}\(contact.name)\u{201D}。",
            "Deleted contact \u{201C}\(contact.name)\u{201D}.",
            "連絡先\u{201C}\(contact.name)\u{201D}を削除しました。"
        )
        let detail = successPayload(
            result: summary,
            extras: [
                "identifier": contact.identifier,
                "name": contact.name,
                "phone": ContactsTools.displayPhoneNumber(contact.phone),
                "email": contact.email,
                "deletedCount": "1",
                "_macMock": true
            ]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #else
        guard try await ToolRegistry.shared.requestAccess(for: .contacts) else {
            return contactsFailure(
                summary: tr(
                    "请先在系统设置里允许通讯录权限。",
                    "Please grant Contacts access in System Settings first.",
                    "先にシステム設定で連絡先へのアクセスを許可してください。"
                ),
                detail: tr("未获得通讯录权限", "Contacts permission not granted", "連絡先へのアクセス権限がありません"),
                errorCode: "CONTACTS_PERMISSION_DENIED"
            )
        }

        let matches = try searchContacts(
            identifier: identifier,
            name: name,
            phone: phone,
            email: email,
            query: query
        )

        if matches.isEmpty {
            let summary = tr("未找到匹配的联系人。", "No matching contact was found.", "一致する連絡先が見つかりませんでした。")
            let detail = successPayload(
                result: summary,
                extras: ["count": 0, "deletedCount": "0"]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)
        }

        if matches.count > 1 {
            let previews = matches.prefix(5).map(contactSummaryText).joined(separator: "；")
            return contactsFailure(
                summary: tr(
                    "匹配到多个联系人，请提供更具体的信息，例如电话、邮箱或联系人标识。",
                    "Multiple contacts matched. Please narrow the query with a phone number, email address, or contact identifier.",
                    "複数の連絡先が一致しました。電話番号、メールアドレス、または連絡先識別子で絞り込んでください。"
                ),
                detail: tr(
                    "匹配到多个联系人，破坏性操作不会批量删除，请提供电话、邮箱或 identifier 消歧：\(previews)",
                    "Multiple contacts matched. Destructive operations will not delete in bulk; provide a phone, email, or identifier to disambiguate: \(previews)",
                    "複数の連絡先が一致しました。破壊的操作では一括削除しません。電話番号、メールアドレス、または identifier で絞り込んでください：\(previews)"
                ),
                errorCode: "CONTACTS_AMBIGUOUS_MATCH"
            )
        }

        let contact = matches[0]
        if let override = storeOverride {
            try override.deleteContact(contact)
        } else {
            let saveRequest = CNSaveRequest()
            let mutableContact = contact.mutableCopy() as! CNMutableContact
            saveRequest.delete(mutableContact)
            try SystemStores.contacts.execute(saveRequest)
        }

        let contactName = formattedContactName(contact)
        let summary = tr(
            "已删除联系人\u{201C}\(contactName)\u{201D}。",
            "Deleted contact \u{201C}\(contactName)\u{201D}.",
            "連絡先\u{201C}\(contactName)\u{201D}を削除しました。"
        )
        let detail = successPayload(
            result: summary,
            extras: [
                "identifier": contact.identifier,
                "name": contactName,
                "phone": primaryPhone(contact) ?? "",
                "email": primaryEmail(contact) ?? "",
                "deletedCount": "1"
            ]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #endif
    }

    static func contactsFailure(
        summary: String,
        detail: String,
        errorCode: String
    ) -> CanonicalToolResult {
        CanonicalToolResult(
            success: false,
            summary: summary,
            detail: failurePayload(error: detail, extras: ["error_code": errorCode]),
            errorCode: errorCode
        )
    }
}

#if !os(iOS)
// Mac CLI 上 CNContactStore 因 TCC 不可用. 上层 SKILL flow 仍真跑, 系统副作用层
// (CNSaveRequest.execute / CNContactStore.unifiedContacts) 走这个内存 mock —
// 跨工具状态保留 (upsert 写入, 后续 search/delete 能找到), harness scenario 端到端
// 行为跟 iOS 真机一致. 真实写入 Contacts.app 由 iOS 真机测兜底.
enum MacContactsMock {
    struct Entry {
        var identifier: String
        var name: String
        var phone: String
        var company: String
        var email: String
        var notes: String
    }
    static var entries: [Entry] = []

    static func upsert(name: String, phone: String?, company: String?, email: String?, notes: String?) -> (action: String, entry: Entry) {
        // phone 匹配 → 视为更新; 否则新建
        if let phone, !phone.isEmpty,
           let idx = entries.firstIndex(where: { ContactsTools.phoneMatches($0.phone, query: phone) }) {
            entries[idx].name = name
            if let company { entries[idx].company = company }
            if let email   { entries[idx].email   = email   }
            if let notes   { entries[idx].notes   = notes   }
            return ("updated", entries[idx])
        }
        let entry = Entry(
            identifier: "mock-mac-\(UUID().uuidString)",
            name: name,
            phone: phone ?? "",
            company: company ?? "",
            email: email ?? "",
            notes: notes ?? ""
        )
        entries.append(entry)
        return ("created", entry)
    }

    static func search(identifier: String?, name: String?, phone: String?, email: String?, query: String?) -> [Entry] {
        entries.filter { e in
            if let identifier, !identifier.isEmpty, e.identifier != identifier { return false }
            if let phone, !phone.isEmpty, !ContactsTools.phoneMatches(e.phone, query: phone) { return false }
            if let email, !email.isEmpty, e.email != email { return false }
            if let name, !name.isEmpty, !e.name.contains(name) { return false }
            if let query, !query.isEmpty,
               !(e.name.contains(query) || ContactsTools.phoneMatches(e.phone, query: query) || e.company.contains(query)) {
                return false
            }
            return true
        }
    }

    static func delete(_ targets: [Entry]) {
        let ids = Set(targets.map(\.identifier))
        entries.removeAll { ids.contains($0.identifier) }
    }

    static func summaryDict(_ e: Entry) -> [String: String] {
        [
            "identifier": e.identifier,
            "name": e.name,
            "phone": ContactsTools.displayPhoneNumber(e.phone),
            "company": e.company,
            "email": e.email
        ]
    }
    static func summaryText(_ e: Entry) -> String {
        var parts = [e.name]
        if !e.phone.isEmpty { parts.append(ContactsTools.displayPhoneNumber(e.phone)) }
        if !e.company.isEmpty { parts.append(e.company) }
        return parts.joined(separator: " ")
    }
}
#endif
