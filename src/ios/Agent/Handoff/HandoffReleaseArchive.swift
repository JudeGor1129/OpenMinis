import Compression
import Foundation

/// Strict, bounded STORED-ZIP reader. Does not extract untrusted paths and
/// does not call the backup reader's salvage/partial-archive paths.
/// Compression, ZIP64, duplicate entries, aliases and symlinks fail closed.
enum HandoffReleaseArchive {
    static func read(_ url: URL) throws -> [String: Data] {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        guard let data = try h.read(upToCount: HandoffReleasePolicy.maxArchiveBytes + 1),
              data.count >= 22, data.count <= HandoffReleasePolicy.maxArchiveBytes else {
            throw HandoffReleaseError.limitExceeded
        }
        func number(_ offset: Int, _ width: Int) throws -> Int {
            guard offset >= 0, width > 0, offset <= data.count - width else { throw HandoffReleaseError.invalidPackage }
            var value = 0
            for i in 0..<width { value |= Int(data[offset + i]) << (8 * i) }
            return value
        }
        var end: Int?
        for p in stride(from: data.count - 22, through: max(0, data.count - 65557), by: -1) {
            if try number(p, 4) == 0x06054b50, p + 22 + (try number(p + 20, 2)) == data.count { end = p; break }
        }
        guard let end = end, try number(end + 4, 2) == 0, try number(end + 6, 2) == 0 else {
            throw HandoffReleaseError.invalidPackage
        }
        let count = try number(end + 10, 2)
        let cdSize = try number(end + 12, 4), cdStart = try number(end + 16, 4)
        guard count >= 3, count <= HandoffReleasePolicy.maxItems + 2,
              try number(end + 8, 2) == count, cdStart <= end, cdSize == end - cdStart else {
            throw HandoffReleaseError.invalidPackage
        }
        var position = cdStart, ranges: [(Int, Int)] = [], files: [String: Data] = [:]
        for _ in 0..<count {
            guard position <= end - 46, try number(position, 4) == 0x02014b50 else { throw HandoffReleaseError.invalidPackage }
            let flags = try number(position + 8, 2), method = try number(position + 10, 2)
            let packed = try number(position + 20, 4), size = try number(position + 24, 4)
            let nameSize = try number(position + 28, 2), extraSize = try number(position + 30, 2)
            let commentSize = try number(position + 32, 2), local = try number(position + 42, 4)
            let next = position + 46 + nameSize + extraSize + commentSize
            let attributes = try number(position + 38, 4)
            guard flags & ~0x0800 == 0, method == 0, packed == size,
                  size <= HandoffReleasePolicy.maxDocumentBytes + 4096,
                  nameSize > 0, nameSize <= 160, next <= end,
                  try number(position + 34, 2) == 0,
                  (attributes >> 16) & 0xf000 != 0xa000,
                  let name = String(data: data.subdata(in: (position + 46)..<(position + 46 + nameSize)), encoding: .utf8),
                  files[name] == nil, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0"),
                  name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  local <= cdStart - 30, try number(local, 4) == 0x04034b50,
                  try number(local + 6, 2) == flags, try number(local + 8, 2) == method,
                  try number(local + 18, 4) == packed, try number(local + 22, 4) == size,
                  try number(local + 26, 2) == nameSize else { throw HandoffReleaseError.invalidPackage }
            let localExtra = try number(local + 28, 2)
            let start = local + 30 + nameSize + localExtra
            guard start <= cdStart, size <= cdStart - start,
                  data.subdata(in: (local + 30)..<(local + 30 + nameSize)) == Data(name.utf8) else {
                throw HandoffReleaseError.invalidPackage
            }
            ranges.append((local, start + size))
            files[name] = data.subdata(in: start..<(start + size))
            position = next
        }
        guard position == end else { throw HandoffReleaseError.invalidPackage }
        let sorted = ranges.sorted { $0.0 < $1.0 }
        var tail = 0
        for range in sorted {
            guard range.0 == tail else { throw HandoffReleaseError.invalidPackage }
            tail = range.1
        }
        guard tail == cdStart else { throw HandoffReleaseError.invalidPackage }
        // No directory/wrapper aliases: exactly one root manifest is supported.
        guard let manifest = files["manifest.json"], manifest.count <= HandoffReleasePolicy.maxManifestBytes else {
            throw HandoffReleaseError.invalidPackage
        }
        return files
    }
}

