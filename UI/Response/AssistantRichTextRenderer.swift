import SwiftUI
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 流式 Markdown 与 UIKit 富文本渲染

/// 轻量助手文本渲染器。
/// 将纯文本 / 列表 / 代码块映射为更克制的局部排版节奏。
struct StreamingMarkdownView: View {
    let renderID: UUID
    let content: String
    let isStreaming: Bool

    var body: some View {
        #if canImport(UIKit)
        if Self.needsUIKitLinkTextView(content) {
            SelectableAssistantTextView(renderID: renderID, content: content, useCache: !isStreaming)
                .frame(maxWidth: assistantTextMaxWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .animation(nil, value: content)
        } else {
            AssistantAttributedLabel(renderID: renderID, content: content, useCache: !isStreaming)
                .frame(maxWidth: assistantTextMaxWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .animation(nil, value: content)
        }
        #else
        AssistantTextStack(renderID: renderID, content: content, useCache: !isStreaming)
            .equatable()
            .frame(maxWidth: assistantTextMaxWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .animation(nil, value: content)
        #endif
    }

    private var assistantTextMaxWidth: CGFloat {
        #if os(macOS)
        return 620
        #else
        let availableWidth = UIScale.screenWidth - Theme.chatPadH * 2
        return max(280, availableWidth)
        #endif
    }

    static func needsUIKitLinkTextView(_ content: String) -> Bool {
        content.range(of: "http://", options: [.caseInsensitive]) != nil
            || content.range(of: "https://", options: [.caseInsensitive]) != nil
            || content.range(of: "www.", options: [.caseInsensitive]) != nil
    }
}

private struct AssistantTextStack: View, Equatable {
    let renderID: UUID
    let content: String
    let useCache: Bool

    static func == (lhs: AssistantTextStack, rhs: AssistantTextStack) -> Bool {
        lhs.renderID == rhs.renderID && lhs.content == rhs.content && lhs.useCache == rhs.useCache
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(blocks) { block in
                switch block.kind {
                case .heading(let text, let level):
                    Text(text)
                        .font(.system(size: level == 1 ? 17 : 15.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.assistantText.opacity(0.94))
                        .lineSpacing(7)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, block.id == 0 ? 0 : 10)

                case .paragraph(let text, let isLead):
                    Text(text)
                        .font(.system(size: isLead ? 14 : 14.5, weight: .regular, design: .rounded))
                        .foregroundStyle(Theme.assistantText.opacity(isLead ? 0.86 : 0.9))
                        .lineSpacing(8.5)
                        .fixedSize(horizontal: false, vertical: true)

                case .numbered(let number, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(number)
                            .font(.system(size: 11.5, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(Theme.textTertiary.opacity(0.5))
                            .frame(width: 13, alignment: .trailing)
                        Text(text)
                            .font(.system(size: 14.25, weight: .regular, design: .rounded))
                            .foregroundStyle(Theme.assistantText.opacity(0.86))
                            .lineSpacing(8)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case .bullet(let text):
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(Theme.accentMuted.opacity(0.38))
                            .frame(width: 3.5, height: 3.5)
                            .padding(.top, 8.5)
                            .frame(width: 10)
                        Text(text)
                            .font(.system(size: 14.25, weight: .regular, design: .rounded))
                            .foregroundStyle(Theme.assistantText.opacity(0.86))
                            .lineSpacing(8)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                case .codeBlock(let text):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(text)
                            .font(.system(size: 12, weight: .regular, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .lineSpacing(4)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    }
                    .background(Theme.bgHover.opacity(0.42), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.vertical, 2)
                }
            }
        }
        .textSelection(.enabled)
    }

    private var blocks: [AssistantTextBlock] {
        useCache ? AssistantTextBlockCache.blocks(for: content) : AssistantTextBlock.parseIncremental(content)
    }
}

#if canImport(UIKit)
extension Notification.Name {
    /// 广播到所有 SelectionDismissibleTextView，让它们清掉当前选区。
    static let dismissAssistantTextSelection = Notification.Name("phoneclaw.dismissAssistantTextSelection")
}

private final class SelectionDismissibleTextView: UITextView {
    private var dismissObserver: NSObjectProtocol?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        dismissObserver = NotificationCenter.default.addObserver(
            forName: .dismissAssistantTextSelection,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.selectedTextRange = nil
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let token = dismissObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

private struct AssistantAttributedLabel: UIViewRepresentable {
    let renderID: UUID
    let content: String
    let useCache: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.backgroundColor = .clear
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.adjustsFontForContentSizeCategory = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        guard context.coordinator.appliedContent != content else { return }
        label.attributedText = attributedText()
        context.coordinator.appliedContent = content
        context.coordinator.invalidateSizeCache()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? 348
        uiView.preferredMaxLayoutWidth = width
        return context.coordinator.sizeThatFits(
            renderID: renderID,
            content: content,
            width: width,
            label: uiView,
            useCache: useCache
        )
    }

    private func attributedText() -> NSAttributedString {
        if useCache {
            return AssistantRenderedTextCache.attributedText(
                for: renderID,
                content: content
            ) {
                SelectableAssistantTextView.attributedText(
                    from: AssistantTextBlockCache.blocks(for: content)
                )
            }
        }
        return SelectableAssistantTextView.attributedText(
            from: AssistantTextBlock.parseIncremental(content)
        )
    }

    final class Coordinator {
        var appliedContent: String?
        private var cachedSizeContent: String?
        private var cachedSizeWidth: CGFloat = 0
        private var cachedSize: CGSize?

        func invalidateSizeCache() {
            cachedSizeContent = nil
            cachedSizeWidth = 0
            cachedSize = nil
        }

        func sizeThatFits(renderID: UUID, content: String, width: CGFloat, label: UILabel, useCache: Bool) -> CGSize {
            let normalizedWidth = width.rounded(.toNearestOrAwayFromZero)
            if useCache,
               let size = AssistantRenderedTextCache.size(
                    for: .label,
                    renderID: renderID,
                    content: content,
                    width: normalizedWidth
               ) {
                return size
            }

            if cachedSizeContent == content,
               abs(cachedSizeWidth - normalizedWidth) < 0.5,
               let cachedSize {
                return cachedSize
            }

            let measured = label.sizeThatFits(
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            )
            let size = CGSize(width: width, height: ceil(measured.height))
            cachedSizeContent = content
            cachedSizeWidth = normalizedWidth
            cachedSize = size
            if useCache {
                AssistantRenderedTextCache.storeSize(
                    size,
                    for: .label,
                    renderID: renderID,
                    content: content,
                    width: normalizedWidth
                )
            }
            return size
        }
    }
}

struct SelectableAssistantTextView: UIViewRepresentable {
    let renderID: UUID
    let content: String
    let useCache: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = SelectionDismissibleTextView()
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.dataDetectorTypes = [.link]
        textView.linkTextAttributes = [
            .foregroundColor: Self.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.heightTracksTextView = false
        textView.showsVerticalScrollIndicator = false
        textView.showsHorizontalScrollIndicator = false
        textView.adjustsFontForContentSizeCategory = false
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        guard context.coordinator.appliedContent != content else { return }
        textView.attributedText = context.coordinator.attributedText(
            for: content,
            renderID: renderID,
            useCache: useCache
        )
        context.coordinator.appliedContent = content
        context.coordinator.invalidateSizeCache()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 348
        uiView.bounds.size.width = width
        return context.coordinator.sizeThatFits(
            renderID: renderID,
            content: content,
            width: width,
            textView: uiView,
            useCache: useCache
        )
    }

    final class Coordinator {
        var appliedContent: String?
        private var cachedContent: String?
        private var cachedAttributedText: NSAttributedString?
        private var cachedSizeContent: String?
        private var cachedSizeWidth: CGFloat = 0
        private var cachedSize: CGSize?

        func attributedText(for content: String, renderID: UUID, useCache: Bool) -> NSAttributedString {
            if cachedContent == content, let cachedAttributedText {
                return cachedAttributedText
            }

            let attributedText: NSAttributedString
            if useCache {
                attributedText = AssistantRenderedTextCache.attributedText(
                    for: renderID,
                    content: content
                ) {
                    SelectableAssistantTextView.attributedText(
                        from: AssistantTextBlockCache.blocks(for: content)
                    )
                }
            } else {
                attributedText = SelectableAssistantTextView.attributedText(
                    from: AssistantTextBlock.parseIncremental(content)
                )
            }
            cachedContent = content
            cachedAttributedText = attributedText
            return attributedText
        }

        func invalidateSizeCache() {
            cachedSizeContent = nil
            cachedSize = nil
            cachedSizeWidth = 0
        }

        func sizeThatFits(renderID: UUID, content: String, width: CGFloat, textView: UITextView, useCache: Bool) -> CGSize {
            let normalizedWidth = width.rounded(.toNearestOrAwayFromZero)
            if useCache,
               let size = AssistantRenderedTextCache.size(
                    for: .textView,
                    renderID: renderID,
                    content: content,
                    width: normalizedWidth
               ) {
                return size
            }

            if cachedSizeContent == content,
               abs(cachedSizeWidth - normalizedWidth) < 0.5,
               let cachedSize {
                return cachedSize
            }

            let measured = textView.sizeThatFits(
                CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            )
            let size = CGSize(width: width, height: ceil(measured.height))
            cachedSizeContent = content
            cachedSizeWidth = normalizedWidth
            cachedSize = size
            if useCache {
                AssistantRenderedTextCache.storeSize(
                    size,
                    for: .textView,
                    renderID: renderID,
                    content: content,
                    width: normalizedWidth
                )
            }
            return size
        }
    }

    static func attributedText(from blocks: [AssistantTextBlock]) -> NSAttributedString {
        let result = NSMutableAttributedString()

        for block in blocks {
            if result.length > 0 {
                result.append(NSAttributedString(string: "\n"))
            }

            switch block.kind {
            case .heading(let text, let level):
                result.append(NSAttributedString(
                    string: text,
                    attributes: attributes(
                        font: roundedFont(size: level == 1 ? 17 : 15.5, weight: .semibold),
                        color: UIColor(Theme.assistantText.opacity(0.94)),
                        lineSpacing: 7,
                        paragraphSpacing: 10,
                        paragraphSpacingBefore: result.length == 0 ? 0 : 10
                    )
                ))

            case .paragraph(let text, let isLead):
                result.append(NSAttributedString(
                    string: text,
                    attributes: attributes(
                        font: roundedFont(size: isLead ? 14 : 14.5, weight: .regular),
                        color: UIColor(Theme.assistantText.opacity(isLead ? 0.86 : 0.9)),
                        lineSpacing: 8.5,
                        paragraphSpacing: 10
                    )
                ))

            case .numbered(let number, let text):
                result.append(NSAttributedString(
                    string: "\(number). \(text)",
                    attributes: attributes(
                        font: roundedFont(size: 14.25, weight: .regular),
                        color: UIColor(Theme.assistantText.opacity(0.86)),
                        lineSpacing: 8,
                        paragraphSpacing: 10,
                        firstLineHeadIndent: 0,
                        headIndent: 20
                    )
                ))

            case .bullet(let text):
                result.append(NSAttributedString(
                    string: "• \(text)",
                    attributes: attributes(
                        font: roundedFont(size: 14.25, weight: .regular),
                        color: UIColor(Theme.assistantText.opacity(0.86)),
                        lineSpacing: 8,
                        paragraphSpacing: 10,
                        firstLineHeadIndent: 0,
                        headIndent: 18
                    )
                ))

            case .codeBlock(let text):
                result.append(NSAttributedString(
                    string: text,
                    attributes: attributes(
                        font: .monospacedSystemFont(ofSize: 12, weight: .regular),
                        color: UIColor(Theme.textSecondary),
                        lineSpacing: 4,
                        paragraphSpacing: 10
                    )
                ))
            }
        }

        applyLinks(in: result)
        return result
    }

    private static func applyLinks(in attributedText: NSMutableAttributedString) {
        applyMarkdownLinks(in: attributedText)
        applyRawURLLinks(in: attributedText)
        applyRawDomainLinks(in: attributedText)
    }

    private static func applyMarkdownLinks(in attributedText: NSMutableAttributedString) {
        let pattern = #"\[([^\]\n]{1,160})\]\(((?i:https?)://(?:[^\s()]|\([^\s()]*\))+)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let fullText = attributedText.string
        let matches = regex.matches(
            in: fullText,
            range: NSRange(location: 0, length: (fullText as NSString).length)
        )

        for match in matches.reversed() {
            guard match.numberOfRanges == 3 else { continue }
            let nsText = attributedText.string as NSString
            let label = nsText.substring(with: match.range(at: 1))
            let rawURL = nsText.substring(with: match.range(at: 2))
            guard let url = URL(string: rawURL) else { continue }

            var attributes = attributedText.attributes(at: max(0, match.range.location), effectiveRange: nil)
            attributes[.link] = url
            attributes[.foregroundColor] = linkColor
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attributedText.replaceCharacters(
                in: match.range,
                with: NSAttributedString(string: label, attributes: attributes)
            )
        }
    }

    private static func trimmedTrailingLinkPunctuationRange(
        _ matchRange: NSRange,
        in nsText: NSString
    ) -> NSRange {
        let trailingPunctuation = CharacterSet(charactersIn: ".,!?:;\"'”’！？：")
        var length = matchRange.length
        while length > 0 {
            let lastCharLocation = matchRange.location + length - 1
            let lastUnit = nsText.character(at: lastCharLocation)
            guard let scalar = UnicodeScalar(lastUnit) else {
                break
            }
            if trailingPunctuation.contains(scalar) {
                length -= 1
                continue
            }
            if scalar == ")" {
                let candidate = nsText.substring(with: NSRange(location: matchRange.location, length: length))
                let openCount = candidate.filter { $0 == "(" }.count
                let closeCount = candidate.filter { $0 == ")" }.count
                if closeCount > openCount {
                    length -= 1
                    continue
                }
            }
            break
        }
        return NSRange(location: matchRange.location, length: length)
    }

    private static func hasExistingLink(in attributedText: NSAttributedString, range: NSRange) -> Bool {
        var found = false
        attributedText.enumerateAttribute(.link, in: range, options: []) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private static func applyRawURLLinks(in attributedText: NSMutableAttributedString) {
        let pattern = #"(?i:https?)://[^\s\]）>，。；;、"'”’！？：]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let fullText = attributedText.string
        let nsText = fullText as NSString
        let matches = regex.matches(
            in: fullText,
            range: NSRange(location: 0, length: nsText.length)
        )

        for match in matches {
            let trimmedRange = trimmedTrailingLinkPunctuationRange(match.range, in: nsText)
            guard trimmedRange.length > 0 else { continue }
            if hasExistingLink(in: attributedText, range: trimmedRange) {
                continue
            }
            let rawURL = nsText.substring(with: trimmedRange)
            guard let url = URL(string: rawURL) else { continue }
            attributedText.addAttributes([
                .link: url,
                .foregroundColor: linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ], range: trimmedRange)
        }
    }

    private static func applyRawDomainLinks(in attributedText: NSMutableAttributedString) {
        let pattern = #"(?<![@/:])\b(?:(?i:www)\.)[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[^\s\]）>，。；;、"'”’！？：]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let fullText = attributedText.string
        let nsText = fullText as NSString
        let matches = regex.matches(
            in: fullText,
            range: NSRange(location: 0, length: nsText.length)
        )

        for match in matches {
            let trimmedRange = trimmedTrailingLinkPunctuationRange(match.range, in: nsText)
            guard trimmedRange.length > 0 else { continue }
            if hasExistingLink(in: attributedText, range: trimmedRange) {
                continue
            }
            let rawDomain = nsText.substring(with: trimmedRange)
            guard let url = URL(string: "https://\(rawDomain)") else { continue }
            attributedText.addAttributes([
                .link: url,
                .foregroundColor: linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ], range: trimmedRange)
        }
    }

    private static var linkColor: UIColor {
        UIColor.systemBlue
    }

    private static func attributes(
        font: UIFont,
        color: UIColor,
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat,
        paragraphSpacingBefore: CGFloat = 0,
        firstLineHeadIndent: CGFloat = 0,
        headIndent: CGFloat = 0
    ) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing
        paragraphStyle.paragraphSpacing = paragraphSpacing
        paragraphStyle.paragraphSpacingBefore = paragraphSpacingBefore
        paragraphStyle.firstLineHeadIndent = firstLineHeadIndent
        paragraphStyle.headIndent = headIndent
        return [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle
        ]
    }

    private static func roundedFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
        let baseFont = UIFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = baseFont.fontDescriptor.withDesign(.rounded) else {
            return baseFont
        }
        return UIFont(descriptor: descriptor, size: size)
    }
}

private final class AssistantAttributedTextCacheBox {
    let attributedText: NSAttributedString

    init(attributedText: NSAttributedString) {
        self.attributedText = attributedText
    }
}

private final class AssistantTextSizeCacheBox {
    let size: CGSize

    init(size: CGSize) {
        self.size = size
    }
}

enum AssistantRenderedTextKind: String {
    case label
    case textView
}

enum AssistantRenderedTextCache {
    private static let attributedCache: NSCache<NSString, AssistantAttributedTextCacheBox> = {
        let cache = NSCache<NSString, AssistantAttributedTextCacheBox>()
        cache.countLimit = 700
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    private static let sizeCache: NSCache<NSString, AssistantTextSizeCacheBox> = {
        let cache = NSCache<NSString, AssistantTextSizeCacheBox>()
        cache.countLimit = 1_400
        return cache
    }()

    static func attributedText(
        for renderID: UUID,
        content: String,
        make: () -> NSAttributedString
    ) -> NSAttributedString {
        let key = attributedKey(renderID: renderID, content: content)
        if let cached = attributedCache.object(forKey: key) {
            return cached.attributedText
        }

        let attributedText = make()
        attributedCache.setObject(
            AssistantAttributedTextCacheBox(attributedText: attributedText),
            forKey: key,
            cost: max(1, content.utf8.count * 2)
        )
        return attributedText
    }

    static func size(
        for kind: AssistantRenderedTextKind,
        renderID: UUID,
        content: String,
        width: CGFloat
    ) -> CGSize? {
        sizeCache.object(
            forKey: sizeKey(kind: kind, renderID: renderID, content: content, width: width)
        )?.size
    }

    static func storeSize(
        _ size: CGSize,
        for kind: AssistantRenderedTextKind,
        renderID: UUID,
        content: String,
        width: CGFloat
    ) {
        sizeCache.setObject(
            AssistantTextSizeCacheBox(size: size),
            forKey: sizeKey(kind: kind, renderID: renderID, content: content, width: width)
        )
    }

    private static func attributedKey(renderID: UUID, content: String) -> NSString {
        NSString(string: "\(renderID.uuidString)|\(content)")
    }

    private static func sizeKey(
        kind: AssistantRenderedTextKind,
        renderID: UUID,
        content: String,
        width: CGFloat
    ) -> NSString {
        let safeWidth = width.isFinite ? min(max(width, -1_000_000), 1_000_000) : 0
        let roundedWidth = Int(safeWidth.rounded(.toNearestOrAwayFromZero))
        return NSString(string: "\(kind.rawValue)|\(roundedWidth)|\(renderID.uuidString)|\(content)")
    }
}
#endif
