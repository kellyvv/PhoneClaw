import Foundation

// MARK: - Markdown 块解析与流式增量缓存

struct AssistantTextBlock: Identifiable {
    enum Kind {
        case heading(String, level: Int)
        case paragraph(String, isLead: Bool)
        case numbered(String, String)
        case bullet(String)
        case codeBlock(String)
    }

    let id: Int
    var kind: Kind

    static func parse(_ source: String) -> [AssistantTextBlock] {
        parseLines(normalizedLines(from: source))
    }

    /// 规范化换行后按行切分。增量解析器复用此入口，保证行切分口径与全量解析完全一致。
    static func normalizedLines(from source: String) -> [String] {
        source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    static func parseLines(_ lines: [String]) -> [AssistantTextBlock] {
        var blocks: [AssistantTextBlock] = []
        var paragraph: [String] = []
        var codeLines: [String] = []
        var isInCodeBlock = false

        func flushParagraph() {
            let text = clean(paragraph.joined(separator: " "))
            paragraph.removeAll()
            guard !text.isEmpty else { return }
            let isLead = text.count <= 16 && text.hasSuffix("：")
            blocks.append(.init(id: blocks.count, kind: .paragraph(text, isLead: isLead)))
        }

        func flushCodeBlock() {
            let text = codeLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            codeLines.removeAll()
            guard !text.isEmpty else { return }
            blocks.append(.init(id: blocks.count, kind: .codeBlock(text)))
        }

        func appendToLastList(_ text: String) -> Bool {
            let text = clean(text)
            guard !text.isEmpty, let lastIndex = blocks.indices.last else { return false }
            switch blocks[lastIndex].kind {
            case .numbered(let number, let existing):
                blocks[lastIndex].kind = .numbered(number, clean(existing + " " + text))
                return true
            case .bullet(let existing):
                blocks[lastIndex].kind = .bullet(clean(existing + " " + text))
                return true
            case .heading, .paragraph, .codeBlock:
                return false
            }
        }

        for rawLine in lines {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.hasPrefix("```") {
                if isInCodeBlock {
                    flushCodeBlock()
                    isInCodeBlock = false
                } else {
                    flushParagraph()
                    isInCodeBlock = true
                }
                continue
            }

            if isInCodeBlock {
                codeLines.append(rawLine)
                continue
            }

            guard !rawLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                flushParagraph()
                continue
            }

            if paragraph.isEmpty, rawLine.first?.isWhitespace == true, appendToLastList(rawLine) {
                continue
            }

            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if isStandaloneMarkdownMarker(line) {
                flushParagraph()
                continue
            }

            if let heading = headingItem(from: line) {
                flushParagraph()
                blocks.append(.init(id: blocks.count, kind: .heading(clean(heading.text), level: heading.level)))
                continue
            }

            if let item = numberedItem(from: line) {
                flushParagraph()
                blocks.append(.init(id: blocks.count, kind: .numbered(item.number, clean(item.text))))
                continue
            }

            if let item = bulletItem(from: line) {
                flushParagraph()
                blocks.append(.init(id: blocks.count, kind: .bullet(clean(item))))
                continue
            }

            paragraph.append(line)
        }

        flushParagraph()
        flushCodeBlock()
        return blocks
    }

    private static func headingItem(from line: String) -> (level: Int, text: String)? {
        var level = 0
        var index = line.startIndex
        while index < line.endIndex, line[index] == "#" {
            level += 1
            index = line.index(after: index)
        }
        guard (1...4).contains(level), index < line.endIndex, line[index].isWhitespace else {
            return nil
        }
        let text = line[index...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return (level, text)
    }

    private static func numberedItem(from line: String) -> (number: String, text: String)? {
        var index = line.startIndex
        var number = ""
        while index < line.endIndex, line[index].isNumber {
            number.append(line[index])
            index = line.index(after: index)
        }
        guard !number.isEmpty, index < line.endIndex else { return nil }
        let marker = line[index]
        guard marker == "." || marker == "、" || marker == ")" || marker == "）" else { return nil }
        index = line.index(after: index)
        guard index < line.endIndex else { return nil }
        if marker == "." || marker == ")" {
            guard line[index].isWhitespace else { return nil }
        }
        let text = line[index...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return (number, text)
    }

    private static func bulletItem(from line: String) -> String? {
        let markers = ["- ", "* ", "• ", "· "]
        for marker in markers where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count))
        }
        return nil
    }

    private static func isStandaloneMarkdownMarker(_ line: String) -> Bool {
        ["*", "**", "***", "_", "__", "___", "-", "--", "---"].contains(line)
    }

    private static func clean(_ raw: String) -> String {
        var text = raw
        for token in [
            "**", "__", "`",
            "(DEVICE_SKILLS)", "（DEVICE_SKILLS）",
            "(CONTENT_SKILLS)", "（CONTENT_SKILLS）",
            "(NETWORK_SKILLS)", "（NETWORK_SKILLS）"
        ] {
            text = text.replacingOccurrences(of: token, with: "")
        }
        text = text.replacingOccurrences(of: "：  ", with: "：")
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: " ,", with: ",")
        text = text.replacingOccurrences(of: " .", with: ".")
        text = text.replacingOccurrences(of: " :", with: ":")
        text = text.replacingOccurrences(of: " ：", with: "：")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class AssistantTextBlockCacheBox {
    let blocks: [AssistantTextBlock]

    init(blocks: [AssistantTextBlock]) {
        self.blocks = blocks
    }
}

