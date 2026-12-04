import Foundation
import PhoneClawCore

struct PhoneGroundPayloadValidation {
    let issues: [String]

    var isValid: Bool {
        issues.isEmpty
    }
}

struct PhoneGroundPayloadNormalization {
    let detail: String
    let recoveredIssues: [String]
    let remainingIssues: [String]
}

protocol ToolResultCanonicalizer {
    func canonicalize(toolName: String, toolResult: String) -> CanonicalToolResult
}

struct LegacyToolCanonicalizer: ToolResultCanonicalizer {
    func canonicalize(toolName: String, toolResult: String) -> CanonicalToolResult {
        canonicalToolResult(toolName: toolName, toolResult: toolResult)
    }
}


extension AgentEngine {

    func parsedToolPayload(from toolResult: String) -> [String: Any]? {
        guard let data = toolResult.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return payload
    }


    func finalizeExecutedToolResultDetail(
        _ detail: String,
        toolName: String,
        arguments: [String: Any]
    ) -> String {
        let normalized = normalizePhoneGroundPayloadIfNeeded(toolName: toolName, detail: detail)
        return annotateToolResultDetailWithRequest(
            normalized,
            toolName: toolName,
            arguments: arguments
        )
    }

    func toolResultSummaryForModel(
        toolName: String,
        toolResult: String
    ) -> String {
        toolResultCanonicalizer
            .canonicalize(toolName: toolName, toolResult: toolResult)
            .summary
    }


    func normalizePhoneGroundPayloadIfNeeded(toolName: String, detail: String) -> String {
        normalizePhoneGroundPayload(toolName: toolName, detail: detail).detail
    }

    func normalizePhoneGroundPayload(
        toolName: String,
        detail: String
    ) -> PhoneGroundPayloadNormalization {
        guard let contract = toolRegistry.phoneGroundContract(for: toolName),
              contract.answerContract != .none else {
            return PhoneGroundPayloadNormalization(detail: detail, recoveredIssues: [], remainingIssues: [])
        }

        guard let payload = phoneGroundPayloadDictionary(from: detail) else {
            let issues = ["payload is not JSON"]
            log("[PhoneGround] contract issues tool=\(toolName) issues=\(issues.joined(separator: "; "))")
            return PhoneGroundPayloadNormalization(detail: detail, recoveredIssues: [], remainingIssues: issues)
        }

        let originalValidation = validatePhoneGroundPayload(toolName: toolName, contract: contract, payload: payload)
        var normalizedPayload = payload
        var recoveredIssues: [String] = []

        if normalizedPayload["phone_ground"] as? [String: Any] == nil {
            normalizedPayload["phone_ground"] = synthesizedPhoneGroundMetadata(for: contract, payload: payload)
            recoveredIssues.append("missing phone_ground metadata")
        }

        if var evidencePack = normalizedPayload["evidence_pack"] as? [String: Any],
           evidencePack["phone_ground"] as? [String: Any] == nil {
            evidencePack["phone_ground"] = synthesizedPhoneGroundMetadata(for: contract, payload: payload)
            normalizedPayload["evidence_pack"] = evidencePack
        }

        if contract.answerContract == .groundedDataSummary,
           (normalizedPayload["success"] as? Bool) == true,
           normalizedPayload["evidence_pack"] as? [String: Any] == nil,
           let evidencePack = synthesizedDataEvidencePack(for: contract, payload: normalizedPayload) {
            normalizedPayload["evidence_pack"] = evidencePack
            recoveredIssues.append("groundedDataSummary missing evidence_pack")
        }

        let normalizedDetail = jsonString(normalizedPayload)
        let normalizedValidation = validatePhoneGroundPayload(
            toolName: toolName,
            contract: contract,
            detail: normalizedDetail
        )

        if !recoveredIssues.isEmpty, normalizedValidation.isValid {
            log("[PhoneGround] recovered tool=\(toolName) issues=\(recoveredIssues.joined(separator: "; "))")
            return PhoneGroundPayloadNormalization(
                detail: normalizedDetail,
                recoveredIssues: recoveredIssues,
                remainingIssues: []
            )
        }

        guard normalizedValidation.isValid else {
            let issues = normalizedValidation.issues
            log("[PhoneGround] contract issues tool=\(toolName) issues=\(issues.joined(separator: "; "))")
            normalizedPayload["phone_ground_validation"] = [
                "status": "invalid",
                "issues": issues,
                "recovered_issues": recoveredIssues
            ]
            return PhoneGroundPayloadNormalization(
                detail: jsonString(normalizedPayload),
                recoveredIssues: recoveredIssues,
                remainingIssues: issues
            )
        }

        return PhoneGroundPayloadNormalization(
            detail: originalValidation.isValid ? detail : normalizedDetail,
            recoveredIssues: recoveredIssues,
            remainingIssues: []
        )
    }

    func validatePhoneGroundPayload(
        toolName: String,
        contract: PhoneGroundToolContract,
        detail: String
    ) -> PhoneGroundPayloadValidation {
        guard let payload = phoneGroundPayloadDictionary(from: detail) else {
            return PhoneGroundPayloadValidation(issues: ["payload is not JSON"])
        }

        return validatePhoneGroundPayload(toolName: toolName, contract: contract, payload: payload)
    }

