import Foundation
import zlib

/// Strict ZIP profile: no file is ever extracted onto the filesystem.
enum PluginArchive {
    private static let invalid = PluginFailure("E_ARCHIVE", "包损坏或不符合 Minis ZIP 规范，请用配套工具重新打包。")
    static func manifest(from data: Data) throws -> Data {
        guard (22...262144).contains(data.count) else { throw invalid }
        let b = Array(data)
        func u16(_ i: Int) -> Int { Int(b[i]) | (Int(b[i+1]) << 8) }
        func u32(_ i: Int) -> Int { u16(i) | (u16(i+2) << 16) }
        let end = b.count - 22, count = u16(end+10), central = u32(end+16)
        guard u32(end) == 0x06054b50, u32(end+4) == 0, u16(end+20) == 0,
              u16(end+8) == count, (1...5).contains(count), central + u32(end+12) == end else { throw invalid }
        var cursor = central, local = 0, names = Set<String>()
        var manifest: Data?, rules: Data?, script: Data?
        for _ in 0..<count {
            let p = cursor, q = local
            guard p + 46 <= end, u32(p) == 0x02014b50, u32(p+42) == q,
                  q + 30 <= central, u32(q) == 0x04034b50,
                  u16(p+6) <= 20, u16(p+8) & ~0x800 == 0,
                  u16(p+30) == 0, u16(p+32) == 0, u16(p+34) == 0, u16(q+28) == 0,
                  b[(p+6)..<(p+30)].elementsEqual(b[(q+4)..<(q+28)]) else { throw invalid }
            let mode = u32(p+38), type = (mode >> 16) & 0xf000
            guard (type == 0 || type == 0x8000), mode & 0x418 == 0 else { throw invalid }
            let length = u16(p+28), method = u16(p+10), packed = u32(p+20), size = u32(p+24)
            cursor = p + 46 + length
            let start = q + 30 + length
            local = start + packed
            guard cursor <= end, local <= central, size <= 65536,
                  b[(p+46)..<cursor].elementsEqual(b[(q+30)..<start]),
                  let name = String(bytes: b[(p+46)..<cursor], encoding: .ascii),
                  ["manifest.json", "README.md", "icon.png", "rules.json", "main.js"].contains(name), names.insert(name).inserted else { throw invalid }
            let payload: Data
            switch method {
            case 0:
                guard packed == size else { throw invalid }
                payload = Data(b[start..<local])
            case 8:
                payload = try expand(Array(b[start..<local]), size: size)
            default: throw invalid
            }
            let checksum = payload.withUnsafeBytes { ptr in
                crc32(0, ptr.bindMemory(to: UInt8.self).baseAddress, uInt(ptr.count))
            }
            guard Int(checksum) == u32(p+16) else { throw invalid }
            if name == "manifest.json" { manifest = payload }
            if name == "rules.json" { rules = payload }
            if name == "main.js" { script = payload }
        }
        guard cursor == end, local == central, let manifest,
              String(data: manifest, encoding: .utf8) != nil, !manifest.contains(0) else { throw invalid }
        try checkKeys(Array(manifest))
        guard rules != nil || script != nil else { return manifest }
        return try expandRules(manifest, rules: rules, script: script)
    }

    // Resolve only two named resources in memory. No path joins and no code execution.
    private static func expandRules(_ manifest: Data, rules: Data?, script: Data?) throws -> Data {
        typealias Object = [String:Any]
        func object(_ data: Data) throws -> Object {
            guard String(data: data, encoding: .utf8) != nil, !data.contains(0) else { throw invalid }
            try checkKeys(Array(data))
            guard let obj = try JSONSerialization.jsonObject(with: data) as? Object else { throw invalid }
            return obj
        }
        var m = try object(manifest)
        guard let api = m["api"] as? Int, (3...4).contains(api) else { throw invalid }
        let groups = ["commands", "tools", "events"]
        if let rules {
            guard m.removeValue(forKey: "rulesFile") as? String == "rules.json" else { throw invalid }
            let source = try object(rules)
            guard Set(source.keys) == Set(groups) else { throw invalid }
            for name in groups {
                guard (m[name] as? [Any])?.isEmpty == true else { throw invalid }
                m[name] = source[name]
            }
        }
        var used = false
        for name in groups {
            guard var rows = m[name] as? [Object], rows.count <= 8 else { throw invalid }
            for i in rows.indices {
                guard var action = rows[i]["action"] as? Object else { throw invalid }
                if let ref = action.removeValue(forKey: "scriptFile") {
                    guard ref as? String == "main.js", action["script"] == nil,
                          let script, script.count <= 8192, let js = String(data: script, encoding: .utf8) else { throw invalid }
                    used = true; action["script"] = js; rows[i]["action"] = action
                }
            }
            m[name] = rows
        }
        guard used == (script != nil) else { throw invalid }
        let data = try JSONSerialization.data(withJSONObject: m, options: [.sortedKeys,.withoutEscapingSlashes])
        guard data.count <= 65536 else { throw PluginFailure.limit }
        return data
    }

    private static func expand(_ bytes: [UInt8], size: Int) throws -> Data {
        var stream = z_stream()
        guard !bytes.isEmpty, inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION,
                                           Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw invalid }
        defer { inflateEnd(&stream) }
        var out = [UInt8](repeating: 0, count: size + 1)
        let status = bytes.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                stream.next_in = UnsafeMutablePointer(mutating: src.baseAddress)
                stream.avail_in = uInt(src.count)
                stream.next_out = dst.baseAddress
                stream.avail_out = uInt(dst.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.avail_in == 0, stream.total_out == uLong(size) else { throw invalid }
        return Data(out.prefix(size))
    }

    // JSONDecoder validates grammar/types afterwards; reject ambiguous keys before
    // it can silently collapse them, including keys spelled using Unicode escapes.
    static func checkKeys(_ b: [UInt8]) throws {
        var stack: [Set<String>] = []
        var i = 0
        while i < b.count {
            switch b[i] {
            case 123, 91:
                guard stack.count < 16 else { throw invalid }
                stack.append([])
            case 125, 93:
                guard stack.popLast() != nil else { throw invalid }
            case 34:
                let start = i
                i += 1
                while i < b.count && b[i] != 34 { i += b[i] == 92 ? 2 : 1 }
                guard i < b.count else { throw invalid }
                var j = i + 1
                while j < b.count && [9,10,13,32].contains(b[j]) { j += 1 }
                if j < b.count && b[j] == 58 {
                    guard !stack.isEmpty, let key = try? JSONDecoder().decode(String.self, from: Data(b[start...i])),
                          stack[stack.count - 1].insert(key).inserted else { throw invalid }
                }
            default: break
            }
            i += 1
        }
        guard stack.isEmpty else { throw invalid }
    }
}
