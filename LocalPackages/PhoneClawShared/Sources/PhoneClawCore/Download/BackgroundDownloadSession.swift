import Foundation
import os

struct BackgroundDownloadResult: Sendable {
    let fileURL: URL?
    let response: HTTPURLResponse
}

enum BackgroundDownloadError: Error {
    case cancelled(resumeData: Data?)
    case failed(Error, resumeData: Data?)
    case missingDownloadedFile
    case invalidResponse

    var resumeData: Data? {
        switch self {
        case .cancelled(let resumeData), .failed(_, let resumeData):
            return resumeData
        case .missingDownloadedFile, .invalidResponse:
            return nil
        }
    }

    var underlyingError: Error? {
        switch self {
        case .failed(let error, _):
            return error
        case .cancelled, .missingDownloadedFile, .invalidResponse:
            return nil
        }
    }

    var isCancellation: Bool {
        if case .cancelled = self { return true }
        return false
    }
}

public struct BackgroundDownloadTaskContext: Codable, Sendable, Equatable {
    private static let prefix = "phoneclaw-bg-download:"

    public let schemaVersion: Int
    public let assetID: String
    public let relativePath: String
    public let sourceLabel: String
    public let sourceURL: URL
    public let partialFilePath: String
    public let resumeDataFilePath: String
    public let manifestFilePath: String?
    public let rangeOffset: Int64
    public let usesResumeData: Bool

    public init(
        schemaVersion: Int = 1,
        assetID: String,
        relativePath: String,
        sourceLabel: String,
        sourceURL: URL,
        partialFilePath: String,
        resumeDataFilePath: String,
        manifestFilePath: String?,
        rangeOffset: Int64 = 0,
        usesResumeData: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.assetID = assetID
        self.relativePath = relativePath
        self.sourceLabel = sourceLabel
        self.sourceURL = sourceURL
        self.partialFilePath = partialFilePath
        self.resumeDataFilePath = resumeDataFilePath
        self.manifestFilePath = manifestFilePath
        self.rangeOffset = rangeOffset
        self.usesResumeData = usesResumeData
    }

    public var taskDescription: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return Self.prefix + data.base64EncodedString()
    }

    public static func decode(from taskDescription: String?) -> BackgroundDownloadTaskContext? {
        guard let taskDescription,
              taskDescription.hasPrefix(prefix) else { return nil }
        let encoded = String(taskDescription.dropFirst(prefix.count))
        guard let data = Data(base64Encoded: encoded),
              let context = try? JSONDecoder().decode(Self.self, from: data),
              context.schemaVersion == 1 else {
            return nil
        }
        return context
    }

    public var partialFileURL: URL {
        URL(fileURLWithPath: partialFilePath)
    }

    public var resumeDataFileURL: URL {
        URL(fileURLWithPath: resumeDataFilePath)
    }

    public var manifestFileURL: URL? {
        manifestFilePath.map { URL(fileURLWithPath: $0) }
    }
}

