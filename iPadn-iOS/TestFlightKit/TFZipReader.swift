import Foundation
import Compression

// TFBundleName 的只读 ZIP 依赖，同为待接线状态；不要单独删除。

/// Read-only ZIP access by name. Products are already on disk, so entries are located
/// through the central directory and inflated on demand instead of extracting the archive.
struct ZipReader {
    private struct EntryInfo {
        let offset: Int
        let compressed: Int
        let size: Int
        let method: Int
        let crc32: UInt32
    }

    let entire: [String]
    private let url: URL
    private let entries: [String: EntryInfo]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        // Locate the end-of-central-directory record within the last 64 KiB.
        let tailLength = min(65_536, Int(size))
        try handle.seek(toOffset: UInt64(Int(size) - tailLength))
        let tail = try handle.read(upToCount: tailLength) ?? Data()
        func u16(_ at: Int) -> Int { Int(tail[at]) | Int(tail[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        let eocdSig = Data([0x50, 0x4b, 0x05, 0x06])
        var searchEnd = tail.count
        var foundEOCD: Int?
        while let range = tail[..<searchEnd].range(of: eocdSig, options: .backwards) {
            let pos = Int(range.lowerBound)
            if pos + 22 <= tail.count {
                let commentLen = u16(pos + 20)
                if pos + 22 + commentLen == tail.count {
                    foundEOCD = pos
                    break
                }
            }
            if pos == 0 { break }
            searchEnd = pos
        }
        guard let eocd = foundEOCD else {
            throw TFError.malformed("zip: 找不到中央目录")
        }
        let count = u16(eocd + 10)
        var cursor = u32(eocd + 16)
        guard count <= 200_000, cursor >= 0, UInt64(cursor) <= size else {
            throw TFError.malformed("zip: 中央目录偏移无效")
        }
        var map: [String: EntryInfo] = [:]
        var names: [String] = []
        try handle.seek(toOffset: UInt64(cursor))
        for _ in 0..<count {
            let header = try handle.read(upToCount: 46) ?? Data()
            guard header.count == 46, header[0] == 0x50, header[1] == 0x4b else { break }
            let method = Int(header[10]) | Int(header[11]) << 8
            let crc = UInt32(header[16]) | (UInt32(header[17]) << 8) | (UInt32(header[18]) << 16) | (UInt32(header[19]) << 24)
            let compressed = Int(header[20]) | Int(header[21]) << 8 | Int(header[22]) << 16 | Int(header[23]) << 24
            let uncompressed = Int(header[24]) | Int(header[25]) << 8 | Int(header[26]) << 16 | Int(header[27]) << 24
            let nameLength = Int(header[28]) | Int(header[29]) << 8
            let extraLength = Int(header[30]) | Int(header[31]) << 8
            let commentLength = Int(header[32]) | Int(header[33]) << 8
            let localOffset = Int(header[42]) | Int(header[43]) << 8 | Int(header[44]) << 16 | Int(header[45]) << 24
            guard compressed >= 0, uncompressed >= 0, localOffset >= 0 else { break }
            let nameData = try handle.read(upToCount: nameLength) ?? Data()
            let name = String(decoding: nameData, as: UTF8.self)
            map[name] = EntryInfo(offset: localOffset, compressed: compressed, size: uncompressed, method: method, crc32: crc)
            names.append(name)
            cursor += 46 + nameLength + extraLength + commentLength
            guard cursor >= 0, UInt64(cursor) <= size else { break }
            try handle.seek(toOffset: UInt64(cursor))
        }
        self.entries = map
        self.entire = names
    }

    func uncompressedSize(named name: String) -> Int? {
        entries[name]?.size
    }

    /// Reads at most `maxBytes` uncompressed bytes from the start of a member without
    /// inflating multi-hundred-MB game executables into memory.
    func prefix(named name: String, maxBytes: Int) -> Data? {
        guard maxBytes > 0, let entry = entries[name], entry.size > 0, entry.compressed >= 0 else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(entry.offset))) != nil,
              let header = try? handle.read(upToCount: 30), header.count == 30,
              header[0] == 0x50, header[1] == 0x4b, header[2] == 0x03, header[3] == 0x04 else { return nil }
        let nameLength = Int(header[26]) | Int(header[27]) << 8
        let extraLength = Int(header[28]) | Int(header[29]) << 8
        guard (try? handle.seek(toOffset: UInt64(entry.offset + 30 + nameLength + extraLength))) != nil else { return nil }
        let wanted = min(maxBytes, entry.size)
        if entry.method == 0 {
            return try? handle.read(upToCount: min(wanted, entry.compressed))
        }
        guard entry.method == 8 else { return nil }
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
                                        dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(UnsafeMutablePointer<UInt8>.allocate(capacity: 1)),
                                        src_size: 0,
                                        state: nil)
        let dummyDst = stream.dst_ptr
        let dummySrc = UnsafeMutablePointer(mutating: stream.src_ptr)
        defer {
            dummyDst.deallocate()
            dummySrc.deallocate()
        }
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }
        var result = Data()
        result.reserveCapacity(wanted)
        var remainingCompressed = entry.compressed
        let inChunkSize = 32_768
        let outChunkSize = min(wanted, 32_768)
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outChunkSize)
        defer { outBuffer.deallocate() }
        var inputChunk = Data()
        var inputOffset = 0
        while result.count < wanted {
            if inputOffset >= inputChunk.count {
                guard remainingCompressed > 0 else { break }
                let toRead = min(inChunkSize, remainingCompressed)
                guard let next = try? handle.read(upToCount: toRead), !next.isEmpty else { break }
                inputChunk = next
                inputOffset = 0
                remainingCompressed -= next.count
            }
            let space = min(outChunkSize, wanted - result.count)
            let prevOffset = inputOffset
            let status: compression_status = inputChunk.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return COMPRESSION_STATUS_ERROR }
                stream.src_ptr = base.advanced(by: inputOffset)
                stream.src_size = inputChunk.count - inputOffset
                stream.dst_ptr = outBuffer
                stream.dst_size = space
                let st = compression_stream_process(&stream, remainingCompressed == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                inputOffset = inputChunk.count - stream.src_size
                return st
            }
            let produced = space - stream.dst_size
            if produced > 0 {
                result.append(outBuffer, count: produced)
            }
            if status == COMPRESSION_STATUS_END { break }
            if status == COMPRESSION_STATUS_ERROR { return result.isEmpty ? nil : result }
            if produced == 0 && inputOffset == prevOffset { break }
            if produced == 0 && remainingCompressed == 0 && inputOffset >= inputChunk.count { break }
        }
        return result.isEmpty ? nil : result
    }

    func data(named name: String) -> Data? {
        guard let entry = entries[name] else { return nil }
        let maxBytes = 8 << 20
        guard entry.compressed >= 0, entry.compressed <= maxBytes,
              entry.size >= 0, entry.size <= maxBytes else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(entry.offset))) != nil,
              let header = try? handle.read(upToCount: 30), header.count == 30,
              header[0] == 0x50, header[1] == 0x4b, header[2] == 0x03, header[3] == 0x04 else { return nil }
        let nameLength = Int(header[26]) | Int(header[27]) << 8
        let extraLength = Int(header[28]) | Int(header[29]) << 8
        guard (try? handle.seek(toOffset: UInt64(entry.offset + 30 + nameLength + extraLength))) != nil,
              let raw = try? handle.read(upToCount: entry.compressed) else { return nil }
        if entry.method == 0 {
            return raw.count <= maxBytes ? raw : nil
        }
        guard entry.method == 8 else { return nil }
        return raw.isEmpty ? nil : raw.inflate(to: entry.size)
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
        }
        return value
    }

    private static func updateCRC32(_ crc: UInt32, buffer: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var c = ~crc
        for i in 0..<count {
            c = crcTable[Int((c ^ UInt32(buffer[i])) & 0xFF)] ^ (c >> 8)
        }
        return ~c
    }

    /// Streams every archive member in 64 KiB chunks to verify CRC32 & uncompressed length
    /// without loading large game binaries into RAM.
    func verifyAllCRC() throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let chunkSize = 65_536
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuffer.deallocate() }
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            dummyDst.deallocate()
            dummySrc.deallocate()
        }

        for name in entire {
            guard let entry = entries[name] else { continue }
            guard (try? handle.seek(toOffset: UInt64(entry.offset))) != nil,
                  let header = try? handle.read(upToCount: 30), header.count == 30,
                  header[0] == 0x50, header[1] == 0x4b, header[2] == 0x03, header[3] == 0x04 else {
                throw TFError.malformed("testzip: \(name) 无效的本地头")
            }
            let nameLength = Int(header[26]) | Int(header[27]) << 8
            let extraLength = Int(header[28]) | Int(header[29]) << 8
            guard (try? handle.seek(toOffset: UInt64(entry.offset + 30 + nameLength + extraLength))) != nil else {
                throw TFError.malformed("testzip: \(name) 偏移无效")
            }
            var crc: UInt32 = 0
            var totalOut: Int = 0
            if entry.method == 0 {
                var remaining = entry.compressed
                while remaining > 0 {
                    let toRead = min(chunkSize, remaining)
                    guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else {
                        throw TFError.malformed("testzip: \(name) 提前截断")
                    }
                    chunk.withUnsafeBytes { raw in
                        if let base = raw.bindMemory(to: UInt8.self).baseAddress {
                            crc = Self.updateCRC32(crc, buffer: base, count: chunk.count)
                        }
                    }
                    totalOut += chunk.count
                    remaining -= chunk.count
                }
            } else if entry.method == 8 {
                var stream = compression_stream(dst_ptr: dummyDst, dst_size: 0,
                                                src_ptr: UnsafePointer<UInt8>(dummySrc), src_size: 0,
                                                state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    throw TFError.malformed("testzip: 解压器初始化失败")
                }
                defer { compression_stream_destroy(&stream) }
                var remainingCompressed = entry.compressed
                var inputChunk = Data()
                var inputOffset = 0
                while true {
                    if inputOffset >= inputChunk.count {
                        if remainingCompressed > 0 {
                            let toRead = min(chunkSize, remainingCompressed)
                            guard let next = try? handle.read(upToCount: toRead), !next.isEmpty else {
                                throw TFError.malformed("testzip: \(name) 压缩流截断")
                            }
                            inputChunk = next
                            inputOffset = 0
                            remainingCompressed -= next.count
                        }
                    }
                    let prevOffset = inputOffset
                    let status: compression_status = inputChunk.withUnsafeBytes { raw in
                        let base = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer<UInt8>(dummySrc)
                        stream.src_ptr = inputOffset < inputChunk.count ? base.advanced(by: inputOffset) : UnsafePointer<UInt8>(dummySrc)
                        stream.src_size = max(0, inputChunk.count - inputOffset)
                        stream.dst_ptr = outBuffer
                        stream.dst_size = chunkSize
                        let st = compression_stream_process(&stream, remainingCompressed == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                        inputOffset = inputChunk.count - stream.src_size
                        return st
                    }
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        crc = Self.updateCRC32(crc, buffer: outBuffer, count: produced)
                        totalOut += produced
                        if totalOut > entry.size {
                            throw TFError.malformed("testzip: \(name) 解压长度超出声明")
                        }
                    }
                    if status == COMPRESSION_STATUS_END { break }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw TFError.malformed("testzip: \(name) 解压流损坏")
                    }
                    if produced == 0 && inputOffset == prevOffset {
                        if remainingCompressed == 0 { break }
                        throw TFError.malformed("testzip: \(name) 解压停滞")
                    }
                }
            } else {
                throw TFError.malformed("testzip: \(name) 不支持的压缩方式 \(entry.method)")
            }
            guard totalOut == entry.size, crc == entry.crc32 else {
                throw TFError.malformed("testzip: \(name) failed CRC")
            }
        }
        return entire.count
    }
}

private extension Data {
    /// Raw DEFLATE (zip entries carry no zlib header), inflated with the system API.
    func inflate(to size: Int) -> Data? {
        guard size > 0, size <= 8 << 20 else { return nil }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { destination -> Int in
            guard let destinationBase = destination.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return self.withUnsafeBytes { source -> Int in
                guard let sourceBase = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(destinationBase, size, sourceBase, self.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? output : nil
    }
}
