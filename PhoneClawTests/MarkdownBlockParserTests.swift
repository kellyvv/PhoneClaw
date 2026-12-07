import XCTest
@testable import PhoneClaw

final class MarkdownBlockParserTests: XCTestCase {

    // MARK: - Helper

    private func describe(_ blocks: [AssistantTextBlock]) -> [String] {
        blocks.map { block in
            switch block.kind {
            case .heading(let text, let level):
                return "[\(block.id)]H\(level):\(text)"
            case .paragraph(let text, let isLead):
                return "[\(block.id)]P(\(isLead ? "lead" : "body")):\(text)"
            case .numbered(let number, let text):
                return "[\(block.id)]N(\(number)):\(text)"
            case .bullet(let text):
                return "[\(block.id)]B:\(text)"
            case .codeBlock(let code):
                return "[\(block.id)]CODE:\(code)"
            }
        }
    }

    // MARK: - Headings / Paragraphs / Lists / Cleaning

    func testHeadingsLevelsOneThroughFourAndLevelFiveFallback() {
        let markdown = """
        # 一级标题
        ## 二级标题
        ### 三级标题
        #### 四级标题
        ##### 五级按正文处理
        #无空格不是标题
        """
        let blocks = AssistantTextBlock.parse(markdown)

        XCTAssertEqual(describe(blocks), [
            "[0]H1:一级标题",
            "[1]H2:二级标题",
            "[2]H3:三级标题",
            "[3]H4:四级标题",
            "[4]P(body):##### 五级按正文处理 #无空格不是标题",
        ])
    }

    func testLeadParagraphAndStandaloneMarkdownMarkers() {
        let markdown = """
        核心要点：

        ---

        **加粗** 与 `代码` (DEVICE_SKILLS) 文本 , 标点 .
        """
        let blocks = AssistantTextBlock.parse(markdown)

        XCTAssertEqual(describe(blocks), [
            "[0]P(lead):核心要点：",
            "[1]P(body):加粗 与 代码 文本, 标点.",
        ])
    }

    func testNumberedAndBulletListsWithIndentedContinuations() {
        let markdown = """
        1. 第一项
           续行补充
        2、中文编号
        3) 括号编号
        4）全角括号
        - 横杠项
          继续说明
        * 星号项
        • 圆点项
        · 中点项
        """
        let blocks = AssistantTextBlock.parse(markdown)

        XCTAssertEqual(describe(blocks), [
            "[0]N(1):第一项 续行补充",
            "[1]N(2):中文编号",
            "[2]N(3):括号编号",
            "[3]N(4):全角括号",
            "[4]B:横杠项 继续说明",
            "[5]B:星号项",
            "[6]B:圆点项",
            "[7]B:中点项",
        ])

        // ASCII 小数点不带空格不得误判为编号列表
        let decimalBlocks = AssistantTextBlock.parse("3.14 是圆周率近似值")
        XCTAssertEqual(describe(decimalBlocks), ["[0]P(body):3.14 是圆周率近似值"])

        // 列表后已开始新段落时，后续缩进行必须归属当前段落，不得倒挂到前一个列表项
        let listThenIndentedParagraph = """
        - 第一项
        普通段落第一行
          缩进第二行
        """
        XCTAssertEqual(describe(AssistantTextBlock.parse(listThenIndentedParagraph)), [
            "[0]B:第一项",
            "[1]P(body):普通段落第一行 缩进第二行",
        ])
        var partial = ""
        for ch in listThenIndentedParagraph {
            partial.append(ch)
            XCTAssertEqual(
                describe(AssistantTextBlock.parseIncremental(partial)),
                describe(AssistantTextBlock.parse(partial))
            )
        }
    }

    // MARK: - Code Blocks & Pipe Tables

    func testUnclosedStreamingCodeBlockAndClosedCodeBlock() {
        let halfOpen = """
        示例代码：
        ```swift
        let x = 1
        let y = x + 2
        """
        let halfBlocks = AssistantTextBlock.parse(halfOpen)
        XCTAssertEqual(describe(halfBlocks), [
            "[0]P(lead):示例代码：",
            "[1]CODE:let x = 1\nlet y = x + 2",
        ])

        let closed = halfOpen + "\n```\n后续说明"
        let closedBlocks = AssistantTextBlock.parse(closed)
        XCTAssertEqual(describe(closedBlocks), [
            "[0]P(lead):示例代码：",
            "[1]CODE:let x = 1\nlet y = x + 2",
            "[2]P(body):后续说明",
        ])
    }

