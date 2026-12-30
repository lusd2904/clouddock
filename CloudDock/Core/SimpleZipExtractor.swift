import Foundation
import Compression
import zlib

/// 零第三方依赖的纯 Swift 流式 PKZIP 安全解压器（基于 iOS 原生 `compression_stream` + `zlib crc32`）
/// - 支持 Stored (0) 与 Deflate (8)
/// - 严格防护 Zip-Slip 路径穿越、ZIP 炸弹（单文件 ≤ 50MB、总解压 ≤ 200MB、文件数 ≤ 5000）
/// - 拒绝 ZIP64 畸形占位，完整校验实际解压字节数与 CRC-32
/// - 支持单层根目录自动拍平
enum SimpleZipExtractor {
    static let maxSingleFileBytes: Int64 = 50 * 1024 * 1024   // 50 MB
    static let maxTotalExtractedBytes: Int64 = 200 * 1024 * 1024 // 200 MB
    static let maxFileCount: Int = 5000
    private static let streamBufferSize: Int = 64 * 1024

    enum ZipError: LocalizedError {
        case invalidArchive
        case unsupportedZip64
        case unsupportedCompression(UInt16)
        case decompressionFailed(String)
        case checksumMismatch(String)
        case sizeMismatch(String)
        case limitExceeded(String)
        case unsafePath(String)

        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "无效的 ZIP 压缩包格式"
            case .unsupportedZip64: return "不支持 ZIP64 或畸形超大压缩包"
            case .unsupportedCompression(let method): return "不支持的 ZIP 压缩算法 (\(method))"
            case .decompressionFailed(let file): return "解压文件失败：\(file)"
            case .checksumMismatch(let file): return "文件 CRC-32 校验失败：\(file)"
            case .sizeMismatch(let file): return "文件解压尺寸与声明不符：\(file)"
            case .limitExceeded(let reason): return "压缩包超出安全上限：\(reason)"
            case .unsafePath(let path): return "检测到非法路径：\(path)"
            }
        }
    }

    struct Entry {
        let name: String
        let compressionMethod: UInt16
        let expectedCRC32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        let isSymlink: Bool
    }

    static func extract(zipData: Data, to destinationDirectory: URL) throws -> Int {
        let entries = try parseCentralDirectory(from: zipData)
        guard entries.count <= maxFileCount else {
            throw ZipError.limitExceeded("文件数 (\(entries.count)) 超过上限 \(maxFileCount)")
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationDirectory.path) {
            try fm.removeItem(at: destinationDirectory)
        }
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        let canonicalDest = destinationDirectory.resolvingSymlinksInPath().standardizedFileURL
        let canonicalPrefix = canonicalDest.path.hasSuffix("/") ? canonicalDest.path : (canonicalDest.path + "/")

        var extractedFiles = 0
        var totalExtractedBytes: Int64 = 0

        for entry in entries {
            // 忽略 macOS 打包附带的 __MACOSX 元数据
            if entry.name.hasPrefix("__MACOSX/") || entry.name.hasSuffix(".DS_Store") {
                continue
            }

            // 禁止符号链接（防软链穿越）与 NUL/绝对路径
            if entry.isSymlink {
                throw ZipError.unsafePath(entry.name)
            }
            if entry.name.contains("\0") || entry.name.hasPrefix("/") || entry.name.hasPrefix("\\") {
                throw ZipError.unsafePath(entry.name)
            }
            let segments = entry.name.split(separator: "/")
            if segments.contains("..") {
                throw ZipError.unsafePath(entry.name)
            }

            let targetURL = canonicalDest.appendingPathComponent(entry.name).standardizedFileURL
            guard targetURL.path == canonicalDest.path || targetURL.path.hasPrefix(canonicalPrefix) else {
                throw ZipError.unsafePath(entry.name)
            }

            if entry.name.hasSuffix("/") {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                continue
            }

            if Int64(entry.uncompressedSize) > maxSingleFileBytes {
                throw ZipError.limitExceeded("单文件 \(entry.name) 超过 50MB 上限")
            }

            extractedFiles += 1
            if extractedFiles > maxFileCount {
                throw ZipError.limitExceeded("解压文件总数超过 \(maxFileCount)")
            }

            let parentDir = targetURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            let writtenBytes = try streamExtractEntry(
                entry,
                from: zipData,
                to: targetURL,
                remainingTotalBudget: maxTotalExtractedBytes - totalExtractedBytes
            )
            totalExtractedBytes += writtenBytes
            if totalExtractedBytes > maxTotalExtractedBytes {
                throw ZipError.limitExceeded("总解压大小超过 200MB 上限")
            }
        }

        // 若 ZIP 内部把网站包了一层 dist/ 或单目录，且外层没有 index.html，则自动上提一层
        try flattenSingleWrapperDirectoryIfNeeded(at: canonicalDest)
        return extractedFiles
    }

    private static func parseCentralDirectory(from data: Data) throws -> [Entry] {
        let count = data.count
        guard count >= 22 else { throw ZipError.invalidArchive }

        // 从尾部查找 End of Central Directory 签名 0x06054b50
        let maxComment = min(count - 22, 65535)
        var eocdOffset: Int? = nil
        for i in stride(from: count - 22, through: count - 22 - maxComment, by: -1) {
            if readUInt32(data, at: i) == 0x06054b50 {
                eocdOffset = i
                break
            }
        }
        guard let eocd = eocdOffset else { throw ZipError.invalidArchive }

        let rawTotalEntries = readUInt16(data, at: eocd + 10)
        let rawCDSize = readUInt32(data, at: eocd + 12)
        let rawCDOffset = readUInt32(data, at: eocd + 16)

        // 拒绝 ZIP64 占位值
        if rawTotalEntries == 0xFFFF || rawCDSize == 0xFFFFFFFF || rawCDOffset == 0xFFFFFFFF {
            throw ZipError.unsupportedZip64
        }

        let totalEntries = Int(rawTotalEntries)
        let cdOffset = Int(rawCDOffset)
        guard totalEntries <= maxFileCount else {
            throw ZipError.limitExceeded("文件数 (\(totalEntries)) 超过上限 \(maxFileCount)")
        }
        guard cdOffset >= 0 && cdOffset <= count else { throw ZipError.invalidArchive }

        var cursor = cdOffset
        var entries: [Entry] = []
        entries.reserveCapacity(totalEntries)

        for _ in 0..<totalEntries {
            guard cursor + 46 <= count, readUInt32(data, at: cursor) == 0x02014b50 else {
                throw ZipError.invalidArchive
            }
            let versionMadeBy = readUInt16(data, at: cursor + 4)
            let method = readUInt16(data, at: cursor + 10)
            let expectedCRC = readUInt32(data, at: cursor + 16)
            let rawCompSize = readUInt32(data, at: cursor + 20)
            let rawUncompSize = readUInt32(data, at: cursor + 24)
            let nameLen = Int(readUInt16(data, at: cursor + 28))
            let extraLen = Int(readUInt16(data, at: cursor + 30))
            let commentLen = Int(readUInt16(data, at: cursor + 32))
            let externalAttrs = readUInt32(data, at: cursor + 38)
            let rawLocalOffset = readUInt32(data, at: cursor + 42)

            // 拒绝 ZIP64 畸形占位
            if rawCompSize == 0xFFFFFFFF || rawUncompSize == 0xFFFFFFFF || rawLocalOffset == 0xFFFFFFFF {
                throw ZipError.unsupportedZip64
            }

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= count, nameEnd + extraLen + commentLen <= count else {
                throw ZipError.invalidArchive
            }
            let name = String(data: data[nameStart..<nameEnd], encoding: .utf8)
                ?? String(data: data[nameStart..<nameEnd], encoding: .isoLatin1)
                ?? "file_\(entries.count)"

            // 检测 Unix 符号链接 (S_IFLNK = 0o120000)
            let hostOS = versionMadeBy >> 8
            let unixMode = (externalAttrs >> 16) & 0xF000
            let isSymlink = (hostOS == 3 || hostOS == 19) && unixMode == 0xA000

            entries.append(Entry(
                name: name,
                compressionMethod: method,
                expectedCRC32: expectedCRC,
                compressedSize: Int(rawCompSize),
                uncompressedSize: Int(rawUncompSize),
                localHeaderOffset: Int(rawLocalOffset),
                isSymlink: isSymlink
            ))

            cursor = nameEnd + extraLen + commentLen
        }

        return entries
    }

    private static func streamExtractEntry(
        _ entry: Entry,
        from data: Data,
        to targetURL: URL,
        remainingTotalBudget: Int64
    ) throws -> Int64 {
        let base = entry.localHeaderOffset
        guard base >= 0, base + 30 <= data.count, readUInt32(data, at: base) == 0x04034b50 else {
            throw ZipError.invalidArchive
        }
        let localNameLen = Int(readUInt16(data, at: base + 26))
        let localExtraLen = Int(readUInt16(data, at: base + 28))
        let payloadStart = base + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd >= payloadStart, payloadEnd <= data.count else {
            throw ZipError.invalidArchive
        }

        let maxAllowedForThisFile = min(maxSingleFileBytes, remainingTotalBudget)
        guard maxAllowedForThisFile >= 0 else {
            throw ZipError.limitExceeded("总解压大小超过 200MB 上限")
        }

        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: targetURL)
        defer { try? handle.close() }

        if entry.uncompressedSize == 0 && entry.compressedSize == 0 {
            if entry.expectedCRC32 != 0 {
                throw ZipError.checksumMismatch(entry.name)
            }
            return 0
        }

        var runningCRC: uLong = zlib.crc32(0, nil, 0)
        var totalWritten: Int64 = 0

        switch entry.compressionMethod {
        case 0: // Stored（分块写入并校验 CRC-32）
            guard entry.compressedSize == entry.uncompressedSize else {
                throw ZipError.sizeMismatch(entry.name)
            }
            guard Int64(entry.compressedSize) <= maxAllowedForThisFile else {
                throw ZipError.limitExceeded("文件 \(entry.name) 超出解压上限")
            }
            var offset = payloadStart
            while offset < payloadEnd {
                let end = min(offset + streamBufferSize, payloadEnd)
                let slice = data[offset..<end]
                slice.withUnsafeBytes { rawBuf in
                    if let basePtr = rawBuf.bindMemory(to: Bytef.self).baseAddress {
                        runningCRC = zlib.crc32(runningCRC, basePtr, uInt(slice.count))
                    }
                }
                try handle.write(contentsOf: slice)
                totalWritten += Int64(slice.count)
                offset = end
            }

        case 8: // Deflate 流式解压（compression_stream + 实时预算与 CRC 校验）
            var stream = compression_stream(
                dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
                dst_size: 0,
                src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                src_size: 0,
                state: nil
            )
            // 释放占位指针后再 init
            stream.dst_ptr.deallocate()

            let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            guard initStatus == COMPRESSION_STATUS_OK else {
                throw ZipError.decompressionFailed(entry.name)
            }
            defer { compression_stream_destroy(&stream) }

            let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: streamBufferSize)
            defer { outBuffer.deallocate() }

            try data.withUnsafeBytes { rawData in
                guard let basePtr = rawData.bindMemory(to: UInt8.self).baseAddress else {
                    throw ZipError.invalidArchive
                }
                stream.src_ptr = basePtr.advanced(by: payloadStart)
                stream.src_size = entry.compressedSize

                var status = COMPRESSION_STATUS_OK
                while status == COMPRESSION_STATUS_OK {
                    stream.dst_ptr = outBuffer
                    stream.dst_size = streamBufferSize

                    let flags = stream.src_size == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    status = compression_stream_process(&stream, flags)

                    let produced = streamBufferSize - stream.dst_size
                    if produced > 0 {
                        totalWritten += Int64(produced)
                        if totalWritten > maxAllowedForThisFile {
                            throw ZipError.limitExceeded("解压 \(entry.name) 超出安全体积上限")
                        }
                        runningCRC = zlib.crc32(runningCRC, outBuffer, uInt(produced))
                        let chunk = Data(bytesNoCopy: outBuffer, count: produced, deallocator: .none)
                        try handle.write(contentsOf: chunk)
                    }

                    if status == COMPRESSION_STATUS_ERROR {
                        throw ZipError.decompressionFailed(entry.name)
                    }
                    if status == COMPRESSION_STATUS_OK && produced == 0 && stream.src_size == 0 {
                        // 尝试 finalize 结束流
                        stream.dst_ptr = outBuffer
                        stream.dst_size = streamBufferSize
                        status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                        let tail = streamBufferSize - stream.dst_size
                        if tail > 0 {
                            totalWritten += Int64(tail)
                            if totalWritten > maxAllowedForThisFile {
                                throw ZipError.limitExceeded("解压 \(entry.name) 超出安全体积上限")
                            }
                            runningCRC = zlib.crc32(runningCRC, outBuffer, uInt(tail))
                            let chunk = Data(bytesNoCopy: outBuffer, count: tail, deallocator: .none)
                            try handle.write(contentsOf: chunk)
                        }
                        break
                    }
                }

                if status != COMPRESSION_STATUS_END {
                    throw ZipError.decompressionFailed(entry.name)
                }
            }

        default:
            throw ZipError.unsupportedCompression(entry.compressionMethod)
        }

        // 严格校验解压后的真实字节数与 CRC-32
        guard totalWritten == Int64(entry.uncompressedSize) else {
            throw ZipError.sizeMismatch(entry.name)
        }
        guard UInt32(truncatingIfNeeded: runningCRC) == entry.expectedCRC32 else {
            throw ZipError.checksumMismatch(entry.name)
        }

        return totalWritten
    }

    private static func flattenSingleWrapperDirectoryIfNeeded(at root: URL) throws {
        let fm = FileManager.default
        let indexAtRoot = root.appendingPathComponent("index.html")
        if fm.fileExists(atPath: indexAtRoot.path) { return }

        let items = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        guard items.count == 1,
              let onlyItem = items.first,
              (try? onlyItem.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return
        }

        let innerItems = try fm.contentsOfDirectory(at: onlyItem, includingPropertiesForKeys: nil)
        for child in innerItems {
            let dest = root.appendingPathComponent(child.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: child, to: dest)
        }
        try fm.removeItem(at: onlyItem)
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
    }
}
