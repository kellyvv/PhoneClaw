import Foundation
import UIKit
import XCTest
@testable import PhoneClaw

final class LanguageAndRichTextRendererTests: XCTestCase {

    private var isolatedSuites: [String] = []
    private var savedLanguage: AppLanguage = .auto

    override func setUp() {
        super.setUp()
        savedLanguage = LanguageService.shared.current.raw
    }

    override func tearDown() {
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.language.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    // MARK: - 1. LanguageService 多语言解析、系统回退、持久化与日语回退字典

    func testLanguageServiceAutoResolutionSystemFallbackPersistenceAndTemporaryOverride() {
        // .auto 只依据首选语言，不被次选语言覆盖
        XCTAssertEqual(LanguageService.resolve(raw: .auto, preferredLanguages: ["zh-Hans-CN"]).resolved, .zhHans)
        XCTAssertEqual(LanguageService.resolve(raw: .auto, preferredLanguages: ["ZH-Hant-TW"]).resolved, .zhHans)
        XCTAssertEqual(LanguageService.resolve(raw: .auto, preferredLanguages: ["ja-JP", "en-US"]).resolved, .ja)
        XCTAssertEqual(LanguageService.resolve(raw: .auto, preferredLanguages: ["en-US", "zh-Hans"]).resolved, .en)
        XCTAssertEqual(LanguageService.resolve(raw: .auto, preferredLanguages: ["fr-FR"]).resolved, .en)
        XCTAssertEqual(LanguageService.resolve(raw: .auto, preferredLanguages: []).resolved, .en)

        // LocalizationContext 衍生属性
        let zh = LanguageService.resolve(raw: .zhHans, preferredLanguages: ["en-US"])
        XCTAssertTrue(zh.isChinese)
        XCTAssertFalse(zh.isEnglish)
        XCTAssertEqual(zh.localeIdentifier, "zh-Hans")
        XCTAssertEqual(zh.duckDuckGoRegion, "cn-zh")

        let ja = LanguageService.resolve(raw: .ja, preferredLanguages: ["en-US"])
        XCTAssertTrue(ja.isJapanese)
        XCTAssertEqual(ja.localeIdentifier, "ja")
        XCTAssertEqual(ja.duckDuckGoRegion, "jp-jp")

        let en = LanguageService.resolve(raw: .en, preferredLanguages: ["zh-Hans"])
        XCTAssertTrue(en.isEnglish)
        XCTAssertEqual(en.localeIdentifier, "en")
        XCTAssertEqual(en.duckDuckGoRegion, "us-en")

        // 隔离 UserDefaults 持久化与损坏值回退
        let defaults = makeIsolatedDefaults()
        defaults.set("corrupt_locale", forKey: LanguageService.defaultsKey)
        let service = LanguageService(defaults: defaults, preferredLanguagesProvider: { ["ja-JP"] })
        XCTAssertEqual(service.selected, .auto)
        XCTAssertEqual(service.current.resolved, .ja)

        // setTemporaryLanguageForCurrentProcess 不写 UserDefaults；随后设置同名 selected 必须写盘（回归测试）
        service.setTemporaryLanguageForCurrentProcess(.zhHans)
        XCTAssertEqual(service.current.resolved, .zhHans)
        XCTAssertEqual(defaults.string(forKey: LanguageService.defaultsKey), "corrupt_locale")

        service.selected = .zhHans
        XCTAssertEqual(defaults.string(forKey: LanguageService.defaultsKey), AppLanguage.zhHans.rawValue)

        // 重新实例化从磁盘恢复持久化语言
        let restored = LanguageService(defaults: defaults, preferredLanguagesProvider: { ["en-US"] })
        XCTAssertEqual(restored.selected, .zhHans)
        XCTAssertEqual(restored.current.resolved, .zhHans)
    }

    func testTrHelperAppLanguageDisplayNameAndJapaneseFallbackLocalization() {
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
        XCTAssertEqual(AppLanguage.auto.displayName, "自动")
        XCTAssertEqual(AppLanguage.zhHans.displayName, "中文")
        XCTAssertEqual(AppLanguage.en.displayName, "English")
        XCTAssertEqual(AppLanguage.ja.displayName, "日本語")
        XCTAssertEqual(tr("中文", "English", "日本語"), "中文")

        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.en)
        XCTAssertEqual(AppLanguage.auto.displayName, "Auto")
        XCTAssertEqual(tr("中文", "English", "日本語"), "English")

        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.ja)
        XCTAssertEqual(AppLanguage.auto.displayName, "自動")
        XCTAssertEqual(tr("中文", "English", "日本語"), "日本語")

