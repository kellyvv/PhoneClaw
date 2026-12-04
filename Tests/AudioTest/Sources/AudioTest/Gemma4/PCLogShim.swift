import Foundation
import os

/// AudioTest 独立包内联日志垫片，使迁入的 Gemma4 MLX 模块无需依赖主工程即可编译。
enum PCLog {
    private static let debugLogger = Logger(subsystem: "PhoneClaw.AudioTest", category: "Gemma4")

    static func debug(_ message: String) {
        debugLogger.debug("\(message, privacy: .public)")
    }
}