public final class BackgroundDownloadSession: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = BackgroundDownloadSession()

    private static let logger = Logger(subsystem: "PhoneClaw", category: "Downloader")
    private static let logHandlerLock = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    public static func setLogHandler(_ handler: (@Sendable (String) -> Void)?) {
        logHandlerLock.withLock { $0 = handler }
    }

    private static func currentLogHandler() -> (@Sendable (String) -> Void)? {
        logHandlerLock.withLock { $0 }
    }

    internal static func logDebug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
        currentLogHandler()?(message)
    }

    internal static func logWarning(_ event: String, detail: String) {
        let formatted = "[\(event)] \(detail)"
        logger.warning("\(formatted, privacy: .public)")
        currentLogHandler()?(formatted)
    }

    private let stateQueue = DispatchQueue(label: "com.phoneclaw.background-downloads.state")
    private let customConfiguration: URLSessionConfiguration?
    private var transfers: [Int: BackgroundTransfer] = [:]
    private var manifestRootPaths: Set<String> = []
    private var backgroundCompletionHandlers: [String: () -> Void] = [:]

    private lazy var session: URLSession = {
        let configuration: URLSessionConfiguration
        if let customConfiguration {
            configuration = customConfiguration
        } else if Bundle.main.bundleURL.pathExtension == "app" {
            let bundleID = Bundle.main.bundleIdentifier ?? "com.phoneclaw.app"
            configuration = URLSessionConfiguration.background(withIdentifier: "\(bundleID).background-downloads")
            configuration.sessionSendsLaunchEvents = true
            configuration.isDiscretionary = false
        } else {
            configuration = .ephemeral
        }
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60 * 12
        configuration.allowsConstrainedNetworkAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    public init(configuration: URLSessionConfiguration? = nil) {
        self.customConfiguration = configuration
        super.init()
    }

    public func invalidateAndCancel() {
        session.invalidateAndCancel()
    }

    public func registerManifestRoot(_ rootDirectory: URL) {
        let standardizedPath = rootDirectory.standardizedFileURL.path
        stateQueue.async {
            self.manifestRootPaths.insert(standardizedPath)
        }
        _ = session
    }

    public func cancelOrphanedTasks() {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.stateQueue.async {
                let activeTaskIDs = Set(self.transfers.keys)
                let manifestRootPaths = self.manifestRootPaths
                for task in tasks where !activeTaskIDs.contains(task.taskIdentifier) {
                    if self.rehydrationContext(for: task, manifestRootPaths: manifestRootPaths) != nil {
                        Self.logDebug("[Download] preserving rehydratable background task \(task.taskIdentifier)")
                        continue
                    }
                    Self.logDebug("[Download] cancelling orphaned background task \(task.taskIdentifier)")
                    task.cancel()
                }
            }
        }
    }

    internal func start(
        request: URLRequest,
        resumeData: Data?,
        context: BackgroundDownloadTaskContext,
        progress: @escaping @Sendable (_ bytesWritten: Int64, _ totalBytesExpected: Int64) -> Void
    ) -> BackgroundDownloadTaskHandle {
        let task: URLSessionDownloadTask
        if let resumeData, !resumeData.isEmpty {
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            task = session.downloadTask(with: request)
        }
        task.taskDescription = context.taskDescription ?? request.url?.absoluteString

        let box = BackgroundDownloadResultBox()
        let transfer = BackgroundTransfer(task: task, resultBox: box, progress: progress)
        stateQueue.sync {
            transfers[task.taskIdentifier] = transfer
        }
        task.resume()
        return BackgroundDownloadTaskHandle(
            taskIdentifier: task.taskIdentifier,
            session: self,
            resultBox: box
        )
    }

    public func setBackgroundCompletionHandler(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        stateQueue.async {
            self.backgroundCompletionHandlers[identifier] = completionHandler
        }
        _ = session
    }

    internal func cancel(taskIdentifier: Int) {
        let transfer = stateQueue.sync {
            transfers[taskIdentifier]
        }
        transfer?.task.cancel { resumeData in
            transfer?.resultBox.finish(.failure(BackgroundDownloadError.cancelled(resumeData: resumeData)))
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let transfer = stateQueue.sync {
            transfers[downloadTask.taskIdentifier]
        }
        transfer?.progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let transfer = stateQueue.sync {
            transfers[downloadTask.taskIdentifier]
        }
        guard let transfer else {
            guard storeColdDownloadedFile(from: location, for: downloadTask) else {
                Self.logWarning(
                    "background_download_unclaimed_file",
                    detail: "task_id=\(downloadTask.taskIdentifier)"
                )
                return
            }
            return
        }

        do {
            let destination = try makeTemporaryDownloadURL()
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                try FileManager.default.copyItem(at: location, to: destination)
            }
            stateQueue.sync {
                transfer.fileURL = destination
            }
        } catch {
            transfer.resultBox.finish(.failure(BackgroundDownloadError.failed(error, resumeData: nil)))
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let transfer = stateQueue.sync {
            transfers.removeValue(forKey: task.taskIdentifier)
        }
        guard let transfer else {
            handleColdTaskCompletion(task: task, error: error)
            return
        }

        if let error {
            let nsError = error as NSError
            let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                transfer.resultBox.finish(.failure(BackgroundDownloadError.cancelled(resumeData: resumeData)))
            } else {
                transfer.resultBox.finish(.failure(BackgroundDownloadError.failed(error, resumeData: resumeData)))
            }
            return
        }

        guard let response = task.response as? HTTPURLResponse else {
            transfer.resultBox.finish(.failure(BackgroundDownloadError.invalidResponse))
            return
        }
        guard transfer.fileURL != nil else {
            transfer.resultBox.finish(.failure(BackgroundDownloadError.missingDownloadedFile))
            return
        }
        transfer.resultBox.finish(.success(BackgroundDownloadResult(fileURL: transfer.fileURL, response: response)))
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = stateQueue.sync {
            backgroundCompletionHandlers.removeValue(forKey: session.configuration.identifier ?? "")
        }
        guard let handler else { return }
        DispatchQueue.main.async {
            handler()
        }
    }

    private func makeTemporaryDownloadURL() throws -> URL {
        let directory = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("BackgroundDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var mutableDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDirectory.setResourceValues(values)
        return directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
    }

    private func handleColdTaskCompletion(task: URLSessionTask, error: Error?) {
        guard let error else {
            Self.logDebug("[Download] rehydrated background task completed task_id=\(task.taskIdentifier)")
            return
        }

        let nsError = error as NSError
        guard let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
              !resumeData.isEmpty,
              let context = rehydrationContext(for: task) else {
            Self.logWarning(
                "background_download_unclaimed_error",
                detail: "task_id=\(task.taskIdentifier) error=\(error.localizedDescription)"
            )
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: context.resumeDataFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try resumeData.write(to: context.resumeDataFileURL, options: [.atomic])
            Self.logDebug("[Download] preserved cold resumeData task_id=\(task.taskIdentifier) asset=\(context.assetID) file=\(context.relativePath)")
        } catch {
            Self.logWarning(
                "background_download_resumeData_preserve_failed",
                detail: "task_id=\(task.taskIdentifier) error=\(error.localizedDescription)"
            )
        }
    }

    public func rehydrateColdCompletedFile(
        from location: URL,
        context: BackgroundDownloadTaskContext,
        statusCode: Int?
    ) throws {
        try FileManager.default.createDirectory(
            at: context.partialFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if context.rangeOffset > 0, !context.usesResumeData {
            guard let statusCode else {
                throw DownloadFailure.invalidResponse("Missing HTTP status for cold range rehydration")
            }
            if statusCode == 200 {
                try? FileManager.default.removeItem(at: context.partialFileURL)
                do {
                    try FileManager.default.moveItem(at: location, to: context.partialFileURL)
                } catch {
                    try FileManager.default.copyItem(at: location, to: context.partialFileURL)
                }
                try? FileManager.default.removeItem(at: location)
            } else {
                if statusCode != 206 {
                    throw DownloadFailure.httpStatus(statusCode)
                }
                guard FileManager.default.fileExists(atPath: context.partialFileURL.path) else {
                    throw DownloadFailure.fileSystem("Missing partial file for cold range rehydration")
                }
                let partialBytes = fileSize(context.partialFileURL)
                guard partialBytes == context.rangeOffset else {
                    throw DownloadFailure.fileSystem("Cold range rehydration offset mismatch: partial=\(partialBytes) range=\(context.rangeOffset)")
                }
                try appendColdDownloadedFile(location, to: context.partialFileURL)
                try? FileManager.default.removeItem(at: location)
            }
        } else {
            try? FileManager.default.removeItem(at: context.partialFileURL)
            do {
                try FileManager.default.moveItem(at: location, to: context.partialFileURL)
            } catch {
                try FileManager.default.copyItem(at: location, to: context.partialFileURL)
            }
            try? FileManager.default.removeItem(at: location)
        }
        try updateManifestForColdDownload(context: context)
    }

    private func storeColdDownloadedFile(from location: URL, for task: URLSessionTask) -> Bool {
        guard let context = rehydrationContext(for: task) else { return false }

        do {
            let statusCode = (task.response as? HTTPURLResponse)?.statusCode
            try rehydrateColdCompletedFile(from: location, context: context, statusCode: statusCode)
            Self.logDebug("[Download] rehydrated background file task_id=\(task.taskIdentifier) asset=\(context.assetID) file=\(context.relativePath)")
            return true
        } catch {
            Self.logWarning(
                "background_download_rehydrate_failed",
                detail: "task_id=\(task.taskIdentifier) error=\(error.localizedDescription)"
            )
            return false
        }
    }

    private func rehydrationContext(for task: URLSessionTask) -> BackgroundDownloadTaskContext? {
        let roots = stateQueue.sync { manifestRootPaths }
        return rehydrationContext(for: task, manifestRootPaths: roots)
    }

    private func rehydrationContext(
        for task: URLSessionTask,
        manifestRootPaths: Set<String>
    ) -> BackgroundDownloadTaskContext? {
        if let context = BackgroundDownloadTaskContext.decode(from: task.taskDescription) {
            return context
        }
        guard let sourceURL = taskSourceURL(task) else { return nil }
        return inferContext(
            for: sourceURL,
            manifestRootPaths: manifestRootPaths,
            rangeOffset: taskRangeOffset(task)
        )
    }

    private func taskSourceURL(_ task: URLSessionTask) -> URL? {
        if let url = task.originalRequest?.url ?? task.currentRequest?.url {
            return url
        }
        guard let description = task.taskDescription else { return nil }
        return URL(string: description)
    }

    private func taskRangeOffset(_ task: URLSessionTask) -> Int64 {
        let request = task.originalRequest ?? task.currentRequest
        guard let range = request?.value(forHTTPHeaderField: "Range"),
              range.hasPrefix("bytes="),
              let dash = range.firstIndex(of: "-") else {
            return 0
        }
        let start = range.index(range.startIndex, offsetBy: "bytes=".count)
        return Int64(range[start..<dash]) ?? 0
    }

    private func inferContext(
        for sourceURL: URL,
        manifestRootPaths: Set<String>,
        rangeOffset: Int64
    ) -> BackgroundDownloadTaskContext? {
        let fileManager = FileManager.default
        for rootPath in manifestRootPaths {
            let root = URL(fileURLWithPath: rootPath, isDirectory: true)
            let downloadsRoot = root.appendingPathComponent(DownloadManifestStore.workspaceDirectoryName, isDirectory: true)
            guard let assetDirectories = try? fileManager.contentsOfDirectory(
                at: downloadsRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for assetDirectory in assetDirectories {
                guard (try? assetDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    continue
                }
                let manifestURL = assetDirectory.appendingPathComponent(DownloadManifestStore.manifestFileName)
                guard let data = try? Data(contentsOf: manifestURL),
                      let manifest = try? JSONDecoder.downloadManifestDecoder.decode(DownloadManifest.self, from: data) else {
                    continue
                }

                for file in manifest.files where file.state != .complete {
                    guard file.metadata?.sourceURL == sourceURL else { continue }
                    let partialURL = assetDirectory
                        .appendingPathComponent(file.relativePath, isDirectory: false)
                        .appendingPathExtension("part")
                    let resumeDataURL = assetDirectory
                        .appendingPathComponent(file.relativePath, isDirectory: false)
                        .appendingPathExtension("resumeData")
                    return BackgroundDownloadTaskContext(
                        assetID: manifest.assetID,
                        relativePath: file.relativePath,
                        sourceLabel: file.selectedSourceLabel ?? sourceURL.host ?? "unknown",
                        sourceURL: sourceURL,
                        partialFilePath: partialURL.path,
                        resumeDataFilePath: resumeDataURL.path,
                        manifestFilePath: manifestURL.path,
                        rangeOffset: rangeOffset,
                        usesResumeData: false
                    )
                }
            }
        }
        return nil
    }

    private func updateManifestForColdDownload(
        context: BackgroundDownloadTaskContext
    ) throws {
        guard let manifestURL = context.manifestFileURL,
              FileManager.default.fileExists(atPath: manifestURL.path) else {
            return
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder.downloadManifestDecoder.decode(DownloadManifest.self, from: data)
        let downloadedBytes = fileSize(context.partialFileURL)
        let files = manifest.files.map { file -> DownloadManifestFile in
            guard file.relativePath == context.relativePath else { return file }
            let metadata = file.metadata ?? DownloadFileMetadata(
                sourceURL: context.sourceURL,
                sourceHost: context.sourceURL.host,
                contentLength: file.expectedBytes,
                updatedAt: Date()
            )
            return DownloadManifestFile(
                relativePath: file.relativePath,
                state: .paused,
                downloadedBytes: max(downloadedBytes, file.downloadedBytes),
                expectedBytes: file.expectedBytes ?? metadata.contentLength,
                selectedSourceLabel: file.selectedSourceLabel ?? context.sourceLabel,
                metadata: metadata
            )
        }
        let updated = DownloadManifest(
            schemaVersion: manifest.schemaVersion,
            assetID: manifest.assetID,
            createdAt: manifest.createdAt,
            updatedAt: Date(),
            files: files
        )
        let encoded = try JSONEncoder.downloadManifestEncoder.encode(updated)
        try encoded.write(to: manifestURL, options: [.atomic])
    }

    private func appendColdDownloadedFile(_ sourceURL: URL, to destinationURL: URL) throws {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destinationURL)
        defer { try? output.close() }
        try output.seekToEnd()

        while true {
            let data = try input.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            try output.write(contentsOf: data)
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attrs[.size] as? Int64) ?? 0
    }
}

final class BackgroundDownloadTaskHandle {
    private let taskIdentifier: Int
    private unowned let session: BackgroundDownloadSession
    private let resultBox: BackgroundDownloadResultBox

    internal init(
        taskIdentifier: Int,
        session: BackgroundDownloadSession,
        resultBox: BackgroundDownloadResultBox
    ) {
        self.taskIdentifier = taskIdentifier
        self.session = session
        self.resultBox = resultBox
    }

    func wait() async throws -> BackgroundDownloadResult {
        try await withTaskCancellationHandler {
            try await resultBox.wait()
        } onCancel: {
            session.cancel(taskIdentifier: taskIdentifier)
        }
    }
}

private final class BackgroundTransfer {
    let task: URLSessionDownloadTask
    let resultBox: BackgroundDownloadResultBox
    let progress: @Sendable (_ bytesWritten: Int64, _ totalBytesExpected: Int64) -> Void
    var fileURL: URL?

    init(
        task: URLSessionDownloadTask,
        resultBox: BackgroundDownloadResultBox,
        progress: @escaping @Sendable (_ bytesWritten: Int64, _ totalBytesExpected: Int64) -> Void
    ) {
        self.task = task
        self.resultBox = resultBox
        self.progress = progress
    }
}

final class BackgroundDownloadResultBox {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BackgroundDownloadResult, Error>?
    private var result: Result<BackgroundDownloadResult, Error>?

    func wait() async throws -> BackgroundDownloadResult {
        try await withCheckedThrowingContinuation { continuation in
            var resultToResume: Result<BackgroundDownloadResult, Error>?
            lock.lock()
            if let result {
                resultToResume = result
            } else {
                self.continuation = continuation
            }
            lock.unlock()

            if let resultToResume {
                continuation.resume(with: resultToResume)
            }
        }
    }

    func finish(_ result: Result<BackgroundDownloadResult, Error>) {
        var continuationToResume: CheckedContinuation<BackgroundDownloadResult, Error>?
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        continuationToResume = continuation
        continuation = nil
        lock.unlock()

        continuationToResume?.resume(with: result)
    }
}