        // 日语未显式传 ja 时走 JapaneseFallbackLocalization 精确表与动态模板
        XCTAssertEqual(tr("设置", "Settings"), "設定")
        XCTAssertEqual(tr("未命中词条", "Unmapped Custom Phrase"), "Unmapped Custom Phrase")

        let dynamicCases: [(String, String)] = [
            ("Voice input and LIVE need a voice model download, about 261 MB.", "音声入力とLIVEには音声モデルのダウンロードが必要です。約261MBです。"),
            ("Downloading model Gemma 4", "モデルをダウンロード中 Gemma 4"),
            ("Downloaded · Recommended", "ダウンロード済み · おすすめ"),
            ("Downloading · 42%", "ダウンロード中 · 42%"),
            ("Not downloaded · resumable · Stronger", "未ダウンロード · 再開可能 · 高性能"),
            ("Not downloaded · About 301 MB", "未ダウンロード · 約 301 MB"),
            ("Not downloaded · Vision+", "未ダウンロード · 視覚強化"),
            ("Not installed (~207MB)", "未インストール (~207MB)"),
            ("Files 2/4", "ファイル 2/4"),
            ("1/3 complete, 2 can resume.", "1/3完了、2件を再開できます。"),
            ("1/3 complete. You can resume downloading.", "1/3完了。ダウンロードを再開できます。"),
            ("Loaded · GPU", "読み込み済み · GPU"),
            ("5 enabled", "5件が有効"),
            ("7 skills total", "合計7件のスキル"),
            ("12 lines", "12行"),
            ("Used Calendar", "カレンダーを使用しました"),
            ("Used CustomTool", "CustomToolを使用しました"),
            ("Using CustomTool…", "CustomToolを使用中…"),
            ("[Attachment: demo.wav — audio decode failed]", "[添付: demo.wav — 音声のデコードに失敗]"),
            ("[Attachment: doc.pdf — couldn't extract text from PDF]", "[添付: doc.pdf — PDFからテキストを抽出できません]"),
            ("[Attachment: doc.pdf — couldn't open PDF]", "[添付: doc.pdf — PDFを開けません]"),
            ("[Attachment: notes.txt]", "[添付: notes.txt]"),
            ("Contents of notes.txt:\nHello", "notes.txtの内容:\nHello")
        ]
        for (enInput, expectedJA) in dynamicCases {
            XCTAssertEqual(
                LanguageService.japaneseFallbackText(zh: "中文", en: enInput),
                expectedJA,
                "Dynamic JA fallback mismatch for: \(enInput)"
            )
        }
    }

    // MARK: - 2. AssistantRichTextRenderer 链接检测、Markdown/裸链接/域名解析、排版与缓存

    func testNeedsUIKitLinkTextViewDetection() {
        XCTAssertTrue(StreamingMarkdownView.needsUIKitLinkTextView("请访问 https://swift.org"))
        XCTAssertTrue(StreamingMarkdownView.needsUIKitLinkTextView("旧地址 HTTP://example.com"))
        XCTAssertTrue(StreamingMarkdownView.needsUIKitLinkTextView("网站 WWW.apple.com"))
        XCTAssertFalse(StreamingMarkdownView.needsUIKitLinkTextView("纯文本内容没有任何网址"))
        XCTAssertFalse(StreamingMarkdownView.needsUIKitLinkTextView("ftp://files.example.com"))
    }

    func testAttributedTextRendersAllBlockKindsAndTypographyIndents() throws {
        let blocks: [AssistantTextBlock] = [
            AssistantTextBlock(id: 0, kind: .heading("一级标题", level: 1)),
            AssistantTextBlock(id: 1, kind: .heading("二级标题", level: 2)),
            AssistantTextBlock(id: 2, kind: .paragraph("导语：", isLead: true)),
            AssistantTextBlock(id: 3, kind: .paragraph("正文内容", isLead: false)),
            AssistantTextBlock(id: 4, kind: .numbered("1", "第一项")),
            AssistantTextBlock(id: 5, kind: .bullet("无序项")),
            AssistantTextBlock(id: 6, kind: .codeBlock("let x = 1"))
        ]

        let attr = SelectableAssistantTextView.attributedText(from: blocks)
        let full = attr.string as NSString
        XCTAssertEqual(attr.string, "一级标题\n二级标题\n导语：\n正文内容\n1. 第一项\n• 无序项\nlet x = 1")

        // H1 = 17pt，首块段前距为 0；H2 = 15.5pt，后续标题段前距为 10
        let h1Font = try XCTUnwrap(attr.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        let h1Para = try XCTUnwrap(attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(h1Font.pointSize, 17, accuracy: 0.01)
        XCTAssertEqual(h1Para.paragraphSpacingBefore, 0, accuracy: 0.01)

        let h2Range = full.range(of: "二级标题")
        let h2Font = try XCTUnwrap(attr.attribute(.font, at: h2Range.location, effectiveRange: nil) as? UIFont)
        let h2Para = try XCTUnwrap(attr.attribute(.paragraphStyle, at: h2Range.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(h2Font.pointSize, 15.5, accuracy: 0.01)
        XCTAssertEqual(h2Para.paragraphSpacingBefore, 10, accuracy: 0.01)

        // 编号项 headIndent=20，圆点项 headIndent=18，代码块 12pt
        let numRange = full.range(of: "1. 第一项")
        let numPara = try XCTUnwrap(attr.attribute(.paragraphStyle, at: numRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(numPara.headIndent, 20, accuracy: 0.01)

        let bulletRange = full.range(of: "• 无序项")
        let bulletPara = try XCTUnwrap(attr.attribute(.paragraphStyle, at: bulletRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(bulletPara.headIndent, 18, accuracy: 0.01)

        let codeRange = full.range(of: "let x = 1")
        let codeFont = try XCTUnwrap(attr.attribute(.font, at: codeRange.location, effectiveRange: nil) as? UIFont)
        XCTAssertEqual(codeFont.pointSize, 12, accuracy: 0.01)
    }

    func testRichTextLinksMarkdownRawURLTrailingPunctuationAndURLAsLabelRegression() {
        let content = """
        查看 [Swift官网](https://swift.org/docs) 和 [大写协议](HTTPS://APPLE.COM/ios)，以及回归链接 [https://display.example](https://real-target.example/doc)。
        裸链接在句末 https://example.com/news. 中文逗号 https://example.com/cn，域名 WWW.openai.com/research! 邮箱不应误链 user@www.mail.test。
        """
        let blocks = AssistantTextBlock.parse(content)
        let attr = SelectableAssistantTextView.attributedText(from: blocks)
        let text = attr.string as NSString

        func linkAt(_ substring: String) -> URL? {
            let range = text.range(of: substring)
            guard range.location != NSNotFound else { return nil }
            return attr.attribute(.link, at: range.location, effectiveRange: nil) as? URL
        }

        // 1) Markdown 链接语法被替换为可见标签且挂载正确 URL
        XCTAssertFalse(attr.string.contains("[Swift官网]"))
        XCTAssertEqual(linkAt("Swift官网")?.absoluteString, "https://swift.org/docs")
        XCTAssertEqual(linkAt("大写协议")?.absoluteString, "HTTPS://APPLE.COM/ios")

        // 2) 回归测试：Markdown 标签本身为 URL 时，applyRawURLLinks 严禁覆盖原本目标 URL！
        XCTAssertEqual(
            linkAt("https://display.example")?.absoluteString,
            "https://real-target.example/doc",
            "Raw URL pass must not clobber existing markdown link target"
        )

        // 3) 回归测试：句末英文标点与中文标点不得混入裸链接和裸域名 URL
        XCTAssertEqual(linkAt("https://example.com/news")?.absoluteString, "https://example.com/news")
        let trailingDotRange = text.range(of: "https://example.com/news.")
        XCTAssertNil(attr.attribute(.link, at: trailingDotRange.location + trailingDotRange.length - 1, effectiveRange: nil))

        XCTAssertEqual(linkAt("https://example.com/cn")?.absoluteString, "https://example.com/cn")
        XCTAssertEqual(linkAt("WWW.openai.com/research")?.absoluteString, "https://WWW.openai.com/research")
        let trailingBangRange = text.range(of: "WWW.openai.com/research!")
        XCTAssertNil(attr.attribute(.link, at: trailingBangRange.location + trailingBangRange.length - 1, effectiveRange: nil))

        // 4) 邮箱中的 @www. 不得误判为独立域名链接
        XCTAssertNil(linkAt("www.mail.test"))
    }

    func testAssistantRenderedTextCacheHitMissAndNonFiniteWidthSafety() {
        let id1 = UUID()
        let id2 = UUID()
        var computeCount = 0

        let first = AssistantRenderedTextCache.attributedText(for: id1, content: "缓存文本") {
            computeCount += 1
            return NSAttributedString(string: "缓存文本")
        }
        let second = AssistantRenderedTextCache.attributedText(for: id1, content: "缓存文本") {
            computeCount += 1
            return NSAttributedString(string: "不应重新构造")
        }
        XCTAssertEqual(computeCount, 1)
        XCTAssertEqual(first.string, second.string)

        // 不同 renderID 独立缓存
        _ = AssistantRenderedTextCache.attributedText(for: id2, content: "缓存文本") {
            computeCount += 1
            return NSAttributedString(string: "缓存文本")
        }
        XCTAssertEqual(computeCount, 2)

        // 尺寸缓存按 kind + roundedWidth 隔离，且非有限宽度（NaN / Inf）安全不崩溃
        let measured = CGSize(width: 320, height: 88)
        AssistantRenderedTextCache.storeSize(measured, for: .label, renderID: id1, content: "缓存文本", width: 320.2)
        XCTAssertEqual(
            AssistantRenderedTextCache.size(for: .label, renderID: id1, content: "缓存文本", width: 320.4),
            measured
        )
        XCTAssertNil(
            AssistantRenderedTextCache.size(for: .textView, renderID: id1, content: "缓存文本", width: 320.0)
        )

        AssistantRenderedTextCache.storeSize(CGSize(width: 0, height: 0), for: .label, renderID: id1, content: "nan", width: .nan)
        XCTAssertNotNil(AssistantRenderedTextCache.size(for: .label, renderID: id1, content: "nan", width: .infinity))

        // 回归测试：有限但超 Int.max 的极端宽度（greatestFiniteMagnitude / -greatestFiniteMagnitude）不得整数溢出崩溃
        let hugeMeasured = CGSize(width: 100, height: 20)
        AssistantRenderedTextCache.storeSize(hugeMeasured, for: .label, renderID: id1, content: "huge", width: .greatestFiniteMagnitude)
        XCTAssertEqual(
            AssistantRenderedTextCache.size(for: .label, renderID: id1, content: "huge", width: .greatestFiniteMagnitude),
            hugeMeasured
        )
        AssistantRenderedTextCache.storeSize(hugeMeasured, for: .label, renderID: id1, content: "negHuge", width: -.greatestFiniteMagnitude)
        XCTAssertEqual(
            AssistantRenderedTextCache.size(for: .label, renderID: id1, content: "negHuge", width: -.greatestFiniteMagnitude),
            hugeMeasured
        )
    }

    func testRichTextLinksBalancedParenthesesQuotesAndChineseTerminalPunctuationRegression() {
        let content = """
        维基链接 [Swift语言](https://en.wikipedia.org/wiki/Swift_(programming_language)) 无残余括号；
        括号包裹裸链 (https://en.wikipedia.org/wiki/Swift_(programming_language))。
        引号包裹 "https://example.com/quoted"，中文叹号 https://example.com/bang！中文问号 https://example.com/ask？中文冒号 https://example.com/colon：结束。
        """
        let blocks = AssistantTextBlock.parse(content)
        let attr = SelectableAssistantTextView.attributedText(from: blocks)
        let text = attr.string as NSString

        func linkAt(_ substring: String) -> URL? {
            let range = text.range(of: substring)
            guard range.location != NSNotFound else { return nil }
            return attr.attribute(.link, at: range.location, effectiveRange: nil) as? URL
        }

        // 1) Markdown 链接含平衡括号：完整保留目标 URL 且无残余右括号
        XCTAssertFalse(attr.string.contains("Swift语言)"))
        XCTAssertEqual(
            linkAt("Swift语言")?.absoluteString,
            "https://en.wikipedia.org/wiki/Swift_(programming_language)"
        )

        // 2) 外层括号包裹含内部平衡括号的裸链接：只剥外层 ")"，保留内部平衡 "(programming_language)"
        XCTAssertEqual(
            linkAt("https://en.wikipedia.org/wiki/Swift_(programming_language)")?.absoluteString,
            "https://en.wikipedia.org/wiki/Swift_(programming_language)"
        )
        let wrappedRange = text.range(of: "(https://en.wikipedia.org/wiki/Swift_(programming_language))")
        XCTAssertNotEqual(wrappedRange.location, NSNotFound)
        XCTAssertNil(attr.attribute(.link, at: wrappedRange.location + wrappedRange.length - 1, effectiveRange: nil))

        // 3) 英文引号与中文句末标点（！ / ？ / ：）不混入 URL
        XCTAssertEqual(linkAt("https://example.com/quoted")?.absoluteString, "https://example.com/quoted")
        XCTAssertEqual(linkAt("https://example.com/bang")?.absoluteString, "https://example.com/bang")
        XCTAssertEqual(linkAt("https://example.com/ask")?.absoluteString, "https://example.com/ask")
        XCTAssertEqual(linkAt("https://example.com/colon")?.absoluteString, "https://example.com/colon")
    }
}