    func testEmptyCodeBlockIsOmittedWithoutCorruptingFollowingContent() {
        let markdown = """
        ```
        ```
        正文内容
        """
        let blocks = AssistantTextBlock.parse(markdown)
        XCTAssertEqual(describe(blocks), [
            "[0]P(body):正文内容",
        ])
    }

    func testPipeTableLinesParseDeterministicallyAcrossStreamingChunks() {
        let tableMarkdown = """
        ## 对比表

        | 指标 | 本地 | 远程 |
        | --- | --- | --- |
        | 延迟 | 低 | 中 |
        | 能力 | 轻量 | 强大 |
        """

        // 逐字符流式喂给 parseIncremental，断言每一帧与全量 parse 完全等价
        var prefix = ""
        for ch in tableMarkdown {
            prefix.append(ch)
            let expected = describe(AssistantTextBlock.parse(prefix))
            let actual = describe(AssistantTextBlock.parseIncremental(prefix))
            XCTAssertEqual(actual, expected, "Mismatch at prefix: \(prefix)")
        }

        let finalBlocks = AssistantTextBlock.parse(tableMarkdown)
        XCTAssertEqual(finalBlocks.count, 2)
        if case .heading(let title, let level) = finalBlocks[0].kind {
            XCTAssertEqual(title, "对比表")
            XCTAssertEqual(level, 2)
        } else {
            XCTFail("Expected heading block first")
        }
        if case .paragraph(let body, _) = finalBlocks[1].kind {
            XCTAssertTrue(body.contains("| 指标 | 本地 | 远程 |"))
            XCTAssertTrue(body.contains("| 能力 | 轻量 | 强大 |"))
        } else {
            XCTFail("Expected table lines preserved in paragraph block")
        }
    }

    // MARK: - Incremental Streaming Equivalence & Cache Coherency

    func testIncrementalParsingMatchesFullParseCharacterByCharacterForComplexDocument() {
        let complexDoc = """
        # 总结报告

        关键结论：

        1. 先查天气
           附带湿度信息
        2. 再查日程

        ```swift
        struct Demo {
            let value = 42
        }
        ```

        - 附加条目 A
          缩进续行 A
        - 附加条目 B

        ### 表格对照
        | 列1 | 列2 |
        | --- | --- |
        | A | B |

        收尾总结。
        """

        var accumulated = ""
        for character in complexDoc {
            accumulated.append(character)
            let full = describe(AssistantTextBlock.parse(accumulated))
            let incremental = describe(AssistantTextBlock.parseIncremental(accumulated))
            XCTAssertEqual(incremental, full, "Incremental diverged from full parse at length \(accumulated.count)")
        }
    }

    func testIncrementalCacheInvalidatesWhenSwitchingMessagesWithSameFirstAndBoundaryLines() {
        // 回归锁死：不同消息首行相同（# 总结）且定稿边界行同为空行时，绝不能命中上一条消息的陈旧前缀缓存。
        let messageA = """
        # 总结
        第一条消息的独有内容

        第二段 A
        """
        let messageB = """
        # 总结
        第二条消息的全新内容

        第二段 B
        """

        let blocksA = AssistantTextBlock.parseIncremental(messageA)
        XCTAssertEqual(describe(blocksA), describe(AssistantTextBlock.parse(messageA)))

        let blocksB = AssistantTextBlock.parseIncremental(messageB)
        XCTAssertEqual(describe(blocksB), describe(AssistantTextBlock.parse(messageB)))
        XCTAssertFalse(
            describe(blocksB).joined(separator: "\n").contains("第一条消息"),
            "Stale cached block from previous message leaked into new message"
        )
    }

    func testBlockCacheReturnsConsistentBlocksAndNormalizesCRLF() {
        let crlf = "# Title\r\n\r\nLine 1\r\nLine 2"
        let lf = "# Title\n\nLine 1\nLine 2"

        let first = AssistantTextBlockCache.blocks(for: crlf)
        let second = AssistantTextBlockCache.blocks(for: crlf)
        let fromLF = AssistantTextBlock.parse(lf)

        XCTAssertEqual(describe(first), describe(second))
        XCTAssertEqual(describe(first), describe(fromLF))
    }
}
