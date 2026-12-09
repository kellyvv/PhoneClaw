import Foundation

// MARK: - ModelPaths
//
// 通用模型存储根路径：Documents/models/。

enum ModelPaths {
    private static let overrideLock = NSLock()
    private static var _documentsRootOverride: URL?

    static var documentsRootOverride: URL? {
        get { overrideLock.withLock { _documentsRootOverride } }
        set { overrideLock.withLock { _documentsRootOverride = newValue } }
    }

    static func documentsRoot() -> URL {
        if let override = documentsRootOverride {
            return override
        }
        let documentsPath = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first!
        return documentsPath.appendingPathComponent("models", isDirectory: true)
    }
}
