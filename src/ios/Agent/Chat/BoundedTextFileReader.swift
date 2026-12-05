import Foundation

/// Foundation-only: no whole-file Data/String or per-file line array. A Swift
/// Character may have unbounded combining scalars, so cap UTF-8 bytes as well.
enum BoundedTextFileReader {
    static let chunkSize = 32 * 1024
    static let maximumCharacters = 80_000
    enum ReadError: Error { case negativeLimit, invalidUTF8, fileTooLarge, changedDuringRead }

    struct Options {
        let offset: Int
        let lines: Int?
        let maxLength: Int
        let tail: Bool
        var byteBudget: Int { max(4096, 4 * (maxLength + 1)) }
        init(offset: Int = 1, lines: Int? = nil, maxLength: Int, tail: Bool = false) throws {
            guard (lines ?? 0) >= 0, maxLength >= 0 else { throw ReadError.negativeLimit }
            self.offset = max(1, offset)
            self.lines = lines
            self.maxLength = min(maxLength, maximumCharacters)
            self.tail = tail
        }
    }

    struct Diagnostics {
        var bytesVisited: UInt64 = 0
        // Logical live raw-byte payload high-water bound, NOT process RSS.
        var maxBufferedBytes = 0
    }

    struct Result {
        let byteCount: Int
        let totalLines: Int
        let selectedLines: Int
        let displayStart: Int
        let displayEnd: Int
        let content: String
        let truncated: Bool
        let byteLimited: Bool
        let partialHeadLine: Bool
        let nextOffset: Int?
        let binaryPreview: String?
        let options: Options
        let diagnostics: Diagnostics

        func fileOutput(path: String) -> String {
            if let binaryPreview {
                return "[\(path) | \(byteCount) bytes | binary file]\nHex preview: \(binaryPreview)"
            }
            var header = "[\(path) | \(byteCount) bytes | \(totalLines) lines | showing lines \(displayStart)-\(displayEnd) of \(totalLines)"
            if truncated {
                header += " | truncated at \(options.maxLength) chars"
                if byteLimited { header += ", UTF-8 buffer capped at \(options.byteBudget) bytes" }
                if let nextOffset { header += ", next_offset=\(nextOffset)" }
                else if partialHeadLine {
                    // Line offsets cannot resume inside a line. Never silently
                    // skip its remainder by inventing a next_offset.
                    header += ", partial line; use the shell for this oversized line"
                } else { header += ", retry with a smaller lines value" }
            }
            return header + "]\n" + content
        }

        /// Reserve metadata space before clipping the body. A final prefix
        /// hostClamp would throw away the requested end of a tail result.
        func hostOutput(path: String, root: String, outputLimit: Int) -> String {
            if binaryPreview != nil {
                return String(fileOutput(path: path).prefix(max(0, outputLimit)))
            }
            var header = "\(path) (root=\(root.lowercased() == "ish" ? "ish" : "ios"), \(byteCount) bytes, \(totalLines) lines)"
            if options.lines != nil { header += " [showing \(selectedLines) lines]" }
            let prefix = header + "\n\n"
            if !truncated && prefix.count + content.count <= outputLimit { return prefix + content }
            let reservation = "\n…[truncated at \(options.maxLength) characters]"
                + (byteLimited ? " [UTF-8 byte safety limit]" : "")
            // Real filesystem paths fit comfortably in the 15K global cap.
            // Still make the formatter safe for arbitrarily tiny test budgets.
            guard prefix.count + reservation.count <= outputLimit else {
                return String((prefix + reservation).prefix(max(0, outputLimit)))
            }
            let budget = min(options.maxLength, outputLimit - prefix.count - reservation.count)
            let body = BoundedTextFileReader.clip(content, limit: budget, tail: options.tail)
            let marker = "\n…[truncated at \(budget) characters]"
                + (byteLimited ? " [UTF-8 byte safety limit]" : "")
            return prefix + body + marker
        }
    }

    /// Strict incremental UTF-8: reject overlong encodings, surrogates and
    /// values above U+10FFFF, including errors across read chunk boundaries.
    private struct Validator {
        var remaining = 0
        var scalar: UInt32 = 0
        var minimum: UInt32 = 0
        mutating func accept(_ byte: UInt8) throws {
            if remaining == 0 {
                switch byte {
                case 0...0x7f: return
                case 0xc2...0xdf: remaining = 1; scalar = UInt32(byte & 0x1f); minimum = 0x80
                case 0xe0...0xef: remaining = 2; scalar = UInt32(byte & 0x0f); minimum = 0x800
                case 0xf0...0xf4: remaining = 3; scalar = UInt32(byte & 0x07); minimum = 0x10000
                default: throw ReadError.invalidUTF8
                }
            } else {
                guard byte & 0xc0 == 0x80 else { throw ReadError.invalidUTF8 }
                scalar = (scalar << 6) | UInt32(byte & 0x3f)
                remaining -= 1
                if remaining == 0 {
                    guard scalar >= minimum, scalar <= 0x10ffff,
                          !(0xd800...0xdfff).contains(scalar) else { throw ReadError.invalidUTF8 }
                }
            }
        }
    }

