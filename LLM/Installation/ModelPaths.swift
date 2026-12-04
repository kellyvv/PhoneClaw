import Foundation

// MARK: - ModelPaths
//
// 通用模型存储根路径：Documents/models/。

enum ModelPaths {
    static func documentsRoot() -> URL {
        let documentsPath = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first!
        return documentsPath.appendingPathComponent("models", isDirectory: true)
    }
}
