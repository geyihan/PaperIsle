import Foundation
import zlib

/// A bounded, read-only OOXML container. Archive names are never turned into file system paths.
/// Only standard, single-disk ZIP entries using STORE or raw DEFLATE are accepted.
struct AttachmentArchive {
    private enum ZIP {
        static let end = Data([0x50, 0x4b, 0x05, 0x06])
        static let local = 0x04034b50, central = 0x02014b50
        static let trailerSize = 22
        static let versionBytes = 2, timestampBytes = 4
        static let supportedFlags = 0x080e // UTF-8 names, data descriptors, DEFLATE options.
        static let descriptorFlag = 0x0008
        static let unixTypeMask = 0xf000, link = 0xa000
        static let shiftToUnixMode = 16
        static let stored = 0, deflated = Int(Z_DEFLATED)
        static let forbiddenPaths = ["/activex/", "vbaproject", "/macrosheets/", "/dialogsheets/"]
        static let invalid = Problem("Office 文档损坏、包含宏或使用了不支持的压缩或加密方式。")
        static let limit = Problem("Office 文档解压后超过处理上限，请拆分文档。")
        static let maxEntries = 4096, maxName = 1024
        static let maxPart = 32 * 1024 * 1024, maxTotal = 96 * 1024 * 1024
    }

    /// Little-endian ZIP fields. Bounds are checked before every read, including skipped extras.
    private struct Reader {
        let data: Data
        var offset: Int
        let limit: Int

        mutating func read(_ count: Int) throws -> Range<Int> {
            guard count >= 0, offset >= 0, count <= limit - offset else { throw ZIP.invalid }
            defer { offset += count }
            return offset..<(offset + count)
        }
        mutating func skip(_ count: Int) throws { _ = try read(count) }
        mutating func value<T: FixedWidthInteger>(_ type: T.Type) throws -> Int {
            let range = try read(MemoryLayout<T>.size)
            return data.withUnsafeBytes { Int(T(littleEndian: $0.loadUnaligned(fromByteOffset: range.lowerBound, as: T.self))) }
        }
        mutating func short() throws -> Int { try value(UInt16.self) }
        mutating func long() throws -> Int { try value(UInt32.self) }
    }

    private struct Part {
        let start: Int
        let payload: Range<Int>
        let method: Int
        let size: Int
        let crc: Int
    }

    private let data: Data
    private let entries: [String: Part]
    var names: [String] { Array(entries.keys) }

    init(_ bytes: Data) throws {
        guard bytes.count >= ZIP.trailerSize, bytes.count <= Policy.maxBytes else { throw ZIP.invalid }
        let data = bytes.startIndex == 0 ? bytes : Data(bytes)
        let start = max(0, data.count - ZIP.trailerSize - Int(UInt16.max))
        guard let marker = data.range(of: ZIP.end, options: .backwards, in: start..<data.count) else { throw ZIP.invalid }
        var end = Reader(data: data, offset: marker.upperBound, limit: data.count)
        guard try end.short() == 0, try end.short() == 0 else { throw ZIP.invalid }
        let count = try end.short()
        guard try end.short() == count, count > 0, count <= ZIP.maxEntries else { throw ZIP.invalid }
        let length = try end.long(), directory = try end.long(), comment = try end.short()
        guard directory + length == marker.lowerBound, end.offset + comment == data.count else { throw ZIP.invalid }

        var reader = Reader(data: data, offset: directory, limit: marker.lowerBound)
        var table = [String: Part]()
        var names = Set<String>()
        var total = 0
        for _ in 0..<count {
            try Task.checkCancellation()
            guard try reader.long() == ZIP.central else { throw ZIP.invalid }
            try reader.skip(ZIP.versionBytes * 2)
            let flags = try reader.short(), method = try reader.short()
            guard flags & ~ZIP.supportedFlags == 0, method == ZIP.stored || method == ZIP.deflated else { throw ZIP.invalid }
            try reader.skip(ZIP.timestampBytes)
            let crc = try reader.long(), compressed = try reader.long(), size = try reader.long()
            total += size
            guard size <= ZIP.maxPart, total <= ZIP.maxTotal else { throw ZIP.limit }
            let nameSize = try reader.short(), extra = try reader.short(), comment = try reader.short()
            guard (1...ZIP.maxName).contains(nameSize), try reader.short() == 0 else { throw ZIP.invalid }
            _ = try reader.short() // Internal attributes
            let mode = try reader.long() >> ZIP.shiftToUnixMode
            guard mode & ZIP.unixTypeMask != ZIP.link else { throw ZIP.invalid }
            let local = try reader.long()
            let rawName = data[try reader.read(nameSize)]
            guard let name = String(data: rawName, encoding: .utf8), !name.hasPrefix("/"),
                  !name.contains("\\"), !name.contains(":"), !name.contains("%"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !name.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  !ZIP.forbiddenPaths.contains(where: name.lowercased().contains),
                  names.insert(name.lowercased()).inserted else { throw ZIP.invalid }
            try reader.skip(extra + comment)

            var item = Reader(data: data, offset: local, limit: directory)
            guard try item.long() == ZIP.local else { throw ZIP.invalid }
            try item.skip(ZIP.versionBytes)
            guard try item.short() == flags, try item.short() == method else { throw ZIP.invalid }
            try item.skip(ZIP.timestampBytes)
            let localCRC = try item.long(), localSize = try item.long(), localExpanded = try item.long()
            guard flags & ZIP.descriptorFlag != 0 || (localCRC == crc && localSize == compressed && localExpanded == size),
                  try item.short() == nameSize else { throw ZIP.invalid }
            let padding = try item.short()
            guard data[try item.read(nameSize)] == rawName else { throw ZIP.invalid }
            try item.skip(padding)
            let span = try item.read(compressed)
            table[name] = Part(start: local, payload: span, method: method, size: size, crc: crc)
        }
        guard reader.offset == marker.lowerBound else { throw ZIP.invalid }
        var last = 0
        for part in table.values.sorted(by: { $0.start < $1.start }) {
            guard part.start >= last else { throw ZIP.invalid }
            last = part.payload.upperBound
        }
        self.data = data
        self.entries = table
    }

    func read(_ name: String) throws -> Data {
        try Task.checkCancellation()
        guard let part = entries[name] else { throw ZIP.invalid }
        let payload = data.subdata(in: part.payload)
        let result: Data
        if part.method == ZIP.stored {
            guard payload.count == part.size else { throw ZIP.invalid }
            result = payload
        } else {
            result = try Self.inflatePart(payload, size: part.size)
        }
        let crc = result.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        guard crc == part.crc else { throw ZIP.invalid }
        return result
    }

    private static func inflatePart(_ payload: Data, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw ZIP.invalid }
        defer { inflateEnd(&stream) }
        // One spare byte also lets us detect a stream larger than the declared size.
        var result = Data(count: size + 1)
        let status = payload.withUnsafeBytes { source in
            result.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_in == payload.count, stream.total_out == size else { throw ZIP.invalid }
        result.removeLast()
        return result
    }
}
