import Foundation
import PhoneClawCore

// `ChatMessage`、`ChatSessionSummary` 与 `LiteRTMemoryGuardError` 权威模型已下沉至 `PhoneClawCore`，
// 通过同模块类型别名让主工程所有文件无需逐一添加导入即可无缝共享同一套强类型契约。
typealias ChatMessage = PhoneClawCore.ChatMessage
typealias ChatSessionSummary = PhoneClawCore.ChatSessionSummary
typealias ChatSessionRecord = PhoneClawCore.ChatSessionRecord
typealias LiteRTMemoryGuardError = PhoneClawCore.LiteRTMemoryGuardError
