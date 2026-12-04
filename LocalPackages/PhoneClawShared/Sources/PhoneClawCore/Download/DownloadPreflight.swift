import Foundation

public enum DownloadPreflight: Sendable {
    public static func availableCapacity(for directory: URL) throws -> Int64? {
        let values = try directory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let general = values.volumeAvailableCapacity, general > 0 {
            return Int64(general)
        }
        return values.volumeAvailableCapacityForImportantUsage
    }

    public static func validateDiskSpace(requiredBytes: Int64, at directory: URL) throws {
        guard let available = try availableCapacity(for: directory) else { return }
        guard available >= requiredBytes else {
            throw DownloadFailure.insufficientDiskSpace(required: requiredBytes, available: available)
        }
    }
}
