import Foundation
import CryptoKit

// [T-tool-snapshot-text-budget] A snapshot is a preview, not a second
// unbounded owner of a tool's output. Archive the complete UTF-8 bytes before
// replacing the inline text. Chunking bounds the extra write/hash buffer;
// neither a failed write nor cancellation is reported as a saved snapshot.
enum ToolSnapshotTextStorage {
    static let previewUTF8Limit = 8 * 1024
    static let archiveChunkBytes = 64 * 1024

    static func needsArchive(_ text: String) -> Bool {
        text.utf8.prefix(previewUTF8Limit + 1).count > previewUTF8Limit
    }

    static func preview(_ text: String, maxUTF8Bytes: Int = previewUTF8Limit) -> String {
        let limit = max(0, min(maxUTF8Bytes, previewUTF8Limit))
        let truncated = text.utf8.prefix(limit + 1).count > limit
        var bytes = Array(text.utf8.prefix(limit))
        // At a hard byte cut the final Character might continue with a
        // combining scalar/ZWJ outside the window. Drop that uncertain cluster
        // after backing off any incomplete UTF-8 scalar. The archive is exact.
        while !bytes.isEmpty {
            if let result = String(bytes: bytes, encoding: .utf8) {
                return truncated ? String(result.dropLast()) : result
            }
            bytes.removeLast()
        }
        return ""
    }

    /// Keep a durable snapshot's full text intact while producing a bounded
    /// display-only value. Used when no session ID exists or disk archival
    /// fails, so storage pressure cannot reintroduce an unbounded UI owner.
    static func previewSnapshot(_ snapshot: ToolSnapshot) -> ToolSnapshot {
        guard snapshot.type == .text, let text = snapshot.text,
              needsArchive(text) else { return snapshot }
        return ToolSnapshot(type: .text, text: preview(text), mediaRef: snapshot.mediaRef,
                            duration: snapshot.duration, textArchiveRef: snapshot.textArchiveRef,
                            isDisplayPreview: true)
    }

    /// No side effects for images, small text, or snapshots already archived.
    /// The old capture remains the caller's fallback if any write/verification
    /// throws. Only the successful return may replace its in-memory text.
    static func boundedSnapshot(_ snapshot: ToolSnapshot, in directory: URL,
                                relativeDirectory: String) throws -> ToolSnapshot {
        guard snapshot.type == .text, snapshot.textArchiveRef == nil,
              let text = snapshot.text, needsArchive(text) else { return snapshot }
        let url = try archive(text, in: directory)
        let ref = MediaRef(id: url.deletingPathExtension().lastPathComponent,
                           relativePath: relativeDirectory + "/" + url.lastPathComponent,
                           mimeType: "text/plain", originalFileName: "tool-snapshot.txt")
        return ToolSnapshot(type: snapshot.type, text: preview(text),
                            mediaRef: snapshot.mediaRef, duration: snapshot.duration,
                            textArchiveRef: ref, isDisplayPreview: true)
    }

    static func archive(_ text: String, in directory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".snapshot-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Remove only the temporary file this invocation owns. Completed
        // content-addressed archives are immutable and reusable on reload.
        defer { try? fm.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var hash = SHA256()
        var chunk = Data()
        chunk.reserveCapacity(archiveChunkBytes)
        for byte in text.utf8 {
            chunk.append(byte)
            if chunk.count == archiveChunkBytes {
                if Task.isCancelled { throw CancellationError() }
                try handle.write(contentsOf: chunk)
                hash.update(data: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if Task.isCancelled { throw CancellationError() }
        if !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
            hash.update(data: chunk)
        }
        try handle.synchronize()
        try handle.close()
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let archive = directory.appendingPathComponent("tool-snapshot-\(digest).txt")
        if !fm.fileExists(atPath: archive.path) {
            do {
                try fm.moveItem(at: temporary, to: archive)
                return archive
            } catch {
                // Identical concurrent captures may have won the atomic move.
                // Reuse only after checking the winner, never on path alone.
                guard fm.fileExists(atPath: archive.path) else { throw error }
            }
        }
        let existing = try FileHandle(forReadingFrom: archive)
        defer { try? existing.close() }
        var existingHash = SHA256()
        while let bytes = try existing.read(upToCount: archiveChunkBytes), !bytes.isEmpty {
            if Task.isCancelled { throw CancellationError() }
            existingHash.update(data: bytes)
        }
        guard existingHash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return archive
    }
}
