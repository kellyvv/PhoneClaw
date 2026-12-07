import Foundation
import Compression
import zlib

// MARK: - ZipExtractor
//
// 最小化 zip 解压实现, 专为下载完成后展开 .mlmodelc.zip 类的"目录归档"使用。
//
// 为什么自己写而不用 ZIPFoundation:
//   - 我们只需要 read-only 单档解压, 不需要 ZIPFoundation 的 90% 功能 (写入、
//     update、stream-add 等).
//   - ZIPFoundation 是 ~200 KB SPM 依赖, 引一个新 package 改 pbxproj + 维护
//     版本约束, 比这 150 行代码的维护成本大。
//   - OpenBMB 的 mlmodelc.zip 实测用 STORED 方法 (compression=0x0000, 没压缩),
//     我们走 raw byte copy 即可零依赖跑通; 留个 DEFLATE 兜底走 Apple
//     `Compression.framework` 万一上游换 zip 工具时也不挂。
//
// 支持的:
//   - 单档归档解压 (extract(at:to:))
//   - STORED 方法 (method=0) — 主路径
//   - DEFLATE 方法 (method=8) — 兜底, 走 Compression.framework
//   - UTF-8 文件名 (zip 通用)
//   - 目录条目自动创建
//
// 不支持 (按需扩展):
//   - 加密
//   - Zip64 (4 GB+ 单文件 / 65535+ 条目)。OpenBMB mlmodelc.zip 远低于这条线。
//   - 增量更新 / 流式 add
//
// 安全:
//   - **拒绝相对路径逃逸** (../, 绝对路径, symlink 字段) — Zip-Slip 防御。
//     CoreML mlmodelc 内部不会有这种内容, 但下载内容来自外部 OBS, 给个 belt-and-
//     suspenders 防护。

enum ZipExtractorError: LocalizedError {
    case fileNotFound(URL)
    case invalidArchive(String)
    case unsupportedFeature(String)
    case extractionFailed(String)
    case pathTraversal(String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return "Zip archive not found: \(url.path)"
        case .invalidArchive(let reason):
            return "Invalid zip archive: \(reason)"
        case .unsupportedFeature(let what):
            return "Unsupported zip feature: \(what)"
        case .extractionFailed(let reason):
            return "Zip extraction failed: \(reason)"
        case .pathTraversal(let name):
            return "Zip entry path traversal attempt: \(name)"
        }
    }
}

enum ZipExtractor {

    /// 解压 zip 归档到目标目录。`destinationDirectory` 必须存在或可创建。
    /// 解压完成不删除源 zip — 调用方自行决定 (例如下载器删除 zip 释放磁盘)。
    static func extract(at archiveURL: URL, to destinationDirectory: URL) throws {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw ZipExtractorError.fileNotFound(archiveURL)
        }

        // 整档读到内存:
        //   优点: 实现简单 (mmap-like 随机访问), 不用流式解析 ECDR/CDH.
        //   缺点: 内存占用等于 zip 大小。
        // OpenBMB mlmodelc.zip ~1 GB, iPhone 17 Pro Max 16 GB 内存下吃得下,
        // 但 6 GB 机型 (iPhone 13/14) 上接近上限。如果将来要支持更大 zip 或者
        // 更小内存设备, 改 mmap (Data(contentsOf:url, options:.alwaysMapped))
        // 让系统按需 page in, 内存占用降到几十 MB。
        let data: Data
        do {
            data = try Data(contentsOf: archiveURL, options: .alwaysMapped)
        } catch {
            throw ZipExtractorError.invalidArchive("read failed: \(error.localizedDescription)")
        }

        let centralDirectory = try findCentralDirectory(in: data)
        let entries = try parseCentralDirectory(data: data,
                                                offset: centralDirectory.offset,
                                                count: centralDirectory.count)

        // 先对全部条目执行路径穿越 / 符号链接 / 压缩特性预校验，再落盘，防止恶意归档残留部分已解压文件。
        let canonicalDestination = destinationDirectory.standardizedFileURL
        let validatedEntries = try entries.map { entry -> (ZipEntry, URL) in
            let outURL = try validatedOutputURL(for: entry, in: canonicalDestination)
            return (entry, outURL)
        }

        let fileManager = FileManager.default
        let destinationExistedBefore = fileManager.fileExists(atPath: canonicalDestination.path)
        try fileManager.createDirectory(at: canonicalDestination, withIntermediateDirectories: true)