enum AssistantTextBlockCache {
    private static let cache: NSCache<NSString, AssistantTextBlockCacheBox> = {
        let cache = NSCache<NSString, AssistantTextBlockCacheBox>()
        cache.countLimit = 700
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    static func blocks(for content: String) -> [AssistantTextBlock] {
        let key = NSString(string: content)
        if let cached = cache.object(forKey: key) {
            return cached.blocks
        }

        let parsed = AssistantTextBlock.parse(content)
        cache.setObject(
            AssistantTextBlockCacheBox(blocks: parsed),
            forKey: key,
            cost: max(1, content.utf8.count)
        )
        return parsed
    }
}

// MARK: - 流式增量解析（块冻结缓存）
//
// 流式时每帧拿到的是“到目前为止的全文”，整段重解析为 O(n²)，输出越长越卡。
// 前面已写完的块不会再变，只有正在写的最后一个块每帧在动。这里缓存已定稿前缀块，
// 每帧只解析尾部那一个块，把流式解析均摊到 O(n)。
//
// 单槽设计：同一时刻只有一条 AI 消息在流式，其 content 单调增长从而稳定命中前缀；
// 历史消息内容不变，走各视图层自己的 content 守卫/缓存。前缀一旦对不上
// （换消息 / 重试 / 编辑）就整体重建，退化为全量解析，正确性不受影响。

extension AssistantTextBlock {
    /// 解析 lines，但**忽略最后一行**（它正在打字，语义未定）且**不定稿最后一个块**。
    /// 返回（已定稿的块，这些块消费的行数）。调用方对剩余行做尾部全量解析以渲染正在写的块。
    static func parseStablePrefix(_ lines: [String]) -> (blocks: [AssistantTextBlock], lineCount: Int) {
        let lines = lines.isEmpty ? lines : Array(lines.dropLast())
        var blocks: [AssistantTextBlock] = []
        var startLines: [Int] = []
        var paragraph: [String] = []
        var paragraphStart = -1
        var codeLines: [String] = []
        var codeStart = -1
        var isInCodeBlock = false

        func flushParagraph() {
            let text = clean(paragraph.joined(separator: " "))
            let start = paragraphStart
            paragraph.removeAll()
            paragraphStart = -1
            guard !text.isEmpty else { return }
            let isLead = text.count <= 16 && text.hasSuffix("：")
            blocks.append(.init(id: blocks.count, kind: .paragraph(text, isLead: isLead)))
            startLines.append(start)
        }
        func flushCodeBlock() {
            let text = codeLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let start = codeStart
            codeLines.removeAll()
            codeStart = -1
            guard !text.isEmpty else { return }
            blocks.append(.init(id: blocks.count, kind: .codeBlock(text)))
            startLines.append(start)
        }
        func appendToLastList(_ raw: String) -> Bool {
            let text = clean(raw)
            guard !text.isEmpty, let lastIndex = blocks.indices.last else { return false }
            switch blocks[lastIndex].kind {
            case .numbered(let number, let existing):
                blocks[lastIndex].kind = .numbered(number, clean(existing + " " + text))
                return true
            case .bullet(let existing):
                blocks[lastIndex].kind = .bullet(clean(existing + " " + text))
                return true
            case .heading, .paragraph, .codeBlock:
                return false
            }
        }

        for (index, rawLine) in lines.enumerated() {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.hasPrefix("```") {
                if isInCodeBlock {
                    flushCodeBlock()
                    isInCodeBlock = false
                } else {
                    flushParagraph()
                    isInCodeBlock = true
                    codeStart = index
                }
                continue
            }
            if isInCodeBlock {
                codeLines.append(rawLine)
                continue
            }
            if trimmedLine.isEmpty {
                flushParagraph()
                continue
            }
            if paragraph.isEmpty, rawLine.first?.isWhitespace == true, appendToLastList(rawLine) {
                continue
            }
            let line = trimmedLine
            if isStandaloneMarkdownMarker(line) {
                flushParagraph()
                continue
            }
            if let heading = headingItem(from: line) {
                flushParagraph()
                blocks.append(.init(id: blocks.count, kind: .heading(clean(heading.text), level: heading.level)))
                startLines.append(index)
                continue
            }
            if let item = numberedItem(from: line) {
                flushParagraph()
                blocks.append(.init(id: blocks.count, kind: .numbered(item.number, clean(item.text))))
                startLines.append(index)
                continue
            }
            if let item = bulletItem(from: line) {
                flushParagraph()
                blocks.append(.init(id: blocks.count, kind: .bullet(clean(item))))
                startLines.append(index)
                continue
            }
            if paragraph.isEmpty { paragraphStart = index }
            paragraph.append(line)
        }
        // 末尾不 flush：paragraph / code buffer 是正在写的最后一个块，留给尾部。

        let hasPendingParagraph = !paragraph.isEmpty
        let hasPending = hasPendingParagraph || isInCodeBlock
        let lastIsList: Bool = {
            guard let last = blocks.last else { return false }
            if case .bullet = last.kind { return true }
            if case .numbered = last.kind { return true }
            return false
        }()

        let stableCount: Int
        let lineCount: Int
        if !hasPending {
            // 末尾已 flush 的块就是正在写的那个 → 不定稿。
            stableCount = blocks.isEmpty ? 0 : blocks.count - 1
            lineCount = blocks.isEmpty ? 0 : startLines[blocks.count - 1]
        } else if lastIsList {
            // 末尾 list 可能被后续缩进续行扩展 → 不定稿。
            stableCount = blocks.isEmpty ? 0 : blocks.count - 1
            lineCount = blocks.isEmpty ? 0 : startLines[blocks.count - 1]
        } else {
            // 末尾非 list 块已被 pending 封口；pending 是正在写的新块。
            stableCount = blocks.count
            lineCount = hasPendingParagraph ? paragraphStart : codeStart
        }

        let stable = stableCount > 0 ? Array(blocks[0..<stableCount]) : []
        return (stable, max(0, lineCount))
    }

