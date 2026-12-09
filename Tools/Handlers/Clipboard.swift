import Foundation
import PhoneClawCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - 剪贴板快照模型

enum ClipboardSnapshot: Equatable, Sendable {
    case empty
    case image(itemCount: Int)
    case url(preview: String, truncated: Bool)
    case text(preview: String, truncated: Bool)
    case unsupported(itemCount: Int)
}

// MARK: - 平台剪贴板原语

private enum SystemPasteboard {
    static func readSnapshot(maxPreviewChars: Int = 500) async -> ClipboardSnapshot {
        if let override = ClipboardTools.readSnapshotOverride {
            return await override(maxPreviewChars)
        }
        #if canImport(UIKit)
        return await MainActor.run { () -> ClipboardSnapshot in
            let pasteboard = UIPasteboard.general
            if pasteboard.numberOfItems == 0 {
                return .empty
            }
            if pasteboard.hasImages {
                return .image(itemCount: pasteboard.numberOfItems)
            }
            if pasteboard.hasURLs,
               let urlText = pasteboard.url?.absoluteString,
               let preview = ClipboardTools.textPreview(from: urlText, maxCharacters: maxPreviewChars) {
                return .url(preview: preview.preview, truncated: preview.truncated)
            }
            if pasteboard.hasStrings,
               let raw = pasteboard.string,
               let preview = ClipboardTools.textPreview(from: raw, maxCharacters: maxPreviewChars) {
                return .text(preview: preview.preview, truncated: preview.truncated)
            }
            return .unsupported(itemCount: pasteboard.numberOfItems)
        }
        #elseif canImport(AppKit)
        return await MainActor.run { () -> ClipboardSnapshot in
            let pb = NSPasteboard.general
            let types = pb.types ?? []
            if types.isEmpty {
                return .empty
            }
            if types.contains(.tiff) || types.contains(.png) {
                return .image(itemCount: pb.pasteboardItems?.count ?? 1)
            }
            if types.contains(.URL),
               let urlString = pb.string(forType: .URL),
               let preview = ClipboardTools.textPreview(from: urlString, maxCharacters: maxPreviewChars) {
                return .url(preview: preview.preview, truncated: preview.truncated)
            }
            if let raw = pb.string(forType: .string),
               let preview = ClipboardTools.textPreview(from: raw, maxCharacters: maxPreviewChars) {
                return .text(preview: preview.preview, truncated: preview.truncated)
            }
            return .unsupported(itemCount: pb.pasteboardItems?.count ?? 1)
        }
        #else
        return .empty
        #endif
    }

    static func writeString(_ text: String) async {
        if let override = ClipboardTools.writeStringOverride {
            await override(text)
            return
        }
        #if canImport(UIKit)
        await MainActor.run {
            UIPasteboard.general.string = text
        }
        #elseif canImport(AppKit)
        await MainActor.run {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        #endif
    }
}

// MARK: - 剪贴板工具注册与响应格式化

enum ClipboardTools {
    private static let overrideLock = NSLock()
    private static var _readSnapshotOverride: (@Sendable (Int) async -> ClipboardSnapshot)?
    private static var _writeStringOverride: (@Sendable (String) async -> Void)?

    static var readSnapshotOverride: (@Sendable (Int) async -> ClipboardSnapshot)? {
        get { overrideLock.withLock { _readSnapshotOverride } }
        set { overrideLock.withLock { _readSnapshotOverride = newValue } }
    }

    static var writeStringOverride: (@Sendable (String) async -> Void)? {
        get { overrideLock.withLock { _writeStringOverride } }
        set { overrideLock.withLock { _writeStringOverride = newValue } }
    }

    private static let clipboardContract = PhoneGroundToolContract(
        evidenceTypes: [.clipboard],
        answerContract: .none,
        freshness: .userScopedData
    )

