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
        let root: URL
        if let override = documentsRootOverride {
            root = override
        } else {
            let documentsPath = FileManager.default.urls(
                for: .documentDirectory,
                in: .userDomainMask
            ).first!
            root = documentsPath.appendingPathComponent("models", isDirectory: true)
        }
        if FileManager.default.fileExists(atPath: root.path) {
            excludeFromBackup(root)
        }
        return root
    }

    /// Creates `Documents/models/` if needed and marks it excluded from iCloud/iTunes backup
    /// (Apple iOS Data Storage Guidelines 2.2.3: large re-downloadable model weights must not be backed up).
    @discardableResult
    static func ensureDocumentsRootExcludedFromBackup() -> URL {
        let root = documentsRoot()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        excludeFromBackup(root)
        return root
    }

    static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }
}