    func validatePhoneGroundPayload(
        toolName: String,
        contract: PhoneGroundToolContract,
        payload: [String: Any]
    ) -> PhoneGroundPayloadValidation {
        var issues: [String] = []
        let topMetadata = payload["phone_ground"] as? [String: Any]
        let evidencePack = payload["evidence_pack"] as? [String: Any]
        let evidenceMetadata = evidencePack?["phone_ground"] as? [String: Any]
        let metadata = topMetadata ?? evidenceMetadata

        guard let metadata else {
            return PhoneGroundPayloadValidation(issues: ["missing phone_ground metadata"])
        }

        let allowedEvidenceTypes = Set(contract.evidenceTypes.map(\.rawValue))
        let evidenceType = metadata["evidence_type"] as? String
        if evidenceType.map({ allowedEvidenceTypes.contains($0) }) != true {
            issues.append("evidence_type expected \(allowedEvidenceTypes.sorted()), got \(evidenceType ?? "nil")")
        }

        let answerContract = metadata["answer_contract"] as? String
        if answerContract != contract.answerContract.rawValue {
            issues.append("answer_contract expected \(contract.answerContract.rawValue), got \(answerContract ?? "nil")")
        }

        if contract.freshness != .unspecified,
           let freshness = metadata["freshness"] as? String,
           freshness != contract.freshness.rawValue {
            issues.append("freshness expected \(contract.freshness.rawValue), got \(freshness)")
        }

        if let success = payload["success"] as? Bool, success {
            switch contract.answerContract {
            case .groundedSources:
                if sourceURLs(fromToolResultDetail: jsonString(payload)).isEmpty {
                    issues.append("groundedSources payload has no source URL")
                }
            case .groundedDataSummary:
                guard let evidencePack else {
                    issues.append("groundedDataSummary missing evidence_pack")
                    break
                }
                let sourceType = evidencePack["source_type"] as? String
                if sourceType.map({ allowedEvidenceTypes.contains($0) }) != true {
                    issues.append("evidence_pack source_type expected \(allowedEvidenceTypes.sorted()), got \(sourceType ?? "nil")")
                }
                let sufficiency = evidencePack["sufficiency"] as? String
                if sufficiency == nil {
                    issues.append("evidence_pack missing sufficiency")
                }
                let items = evidencePack["items"] as? [[String: Any]] ?? []
                let itemCount = evidencePack["item_count"] as? Int ?? items.count
                if itemCount > 0 && items.isEmpty {
                    issues.append("evidence_pack item_count > 0 but items empty")
                }
            case .none:
                break
            }
        }

        return PhoneGroundPayloadValidation(issues: issues)
    }

    func phoneGroundPayloadDictionary(from detail: String) -> [String: Any]? {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return payload
    }

    func synthesizedPhoneGroundMetadata(
        for contract: PhoneGroundToolContract,
        payload: [String: Any]
    ) -> [String: Any] {
        let evidenceType = contract.evidenceTypes.first?.rawValue ?? PhoneGroundEvidenceType.system.rawValue
        let status = payload["status"] as? String
            ?? ((payload["success"] as? Bool) == false ? "failed" : "succeeded")
        return [
            "version": "phoneground_v0",
            "evidence_type": evidenceType,
            "answer_contract": contract.answerContract.rawValue,
            "freshness": contract.freshness.rawValue,
            "privacy": phoneGroundPrivacy(for: contract),
            "status": status,
            "generated_by": "phoneground_normalizer"
        ]
    }

    func phoneGroundPrivacy(for contract: PhoneGroundToolContract) -> String {
        if contract.evidenceTypes.contains(.web) {
            return "public_web"
        }
        if contract.evidenceTypes.contains(.health) {
            return "device_local"
        }
        return "local_or_user_scoped"
    }

    func synthesizedDataEvidencePack(
        for contract: PhoneGroundToolContract,
        payload: [String: Any]
    ) -> [String: Any]? {
        let content = [
            payload["result"] as? String,
            payload["summary"] as? String,
            payload["message"] as? String,
            payload["error"] as? String
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""

        guard !content.isEmpty else { return nil }

        let evidenceType = contract.evidenceTypes.first ?? .system
        let status = payload["status"] as? String
            ?? ((payload["success"] as? Bool) == false ? "failed" : "succeeded")
        return [
            "version": "phoneground_data_v0",
            "source_type": evidenceType.rawValue,
            "sufficiency": status,
            "generated_at": ISO8601DateFormatter().string(from: Date()),
            "item_count": 1,
            "items": [
                [
                    "id": "normalized_summary",
                    "type": evidenceType.rawValue,
                    "title": tr("工具结果摘要", "Tool result summary", "ツール結果の要約"),
                    "content": content,
                    "confidence": "normalized_tool_result"
                ] as [String: Any]
            ],
            "phone_ground": synthesizedPhoneGroundMetadata(for: contract, payload: payload)
        ]
    }
}