// Small manifest probe for routing ordinary (including ZIP64) backups without
// loading their blobs. This is NOT authentication and never enables import.
// Invalid/ambiguous metadata is routed to rejection, not ordinary restore.
extension HandoffReleaseArchive {
    static func routingManifest(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard count >= 0, count <= 32 * 1024 * 1024, offset <= size, UInt64(count) <= size - offset else {
                throw HandoffReleaseError.invalidPackage
            }
            try handle.seek(toOffset: offset)
            guard let bytes = try handle.read(upToCount: count), bytes.count == count else { throw HandoffReleaseError.invalidPackage }
            return bytes
        }
        func n(_ data: Data, _ offset: Int, _ width: Int) throws -> UInt64 {
            guard offset >= 0, offset <= data.count - width else { throw HandoffReleaseError.invalidPackage }
            var value: UInt64 = 0
            for i in 0..<width { value |= UInt64(data[offset + i]) << (8 * i) }
            return value
        }
        let tail = try read(size - min(size, 65557), Int(min(size, 65557)))
        guard tail.count >= 22 else { throw HandoffReleaseError.invalidPackage }
        var found: Int?
        for p in stride(from: tail.count - 22, through: 0, by: -1) {
            if try n(tail, p, 4) == 0x06054b50, p + 22 + Int(try n(tail, p + 20, 2)) == tail.count { found = p; break }
        }
        guard let end = found, try n(tail, end + 4, 2) == 0, try n(tail, end + 6, 2) == 0 else {
            throw HandoffReleaseError.invalidPackage
        }
        var count = try n(tail, end + 10, 2), length = try n(tail, end + 12, 4), offset = try n(tail, end + 16, 4)
        if count == 65535 || length == 0xffffffff || offset == 0xffffffff {
            guard end >= 20, try n(tail, end - 20, 4) == 0x07064b50 else { throw HandoffReleaseError.invalidPackage }
            let zip64 = try read(n(tail, end - 12, 8), 56)
            guard try n(zip64, 0, 4) == 0x06064b50, try n(zip64, 16, 4) == 0, try n(zip64, 20, 4) == 0 else {
                throw HandoffReleaseError.invalidPackage
            }
            count = try n(zip64, 32, 8); length = try n(zip64, 40, 8); offset = try n(zip64, 48, 8)
        }
        guard count <= 200000, length <= 32 * 1024 * 1024 else { throw HandoffReleaseError.limitExceeded }
        let cd = try read(offset, Int(length))
        var cursor = 0, manifest: (UInt64, Int, Int, Int)?
        for _ in 0..<Int(count) {
            guard cursor <= cd.count - 46, try n(cd, cursor, 4) == 0x02014b50 else { throw HandoffReleaseError.invalidPackage }
            let nameSize = Int(try n(cd, cursor + 28, 2)), extraSize = Int(try n(cd, cursor + 30, 2))
            let commentSize = Int(try n(cd, cursor + 32, 2))
            let next = cursor + 46 + nameSize + extraSize + commentSize
            guard next <= cd.count, let name = String(data: cd.subdata(in: (cursor + 46)..<(cursor + 46 + nameSize)), encoding: .utf8) else {
                throw HandoffReleaseError.invalidPackage
            }
            if name == "manifest.json" || name.hasSuffix("/manifest.json") {
                guard manifest == nil, try n(cd, cursor + 8, 2) & 1 == 0 else { throw HandoffReleaseError.invalidPackage }
                let packed = try n(cd, cursor + 20, 4), plain = try n(cd, cursor + 24, 4)
                var local = try n(cd, cursor + 42, 4)
                guard packed <= HandoffReleasePolicy.maxManifestBytes, plain <= HandoffReleasePolicy.maxManifestBytes else {
                    throw HandoffReleaseError.limitExceeded
                }
                if local == 0xffffffff {
                    var x = cursor + 46 + nameSize
                    let xEnd = x + extraSize
                    while x <= xEnd - 4 {
                        let tag = try n(cd, x, 2), length = Int(try n(cd, x + 2, 2))
                        guard length <= xEnd - x - 4 else { throw HandoffReleaseError.invalidPackage }
                        if tag == 1, length >= 8 { local = try n(cd, x + 4, 8); break }
                        x += 4 + length
                    }
                    guard local != 0xffffffff else { throw HandoffReleaseError.invalidPackage }
                }
                manifest = (local, Int(packed), Int(plain), Int(try n(cd, cursor + 10, 2)))
            }
            cursor = next
        }
        guard cursor == cd.count, let m = manifest else { throw HandoffReleaseError.invalidPackage }
        let local = try read(m.0, 30)
        guard try n(local, 0, 4) == 0x04034b50 else { throw HandoffReleaseError.invalidPackage }
        let start = m.0.addingReportingOverflow(30 + (try n(local, 26, 2)) + (try n(local, 28, 2)))
        guard !start.overflow else { throw HandoffReleaseError.invalidPackage }
        let raw = try read(start.partialValue, m.1)
        if m.3 == 0 {
            guard raw.count == m.2 else { throw HandoffReleaseError.invalidPackage }
            return raw
        }
        guard m.3 == 8, m.2 > 0 else { throw HandoffReleaseError.invalidPackage }
        var inflated = Data(count: m.2)
        let written = inflated.withUnsafeMutableBytes { dst in raw.withUnsafeBytes { src -> Int in
            guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                  let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(d, m.2, s, raw.count, nil, COMPRESSION_ZLIB)
        } }
        guard written == m.2 else { throw HandoffReleaseError.invalidPackage }
        return inflated
    }
}