    /// 流式增量解析入口。语义等价于 `parse(source)`，但复用已定稿前缀，每帧只解析尾部。
    static func parseIncremental(_ source: String) -> [AssistantTextBlock] {
        StreamingMarkdownParseCache.shared.blocks(for: source)
    }
}

private final class StreamingMarkdownParseCache: @unchecked Sendable {
    static let shared = StreamingMarkdownParseCache()

    private let lock = NSLock()
    private var stableBlocks: [AssistantTextBlock] = []
    private var stablePrefixLines: [String] = []
    private var stableLineCount = 0
    private var firstLine = ""
    private var boundaryLine = ""

    func blocks(for source: String) -> [AssistantTextBlock] {
        lock.lock()
        defer { lock.unlock() }

        let lines = AssistantTextBlock.normalizedLines(from: source)

        // 前缀对不上（换消息 / 重试 / 编辑）就丢弃缓存，退化为全量，正确性不受影响。
        if !isPrefixConsistent(with: lines) {
            stableBlocks = []
            stablePrefixLines = []
            stableLineCount = 0
        }

        // 从已定稿边界继续，把本帧新固定下来的块并入缓存。每行至多被定稿解析一次。
        if stableLineCount <= lines.count {
            let suffix = Array(lines[stableLineCount...])
            let (newlyStable, advance) = AssistantTextBlock.parseStablePrefix(suffix)
            for block in newlyStable {
                stableBlocks.append(AssistantTextBlock(id: stableBlocks.count, kind: block.kind))
            }
            if advance > 0 {
                stablePrefixLines.append(contentsOf: lines[stableLineCount..<(stableLineCount + advance)])
                stableLineCount += advance
            }
        }

        firstLine = lines.first ?? ""
        boundaryLine = stableLineCount > 0 ? lines[stableLineCount - 1] : ""

        // 尾部（正在写的那个块）每帧重解析 —— 短、有界。
        guard stableLineCount < lines.count else { return stableBlocks }
        let tail = AssistantTextBlock.parseLines(Array(lines[stableLineCount...]))
        var result = stableBlocks
        for block in tail {
            result.append(AssistantTextBlock(id: result.count, kind: block.kind))
        }
        return result
    }

    /// 先用首行与定稿边界行做 O(1) 快速淘汰，再校验定稿前缀行完全一致，防止不同消息偶合首行和空边界行时返回陈旧缓存。
    private func isPrefixConsistent(with lines: [String]) -> Bool {
        guard stableLineCount > 0 else { return true }
        guard lines.count >= stableLineCount else { return false }
        guard (lines.first ?? "") == firstLine else { return false }
        guard lines[stableLineCount - 1] == boundaryLine else { return false }
        return lines.prefix(stableLineCount).elementsEqual(stablePrefixLines)
    }
}