    static func register(into registry: ToolRegistry) {
        #if canImport(UIKit) || canImport(AppKit)
        let readTool = RegisteredTool(
            name: "clipboard-read",
            description: tr("读取剪贴板当前内容", "Read the current clipboard contents", "クリップボードの現在の内容を読み取る"),
            parameters: tr("无", "None", "なし"),
            phoneGroundContract: clipboardContract,
            isParameterless: true,
            skipFollowUp: true,
            execute: { _ in
                let snapshot = await SystemPasteboard.readSnapshot(maxPreviewChars: 500)
                return canonicalReadResult(from: snapshot).detail
            },
            executeCanonical: { _ in
                let snapshot = await SystemPasteboard.readSnapshot(maxPreviewChars: 500)
                return canonicalReadResult(from: snapshot)
            }
        )
        registry.register(readTool)

        let writeTool = RegisteredTool(
            name: "clipboard-write",
            description: tr("将文本写入剪贴板", "Write text to the clipboard", "テキストをクリップボードに書き込む"),
            parameters: tr("text: 要复制的文本内容", "text: The text content to copy", "text: コピーするテキスト内容"),
            phoneGroundContract: clipboardContract,
            requiredParameters: ["text"],
            skipFollowUp: true,
            execute: { args in
                guard let text = args["text"] as? String else {
                    return failurePayload(error: tr("缺少 text 参数", "Missing text parameter", "text パラメータがありません"))
                }
                await SystemPasteboard.writeString(text)
                return canonicalWriteResult(text: text).detail
            },
            executeCanonical: { args in
                guard let text = args["text"] as? String else {
                    return canonicalToolResult(
                        toolName: "clipboard-write",
                        toolResult: failurePayload(error: tr("缺少 text 参数", "Missing text parameter", "text パラメータがありません"))
                    )
                }
                await SystemPasteboard.writeString(text)
                return canonicalWriteResult(text: text)
            }
        )
        registry.register(writeTool)
        #endif
    }

    // MARK: - 内部辅助方法

    static func textPreview(
        from text: String,
        maxCharacters: Int = 500
    ) -> (preview: String, truncated: Bool)? {
        guard maxCharacters > 0 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let endIndex = trimmed.index(
            trimmed.startIndex,
            offsetBy: maxCharacters,
            limitedBy: trimmed.endIndex
        ) ?? trimmed.endIndex

        return (
            preview: String(trimmed[..<endIndex]),
            truncated: endIndex < trimmed.endIndex
        )
    }

    static func canonicalReadResult(from snapshot: ClipboardSnapshot) -> CanonicalToolResult {
        switch snapshot {
        case let .text(preview, truncated):
            let suffix = truncated
                ? tr("（内容较长，已截断显示）", " (content is long; truncated)", "（内容が長いため省略表示）")
                : ""
            let summary = tr(
                "剪贴板里是：\(preview)\(suffix)",
                "Clipboard: \(preview)\(suffix)",
                "クリップボードの内容：\(preview)\(suffix)"
            )
            let detail = successPayload(
                result: summary,
                extras: [
                    "type": "text",
                    "content": preview,
                    "truncated": truncated
                ]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)

        case let .url(preview, truncated):
            let suffix = truncated
                ? tr("（内容较长，已截断显示）", " (content is long; truncated)", "（内容が長いため省略表示）")
                : ""
            let summary = tr(
                "剪贴板里是这个链接：\(preview)\(suffix)",
                "Clipboard URL: \(preview)\(suffix)",
                "クリップボードのリンク：\(preview)\(suffix)"
            )
            let detail = successPayload(
                result: summary,
                extras: [
                    "type": "url",
                    "content": preview,
                    "truncated": truncated
                ]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)

        case let .image(itemCount):
            let summary = tr(
                "剪贴板里是一张图片，暂时不能直接读取图片内容。",
                "The clipboard contains an image, which cannot be read directly yet.",
                "クリップボードには画像が入っており、まだ直接読み取ることはできません。"
            )
            let detail = successPayload(
                result: summary,
                extras: [
                    "type": "image",
                    "item_count": itemCount
                ]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)

        case let .unsupported(itemCount):
            let summary = tr(
                "剪贴板里有 \(itemCount) 项非文本内容，暂时不能直接读取。",
                "The clipboard contains \(itemCount) non-text item(s), which cannot be read directly yet.",
                "クリップボードに \(itemCount) 件の非テキスト項目があり、まだ直接読み取ることはできません。"
            )
            let detail = successPayload(
                result: summary,
                extras: [
                    "type": "unsupported",
                    "item_count": itemCount
                ]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)

        case .empty:
            let summary = tr("剪贴板当前为空。", "The clipboard is currently empty.", "クリップボードは現在空です。")
            let detail = successPayload(
                result: summary,
                extras: ["type": "empty"]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)
        }
    }

    static func canonicalWriteResult(text: String) -> CanonicalToolResult {
        let summary = tr(
            "已复制到剪贴板。",
            "Copied to the clipboard.",
            "クリップボードにコピーしました。"
        )
        let detail = successPayload(
            result: summary,
            extras: ["copied_length": text.count]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
    }
}