        var rollbackState = ExtractionRollbackState(
            fileManager: fileManager,
            destinationExistedBefore: destinationExistedBefore,
            rootDestination: canonicalDestination
        )
        do {
            for (entry, outURL) in validatedEntries {
                try extractEntry(
                    entry,
                    archiveData: data,
                    to: outURL,
                    rollbackState: &rollbackState
                )
            }
            rollbackState.commit()
        } catch {
            rollbackState.rollback()
            throw error
        }
    }

    // MARK: - End of Central Directory Record

    private struct CentralDirectoryInfo {
        let offset: Int   // 偏移到 central directory 起点
        let count: Int    // 条目数
    }

    /// 找 ECDR (End of Central Directory Record): zip 文件尾部的固定结构,
    /// signature 0x06054b50。允许末尾有 zip "comment" (变长), 所以要从尾部往前扫。
    private static func findCentralDirectory(in data: Data) throws -> CentralDirectoryInfo {
        let signature: UInt32 = 0x06054b50
        // ECDR 固定 22 字节, comment 最大 65535 字节 → 最远从末尾倒推 22 + 65535
        let maxScan = min(data.count, 22 + 0xFFFF)
        guard data.count >= 22 else {
            throw ZipExtractorError.invalidArchive("file too small to contain ECDR")
        }

        var ecdrOffset: Int?
        let scanStart = data.count - maxScan
        // 倒着扫, 找到满足 commentLen 边界的 ECDR signature，避免误命中注释中的伪签名
        for i in stride(from: data.count - 22, through: scanStart, by: -1) {
            if data.readUInt32LE(at: i) == signature {
                let commentLen = Int(data.readUInt16LE(at: i + 20))
                if i + 22 + commentLen == data.count {
                    ecdrOffset = i
                    break
                }
            }
        }
        guard let ecdr = ecdrOffset else {
            throw ZipExtractorError.invalidArchive("ECDR signature not found")
        }

        // ECDR 结构:
        //   0..3   signature (4)
        //   4..5   disk number (2)
        //   6..7   disk where CD starts (2)
        //   8..9   CD entries on this disk (2)
        //   10..11 total CD entries (2)
        //   12..15 CD size (4)
        //   16..19 CD offset (4)
        //   20..21 comment length (2)
        let totalEntries = Int(data.readUInt16LE(at: ecdr + 10))
        let cdOffset = Int(data.readUInt32LE(at: ecdr + 16))

        // Zip64 哨兵: 任何字段 = 0xFFFFFFFF 表示真实值在 zip64 ECDR 里。
        // OpenBMB mlmodelc.zip 不会触发, 但留个明确错误信息以防万一。
        if cdOffset == 0xFFFFFFFF || totalEntries == 0xFFFF {
            throw ZipExtractorError.unsupportedFeature("Zip64 (>4GB or >65535 entries)")
        }

        return CentralDirectoryInfo(offset: cdOffset, count: totalEntries)
    }

    // MARK: - Central Directory Header parsing

    private struct ZipEntry {
        let fileName: String
        let compressionMethod: UInt16   // 0=STORED, 8=DEFLATE
        let crc32: UInt32               // CDH offset 16..19 期望的解压后 IEEE CRC-32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int       // 偏移到 local file header
        let isDirectory: Bool            // 文件名以 "/" 结尾
        let isSymlink: Bool              // Unix symlink 外部属性 (0o120000)
    }

    private static func parseCentralDirectory(data: Data, offset: Int, count: Int) throws -> [ZipEntry] {
        var entries: [ZipEntry] = []
        entries.reserveCapacity(count)

        var cursor = offset
        let cdSignature: UInt32 = 0x02014b50

        for entryIdx in 0..<count {
            guard cursor + 46 <= data.count else {
                throw ZipExtractorError.invalidArchive("CDH \(entryIdx) overruns archive")
            }
            guard data.readUInt32LE(at: cursor) == cdSignature else {
                throw ZipExtractorError.invalidArchive("CDH \(entryIdx) bad signature at \(cursor)")
            }

            // CDH 结构 (节选, 全字段见 PKWARE APPNOTE.TXT):
            //   8..9   general purpose bit flag (2)
            //   10..11 compression method (2)
            //   16..19 crc-32 (4)
            //   20..23 compressed size (4)
            //   24..27 uncompressed size (4)
            //   28..29 file name length (2)
            //   30..31 extra field length (2)
            //   32..33 file comment length (2)
            //   38..41 external file attributes (4)
            //   42..45 local header offset (4)
            //   46..   file name (variable)
            let flags = data.readUInt16LE(at: cursor + 8)
            let method = data.readUInt16LE(at: cursor + 10)
            let expectedCRC32 = data.readUInt32LE(at: cursor + 16)
            let compSize = Int(data.readUInt32LE(at: cursor + 20))
            let uncompSize = Int(data.readUInt32LE(at: cursor + 24))
            let nameLen = Int(data.readUInt16LE(at: cursor + 28))
            let extraLen = Int(data.readUInt16LE(at: cursor + 30))
            let commentLen = Int(data.readUInt16LE(at: cursor + 32))
            let externalAttrs = data.readUInt32LE(at: cursor + 38)
            let localOffset = Int(data.readUInt32LE(at: cursor + 42))

            // Zip64 哨兵
            if compSize == 0xFFFFFFFF || uncompSize == 0xFFFFFFFF || localOffset == 0xFFFFFFFF {
                throw ZipExtractorError.unsupportedFeature("Zip64 size/offset in entry \(entryIdx)")
            }

            let nameStart = cursor + 46
            guard nameStart + nameLen <= data.count else {
                throw ZipExtractorError.invalidArchive("CDH \(entryIdx) name overruns archive")
            }
            let nameBytes = data.subdata(in: nameStart..<(nameStart + nameLen))
            guard let name = String(data: nameBytes, encoding: .utf8) else {
                throw ZipExtractorError.invalidArchive("CDH \(entryIdx) non-UTF8 filename")
            }

            if (flags & 0x0001) != 0 {
                throw ZipExtractorError.unsupportedFeature("encrypted entry \(name)")
            }
            let isDirectory = name.hasSuffix("/")
            if !isDirectory, method != 0, method != 8 {
                throw ZipExtractorError.unsupportedFeature("compression method \(method) on \(name)")
            }
            if method == 0, compSize != uncompSize {
                throw ZipExtractorError.invalidArchive("STORED size mismatch on \(name)")
            }

            let unixFileType = (externalAttrs >> 16) & 0o170000
            let isSymlink = unixFileType == 0o120000

            entries.append(ZipEntry(
                fileName: name,
                compressionMethod: method,
                crc32: expectedCRC32,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset,
                isDirectory: isDirectory,
                isSymlink: isSymlink
            ))

            cursor = nameStart + nameLen + extraLen + commentLen
        }

        return entries
    }

    // MARK: - Per-entry extraction

    private static func validatedOutputURL(for entry: ZipEntry, in canonicalDestination: URL) throws -> URL {
        // Zip-Slip 防御: 拒绝符号链接、空路径、NUL 字节、绝对路径、反斜杠、包含 ".." 的路径以及规范化后逃逸出目标目录的路径。
        if entry.isSymlink
            || entry.fileName.isEmpty
            || entry.fileName.contains("\0")
            || entry.fileName.hasPrefix("/")
            || entry.fileName.contains("\\")
            || entry.fileName.split(separator: "/").contains(where: { $0 == ".." }) {
            throw ZipExtractorError.pathTraversal(entry.fileName)
        }

        let outURL = canonicalDestination
            .appendingPathComponent(entry.fileName)
            .standardizedFileURL
        let destPath = canonicalDestination.path
        let destPrefix = destPath.hasSuffix("/") ? destPath : destPath + "/"
        guard outURL.path.hasPrefix(destPrefix) else {
            throw ZipExtractorError.pathTraversal(entry.fileName)
        }
        return outURL
    }

    static func crc32Checksum(of data: Data) -> UInt32 {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return 0
            }
            var crc = zlib.crc32(0, nil, 0)
            var offset = 0
            let total = rawBuffer.count
            let maxChunk = Int(Int32.max)
            while offset < total {
                let chunk = min(total - offset, maxChunk)
                crc = zlib.crc32(crc, base.advanced(by: offset), uInt(chunk))
                offset += chunk
            }
            return UInt32(truncatingIfNeeded: crc)
        }
    }

    private struct ExtractionRollbackState {
        let fileManager: FileManager
        let destinationExistedBefore: Bool
        let rootDestination: URL
        private var createdPaths: [URL] = []
        private var createdPathSet: Set<String> = []
        private var backedUpFiles: [(original: URL, backup: URL)] = []
        private var backedUpPathSet: Set<String> = []
        private var backupDirectory: URL?

        init(fileManager: FileManager, destinationExistedBefore: Bool, rootDestination: URL) {
            self.fileManager = fileManager
            self.destinationExistedBefore = destinationExistedBefore
            self.rootDestination = rootDestination
        }

        mutating func recordCreated(_ url: URL) {
            let standardized = url.standardizedFileURL
            guard !backedUpPathSet.contains(standardized.path),
                  createdPathSet.insert(standardized.path).inserted else {
                return
            }
            createdPaths.append(standardized)
        }

        mutating func recordCreatedDirectories(_ urls: [URL]) {
            for url in urls {
                recordCreated(url)
            }
        }

        mutating func backupExistingFileIfNeeded(at url: URL) throws {
            let standardized = url.standardizedFileURL
            let path = standardized.path
            guard fileManager.fileExists(atPath: path),
                  !createdPathSet.contains(path),
                  !backedUpPathSet.contains(path) else {
                return
            }
            let backupDir = try ensureBackupDirectory()
            let backupURL = backupDir.appendingPathComponent(UUID().uuidString)
            try fileManager.moveItem(at: standardized, to: backupURL)
            backedUpPathSet.insert(path)
            backedUpFiles.append((original: standardized, backup: backupURL))
        }

        func commit() {
            if let backupDirectory {
                try? fileManager.removeItem(at: backupDirectory)
            }
        }

        func rollback() {
            for url in createdPaths.reversed() {
                try? fileManager.removeItem(at: url)
            }
            for item in backedUpFiles.reversed() {
                try? fileManager.removeItem(at: item.original)
                try? fileManager.moveItem(at: item.backup, to: item.original)
            }
            if let backupDirectory {
                try? fileManager.removeItem(at: backupDirectory)
            }
            if !destinationExistedBefore {
                try? fileManager.removeItem(at: rootDestination)
            }
        }

        private mutating func ensureBackupDirectory() throws -> URL {
            if let backupDirectory {
                return backupDirectory
            }
            let siblingCandidate = rootDestination
                .deletingLastPathComponent()
                .appendingPathComponent(".phoneclaw-zip-backup-\(UUID().uuidString)", isDirectory: true)
            do {
                try fileManager.createDirectory(at: siblingCandidate, withIntermediateDirectories: true)
                backupDirectory = siblingCandidate
                return siblingCandidate
            } catch {
                let fallback = fileManager.temporaryDirectory
                    .appendingPathComponent("phoneclaw-zip-backup-\(UUID().uuidString)", isDirectory: true)
                try fileManager.createDirectory(at: fallback, withIntermediateDirectories: true)
                backupDirectory = fallback
                return fallback
            }
        }
    }

    private static func missingAncestorDirectories(
        of directory: URL,
        stoppingAt root: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        var missing: [URL] = []
        var current = directory.standardizedFileURL
        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        while current.path != rootPath && current.path.hasPrefix(rootPrefix) {
            if fileManager.fileExists(atPath: current.path) {
                break
            }
            missing.append(current)
            current = current.deletingLastPathComponent().standardizedFileURL
        }
        return missing.reversed()
    }

    private static func extractEntry(
        _ entry: ZipEntry,
        archiveData: Data,
        to outURL: URL,
        rollbackState: inout ExtractionRollbackState
    ) throws {
        let fileManager = rollbackState.fileManager
        if entry.isDirectory {
            let missingDirs = missingAncestorDirectories(
                of: outURL,
                stoppingAt: rollbackState.rootDestination,
                fileManager: fileManager
            )
            try fileManager.createDirectory(at: outURL, withIntermediateDirectories: true)
            rollbackState.recordCreatedDirectories(missingDirs)
            return
        }

        // 文件: 找 local file header → 跳过其 name/extra 字段 → 拿数据区
        //
        // LFH 结构:
        //   0..3   signature 0x04034b50
        //   4..5   version needed (2)
        //   6..7   flags (2)
        //   8..9   compression method (2)
        //   10..13 mod time + date (4)
        //   14..17 CRC32 (4)
        //   18..21 compressed size (4)
        //   22..25 uncompressed size (4)
        //   26..27 file name length (2)
        //   28..29 extra field length (2)
        //   30..   file name + extra (variable)
        //
        // 注意: LFH 的字段可能跟 CDH 不一致 (flag bit 3 = 数据描述符模式, sizes
        // 在 entry 后另写, LFH 里全是 0)。我们以 CDH 的值为准 — OpenBMB 的 zip
        // 不用数据描述符, 但 belt-and-suspenders。
        let lfhOffset = entry.localHeaderOffset
        guard lfhOffset + 30 <= archiveData.count,
              archiveData.readUInt32LE(at: lfhOffset) == 0x04034b50 else {
            throw ZipExtractorError.invalidArchive("LFH bad signature for \(entry.fileName)")
        }
        let lfhNameLen = Int(archiveData.readUInt16LE(at: lfhOffset + 26))
        let lfhExtraLen = Int(archiveData.readUInt16LE(at: lfhOffset + 28))
        let dataStart = lfhOffset + 30 + lfhNameLen + lfhExtraLen

        guard dataStart + entry.compressedSize <= archiveData.count else {
            throw ZipExtractorError.invalidArchive("data for \(entry.fileName) overruns archive")
        }

        let compressed = archiveData.subdata(in: dataStart..<(dataStart + entry.compressedSize))
        let outData: Data
        switch entry.compressionMethod {
        case 0:
            // STORED — 直接写入。OpenBMB mlmodelc.zip 全部走这个路径。
            outData = compressed
        case 8:
            // DEFLATE — 走 Apple Compression.framework 的 ZLIB_RAW (deflate stream
            // 不带 zlib header)。
            outData = try inflateDeflate(compressed, expectedSize: entry.uncompressedSize, name: entry.fileName)
        default:
            throw ZipExtractorError.unsupportedFeature("compression method \(entry.compressionMethod) on \(entry.fileName)")
        }

        let actualCRC32 = crc32Checksum(of: outData)
        guard actualCRC32 == entry.crc32 else {
            throw ZipExtractorError.extractionFailed(
                String(
                    format: "CRC-32 mismatch on %@: got 0x%08x, want 0x%08x",
                    entry.fileName,
                    actualCRC32,
                    entry.crc32
                )
            )
        }

        // 父目录可能没显式 directory entry, 这里保险一下
        let parent = outURL.deletingLastPathComponent()
        let missingDirs = missingAncestorDirectories(
            of: parent,
            stoppingAt: rollbackState.rootDestination,
            fileManager: fileManager
        )
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        rollbackState.recordCreatedDirectories(missingDirs)

        try rollbackState.backupExistingFileIfNeeded(at: outURL)
        try outData.write(to: outURL, options: .atomic)
        rollbackState.recordCreated(outURL)
    }

    /// DEFLATE 解压: Apple Compression.framework 的 ZLIB algorithm 接收 raw
    /// deflate stream (zip 容器里的 method=8 数据正是 raw deflate, 不带 zlib
    /// header 的 2 字节 0x789C/0x78DA)。
    private static func inflateDeflate(_ compressed: Data, expectedSize: Int, name: String) throws -> Data {
        if expectedSize == 0 {
            guard !compressed.isEmpty else { return Data() }
            var probe: UInt8 = 0
            let decoded: Int = compressed.withUnsafeBytes { inBuf -> Int in
                guard let inBase = inBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return withUnsafeMutablePointer(to: &probe) { outBase in
                    compression_decode_buffer(
                        outBase, 1,
                        inBase, compressed.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard decoded == 0 else {
                throw ZipExtractorError.extractionFailed("deflate \(name): non-empty payload for zero-length entry")
            }
            return Data()
        }
        // 多分配 1 字节哨兵空间：compression_decode_buffer 填满 dst_size 时不会报错只会静默截断并返回 dst_size，
        // 若真实解压输出超出声明的 expectedSize，actual 会等于 expectedSize + 1 从而被立即拦截。
        let bufferCapacity = expectedSize + 1
        var output = Data(count: bufferCapacity)
        let actual: Int = output.withUnsafeMutableBytes { outBuf -> Int in
            guard let outBase = outBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compressed.withUnsafeBytes { inBuf -> Int in
                guard let inBase = inBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    outBase, bufferCapacity,
                    inBase, compressed.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard actual == expectedSize else {
            if actual > expectedSize {
                throw ZipExtractorError.extractionFailed("deflate \(name): decompressed payload exceeds declared size \(expectedSize)")
            }
            throw ZipExtractorError.extractionFailed("deflate \(name): got \(actual), want \(expectedSize)")
        }
        output.count = expectedSize
        return output
    }
}

// MARK: - Data little-endian helpers

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        // 不用 withUnsafeBytes + load(as:): 不能保证 offset 对齐, 显式按字节组装
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
