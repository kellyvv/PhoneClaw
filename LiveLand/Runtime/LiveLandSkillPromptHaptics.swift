import Foundation
import UIKit

@MainActor
final class LiveLandSkillPromptHaptics {
    private static let supportedPhases: Set<String> = [
        "searching",
        "executing",
        "processing",
        "summarizing",
        "skill",
        "result"
    ]

    private static let supportedDetails: Set<String> = [
        // 中文
        "正在查询",
        "正在执行",
        "正在处理",
        "正在整理",
        "正在整理结果",
        "结果展示",
        // English
        "Searching",
        "Running",
        "Executing",
        "Processing",
        "Summarizing",
        "Summarizing results",
        "Result",
        // 日本語
        "検索中",
        "実行中",
        "処理中",
        "整理中",
        "結果を整理中",
        "結果表示",
        "結果"
    ]

    private static let supportedDetailPrefixes: [String] = [
        // 中文动态执行文案（如 "正在读取健康数据"、"正在处理日历"、"正在执行..."）
        "正在查询",
        "正在执行",
        "正在处理",
        "正在读取",
        "正在整理",
        // English dynamic execution details
        "Searching ",
        "Running ",
        "Executing ",
        "Processing ",
        "Reading ",
        "Updating ",
        "Checking ",
        "Summarizing ",
        // 日本語動的実行メッセージ
        "ウェブを検索中",
        "ヘルスデータを読み取り中",
        "カレンダーを処理中",
        "連絡先を処理中",
        "リマインダーを処理中",
        "クリップボードを処理中",
        "ファイルを処理中",
        "システムデータを処理中",
        "コンテンツを処理中"
    ]

    private static let supportedDetailSuffixesJA: [String] = [
        "を検索中",
        "を実行中",
        "を処理中",
        "を読み取り中",
        "を整理中"
    ]

    private let impactFeedback = UIImpactFeedbackGenerator(style: .rigid)

    func prepare() {
        impactFeedback.prepare()
    }

    func play(for detail: String, phase: String? = nil) {
        guard Self.shouldPlay(for: detail, phase: phase) else { return }
        impactFeedback.impactOccurred(intensity: 1.0)
        impactFeedback.prepare()
    }

    private static func shouldPlay(for detail: String, phase: String?) -> Bool {
        if let phase, supportedPhases.contains(phase) {
            return true
        }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if supportedDetails.contains(trimmed) {
            return true
        }
        if supportedDetailPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        if supportedDetailSuffixesJA.contains(where: { trimmed.hasSuffix($0) }) {
            return true
        }
        return false
    }
}