    private static func readChunk(_ handle: FileHandle, count: Int,
                                  consume: (Data) throws -> Void) throws -> Int {
        func read() throws -> Int {
            let data = try handle.read(upToCount: count) ?? Data()
            try consume(data)
            return data.count
        }
        #if canImport(ObjectiveC)
        return try autoreleasepool { try read() }
        #else
        return try read()
        #endif
    }

    /// Snapshot prefix only: no total-line scan. Reads at most
    /// min(maxUTF8Bytes, 80_000) + 1 bytes; chunk <= 32 KiB. Errors outside the
    /// prefix intentionally do not reject a preview. A hard byte cut drops the
    /// uncertain last Character, avoiding fractured combining/ZWJ sequences.
    static func readPreview(at url: URL, maxLines: Int = 200, maxUTF8Bytes: Int = 8192) throws -> String {
        guard maxLines >= 0, maxUTF8Bytes >= 0 else { throw ReadError.negativeLimit }
        let budget = min(maxUTF8Bytes, maximumCharacters)
        guard maxLines > 0, budget > 0 else { return "" }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        var validator = Validator()
        var line = 1
        var stoppedAtLine = false
        while bytes.count < budget && !stoppedAtLine {
            let count = try readChunk(handle, count: min(chunkSize, budget - bytes.count)) { data in
                for byte in data {
                    try validator.accept(byte)
                    if byte == 10 {
                        if line == maxLines { stoppedAtLine = true; break }
                        line += 1
                    }
                    bytes.append(byte)
                }
            }
            if count == 0 { break }
        }
        var cut = false
        if !stoppedAtLine && bytes.count == budget {
            cut = !(try handle.read(upToCount: 1) ?? Data()).isEmpty
        }
        if validator.remaining != 0 && !cut { throw ReadError.invalidUTF8 }
        if cut {
            for _ in 0..<3 {
                if String(data: bytes, encoding: .utf8) != nil { break }
                bytes.removeLast()
            }
        }
        guard let text = String(data: bytes, encoding: .utf8) else { throw ReadError.invalidUTF8 }
        return cut ? String(text.dropLast()) : text
    }

