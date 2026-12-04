import Foundation
import PhoneClawCore

// MARK: - 主工程 PromptLocale 语言上下文适配

extension PromptLocale {
    static var current: PromptLocale {
        let ctx = LanguageService.shared.current
        if ctx.isJapanese { return .ja }
        return ctx.isChinese ? .zhHans : .en
    }
}