    static func read(url: URL, options: Options) throws -> Result {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        // Leave room for a final empty component and 1-based range arithmetic.
        guard size <= UInt64(Int.max - 2) else { throw ReadError.fileTooLarge }
        let byteCount = Int(size)
        try handle.seek(toOffset: 0)
        var diagnostics = Diagnostics()
        var captured = Data()
        var validator = Validator()
        var totalLines = 1
        var selectedBytes = 0
        var visited = 0
        var binaryPreview: String?

        // Probe before validation, then consume it as the first scan chunk.
        func consume(_ data: Data, probe: Bool) throws {
            diagnostics.bytesVisited += UInt64(data.count)
            diagnostics.maxBufferedBytes = max(diagnostics.maxBufferedBytes, captured.count + data.count)
            if probe && data.contains(0) {
                binaryPreview = data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
                return
            }
            for byte in data {
                try validator.accept(byte)
                if !options.tail, totalLines >= options.offset {
                    let relativeLine = totalLines - options.offset
                    let inLines = options.lines.map { relativeLine < $0 } ?? true
                    // Only retain a separator if the next line is selected too.
                    let includeSeparator = options.lines.map { relativeLine < $0 - 1 } ?? true
                    if inLines && (byte != 10 || includeSeparator) {
                        selectedBytes += 1
                        if captured.count < options.byteBudget { captured.append(byte) }
                    }
                }
                if byte == 10 { totalLines += 1 }
            }
            diagnostics.maxBufferedBytes = max(diagnostics.maxBufferedBytes, captured.count + data.count)
        }
        let probeCount = try readChunk(handle, count: min(512, byteCount)) { try consume($0, probe: true) }
        visited += probeCount
        if let binaryPreview {
            return Result(byteCount: byteCount, totalLines: 0, selectedLines: 0,
                          displayStart: 0, displayEnd: 0, content: "", truncated: false,
                          byteLimited: false, partialHeadLine: false, nextOffset: nil,
                          binaryPreview: binaryPreview, options: options, diagnostics: diagnostics)
        }
        while visited < byteCount {
            let count = try readChunk(handle, count: min(chunkSize, byteCount - visited)) { try consume($0, probe: false) }
            guard count > 0 else { throw ReadError.changedDuringRead }
            visited += count
        }
        guard validator.remaining == 0 else { throw ReadError.invalidUTF8 }
        guard try handle.seekToEnd() == size else { throw ReadError.changedDuringRead }

        let startIndex: Int
        let selectedLines: Int
        let byteLimited: Bool
        if options.tail {
            selectedLines = min(options.lines ?? totalLines, totalLines)
            startIndex = totalLines - selectedLines
            // Validation/counting is one full scan; reread only a bounded tail.
            let count = selectedLines == 0 ? 0 : min(byteCount, options.byteBudget)
            try handle.seek(toOffset: UInt64(byteCount - count))
            var remaining = count
            while remaining > 0 {
                let n = try readChunk(handle, count: min(chunkSize, remaining)) { data in
                    captured.append(data)
                    diagnostics.bytesVisited += UInt64(data.count)
                    diagnostics.maxBufferedBytes = max(diagnostics.maxBufferedBytes, captured.count + data.count)
                }
                guard n > 0 else { throw ReadError.changedDuringRead }
                remaining -= n
            }
            // The Kth LF from the end starts a suffix of K component lines.
            var separators = 0
            var suffixStart: Data.Index?
            if selectedLines > 0 && selectedLines < totalLines {
                for index in captured.indices.reversed() where captured[index] == 10 {
                    separators += 1
                    if separators == selectedLines { suffixStart = captured.index(after: index); break }
                }
            }
            byteLimited = selectedLines > 0 && count < byteCount && suffixStart == nil
            if let suffixStart {
                diagnostics.maxBufferedBytes = max(diagnostics.maxBufferedBytes,
                    captured.count + captured.distance(from: suffixStart, to: captured.endIndex))
                captured = Data(captured[suffixStart...])
            }
            guard try handle.seekToEnd() == size else { throw ReadError.changedDuringRead }
        } else {
            startIndex = min(options.offset - 1, totalLines)
            selectedLines = min(options.lines ?? (totalLines - startIndex), totalLines - startIndex)
            byteLimited = selectedBytes > captured.count
        }

        // The full-file validator has checked every byte. A budget edge can
        // straddle at most three continuation bytes of a valid scalar.
        if byteLimited {
            if options.tail {
                while let first = captured.first, first & 0xc0 == 0x80 { captured.removeFirst() }
            } else {
                for _ in 0..<3 {
                    if String(data: captured, encoding: .utf8) != nil { break }
                    captured.removeLast()
                }
            }
        }
        guard var text = String(data: captured, encoding: .utf8) else { throw ReadError.invalidUTF8 }
        // An edge scalar can belong to an unbounded grapheme. Discard that
        // uncertain Character rather than emit a fractured combining sequence.
        if byteLimited { text = options.tail ? String(text.dropFirst()) : String(text.dropLast()) }
        let truncated = byteLimited || text.count > options.maxLength
        var content = text
        if truncated { content = clip(text, limit: options.maxLength, tail: options.tail, force: true) }
        let completeHeadLine = !options.tail && text.prefix(options.maxLength).unicodeScalars.contains(where: { $0.value == 10 })
        let partialHeadLine = truncated && !options.tail && !completeHeadLine
        // Empty *selected* components (including the trailing component after
        // LF) are real lines. An empty truncation, however, has delivered no
        // line unless an LF proved that the first empty head line was whole.
        // In particular max_length=0 must never claim line 1 or skip to line 2.
        let finalEmptyTailLine = options.tail && options.maxLength > 0 && captured.last == 10
        let lineCount: Int
        if selectedLines == 0 || (truncated && content.isEmpty && !completeHeadLine && !finalEmptyTailLine) {
            lineCount = 0
        } else {
            lineCount = 1 + content.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        }
        let displayEnd = options.tail ? totalLines : startIndex + lineCount
        let displayStart = options.tail ? totalLines - lineCount + 1 : startIndex + 1
        let nextOffset = truncated && !options.tail && !partialHeadLine && displayEnd < totalLines ? displayEnd + 1 : nil
        return Result(byteCount: byteCount, totalLines: totalLines, selectedLines: selectedLines,
                      displayStart: displayStart, displayEnd: displayEnd, content: content,
                      truncated: truncated, byteLimited: byteLimited, partialHeadLine: partialHeadLine,
                      nextOffset: nextOffset, binaryPreview: nil, options: options, diagnostics: diagnostics)
    }

    /// Scalar LF indices also handle CRLF (one Swift Character, not "\n").
    private static func clip(_ text: String, limit: Int, tail: Bool, force: Bool = false) -> String {
        guard force || text.count > limit else { return text }
        var content = tail ? String(text.suffix(limit)) : String(text.prefix(limit))
        if tail {
            if let lf = content.unicodeScalars.firstIndex(where: { $0.value == 10 }) {
                content = String(content[content.unicodeScalars.index(after: lf)...])
            }
        } else if let lf = content.unicodeScalars.lastIndex(where: { $0.value == 10 }) {
            content = String(content[..<lf])
        }
        return content
    }
}
