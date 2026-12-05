import XCTest
import Foundation
import CryptoKit
@testable import Minis

final class ToolSnapshotTextStorageTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func snapshot(_ text: String) -> ToolSnapshot {
        ToolSnapshot(type: .text, text: text, mediaRef: nil, duration: 1.25)
    }
    private func archive(_ value: ToolSnapshot, at root: URL) throws -> ToolSnapshot {
        try ToolSnapshotTextStorage.boundedSnapshot(value, in: root.appendingPathComponent("sid/attachments"), relativeDirectory: "sid/attachments")
    }
    func testLegacyJSONAndNewArchiveRoundTrip() throws {
        let old = Data(#"{"type":"text","text":"old capture","duration":2.5}"#.utf8)
        let decoded = try JSONDecoder().decode(ToolSnapshot.self, from: old)
        XCTAssertNil(decoded.textArchiveRef)
        XCTAssertNil(decoded.mediaRef)
        XCTAssertNil(decoded.isDisplayPreview)
        XCTAssertEqual(decoded.text, "old capture")
        let compact = try archive(snapshot(String(repeating: "old\n", count: 3000)), at: directory())
        let bytes = try JSONEncoder().encode(compact)
        XCTAssertEqual(try JSONDecoder().decode(ToolSnapshot.self, from: bytes), compact)
        struct Legacy: Decodable { let type: String; let text: String?; let mediaRef: MediaRef? }
        let legacy = try JSONDecoder().decode(Legacy.self, from: bytes)
        XCTAssertEqual(legacy.type, "text")
        XCTAssertEqual(legacy.text, compact.text)
        XCTAssertNil(legacy.mediaRef)
    }
    func testSmallTextAndImagesAreUnchangedWithoutDiskWrites() throws {
        let root = try directory()
        let small = snapshot("small")
        XCTAssertEqual(try archive(small, at: root), small)
        let ref = MediaRef(id: "image", relativePath: "sid/browser/image.jpg", mimeType: "image/jpeg", originalFileName: nil)
        let image = ToolSnapshot(type: .image, text: String(repeating: "x", count: 12000), mediaRef: ref, duration: 3)
        XCTAssertEqual(try archive(image, at: root), image)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let exact = snapshot(String(repeating: "a", count: 8192))
        XCTAssertEqual(try archive(exact, at: root), exact)
        XCTAssertNotNil(try archive(snapshot(String(repeating: "a", count: 8193)), at: root).textArchiveRef)
    }
    func testLargeCaptureIsByteExactAndPreviewIsBounded() throws {
        let root = try directory()
        let original = String(repeating: "汉🙂e\u{301}\n", count: 20000)
        let compact = try archive(snapshot(original), at: root)
        let ref = try XCTUnwrap(compact.textArchiveRef)
        XCTAssertNil(compact.mediaRef)
        XCTAssertEqual(compact.duration, 1.25)
        XCTAssertLessThanOrEqual(try XCTUnwrap(compact.text).utf8.count, 8192)
        XCTAssertTrue(original.hasPrefix(compact.text!))
        XCTAssertEqual(compact.isDisplayPreview, true)
        XCTAssertNil(snapshot(original).isDisplayPreview)
        let saved = try Data(contentsOf: root.appendingPathComponent(ref.relativePath))
        XCTAssertEqual(saved, Data(original.utf8))
        let hash = SHA256.hash(data: saved).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(ref.relativePath.hasSuffix("tool-snapshot-\(hash).txt"))
        XCTAssertEqual(ref.mimeType, "text/plain")
    }
    func testDuplicatesAndLaterCapturesKeepHistoricalBytes() throws {
        let root = try directory()
        let original = snapshot(String(repeating: "capture\n", count: 3000))
        let first = try archive(original, at: root)
        XCTAssertEqual(try archive(original, at: root), first)
        XCTAssertEqual(try archive(first, at: root), first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("sid/attachments").path).count, 1)
        let later = try archive(snapshot(String(repeating: "later\n", count: 3000)), at: root)
        XCTAssertNotEqual(later.textArchiveRef, first.textArchiveRef)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(first.textArchiveRef!.relativePath), encoding: .utf8), original.text)
    }
    func testMissingArchiveStillProducesMarkedBoundedPreview() {
        let giant = "a" + String(repeating: "\u{301}", count: 100000)
        let original = snapshot(giant)
        let display = ToolSnapshotTextStorage.previewSnapshot(original)
        XCTAssertEqual(display.isDisplayPreview, true)
        XCTAssertNil(display.textArchiveRef)
        XCTAssertEqual(original.text, giant)
        XCTAssertLessThanOrEqual(display.text!.utf8.count, 8192)
    }
    func testPreviewBoundsUTF8AndHugeGraphemes() {
        let text = String(repeating: "🙂汉", count: 2000)
        for limit in [0, 1, 2, 3, 4, 5, 7, 8, 8191, 8192, 9000] {
            let result = ToolSnapshotTextStorage.preview(text, maxUTF8Bytes: limit)
            XCTAssertLessThanOrEqual(result.utf8.count, min(limit, 8192))
            XCTAssertTrue(text.hasPrefix(result))
            XCTAssertFalse(result.contains("\u{FFFD}"))
        }
        XCTAssertEqual(ToolSnapshotTextStorage.preview(text, maxUTF8Bytes: -1), "")
        let giant = "a" + String(repeating: "\u{301}", count: 100000)
        XCTAssertTrue(ToolSnapshotTextStorage.needsArchive(giant))
        XCTAssertLessThanOrEqual(ToolSnapshotTextStorage.preview(giant).utf8.count, 8192)
    }
    func testCorruptArchiveFallsBackToBoundedPreview() async throws {
        let root = try directory()
        let original = snapshot(String(repeating: "large", count: 4000))
        let store = ChatStore(root: root)
        let first = await store.boundedDisplaySnapshot(original, sessionId: "sid")
        let ref = try XCTUnwrap(first.textArchiveRef)
        let path = root.appendingPathComponent(ref.relativePath)
        try Data("damaged".utf8).write(to: path)
        let fallback = await store.boundedDisplaySnapshot(original, sessionId: "sid")
        XCTAssertLessThanOrEqual(fallback.text!.utf8.count, 8192)
        XCTAssertNil(fallback.textArchiveRef)
        XCTAssertEqual(fallback.isDisplayPreview, true)
        XCTAssertEqual(original.text, String(repeating: "large", count: 4000))
        let records = await store.dirtyRecords()
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "damaged")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: path.deletingLastPathComponent().path).contains { $0.hasSuffix(".tmp") })
    }
    func testWriteFailureKeepsCompleteOriginal() async throws {
        let root = try directory()
        try Data("not a directory".utf8).write(to: root.appendingPathComponent("sid"))
        let original = snapshot(String(repeating: "complete", count: 3000))
        let store = ChatStore(root: root)
        let fallback = await store.boundedDisplaySnapshot(original, sessionId: "sid")
        XCTAssertLessThanOrEqual(fallback.text!.utf8.count, 8192)
        XCTAssertNil(fallback.textArchiveRef)
        XCTAssertEqual(fallback.isDisplayPreview, true)
        XCTAssertEqual(original.text, String(repeating: "complete", count: 3000))
        let records = await store.dirtyRecords()
        XCTAssertTrue(records.isEmpty)
    }
    func testClearingChatRemovesOnlyTheHiddenSnapshotCache() async throws {
        let root = try directory()
        let store = ChatStore(root: root)
        let cache = root.appendingPathComponent("sid/.tool-snapshot-cache", isDirectory: true)
        let attachments = root.appendingPathComponent("sid/attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: cache.appendingPathComponent("snapshot.txt"))
        let userAttachment = attachments.appendingPathComponent("user.txt")
        try Data("keep".utf8).write(to: userAttachment)
        await store.deleteToolSnapshotCache(sessionId: "sid")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertEqual(try String(contentsOf: userAttachment, encoding: .utf8), "keep")
    }
    func testActorAdapterCreatesHiddenLocalCacheWithoutSync() async throws {
        let root = try directory()
        let store = ChatStore(root: root)
        let original = snapshot(String(repeating: "persistent", count: 2000))
        let compact = await store.boundedDisplaySnapshot(original, sessionId: "sid")
        let ref = try XCTUnwrap(compact.textArchiveRef)
        XCTAssertTrue(ref.relativePath.hasPrefix("sid/.tool-snapshot-cache/"))
        XCTAssertNil(compact.mediaRef)
        let records = await store.dirtyRecords()
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(ref.relativePath), encoding: .utf8), original.text)
        let again = await store.boundedDisplaySnapshot(compact, sessionId: "sid")
        XCTAssertEqual(again, compact)
        let finalRecords = await store.dirtyRecords()
        XCTAssertTrue(finalRecords.isEmpty)
    }
    func testCancellationLeavesNoArchiveOrTemporaryFile() async throws {
        let root = try directory()
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try ToolSnapshotTextStorage.archive(String(repeating: "cancel", count: 20000), in: root)
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
    func testMessageHistoryRebuildsLocalCacheAfterCopy() async throws {
        let source = try directory()
        let destination = try directory()
        let original = snapshot("BEGIN\n" + String(repeating: "x", count: 1_100_000) + "\nEND")
        let store = ChatStore(root: source)
        let display = await store.boundedDisplaySnapshot(original, sessionId: "a")
        XCTAssertNotNil(display.textArchiveRef)
        let messageBytes = try JSONEncoder().encode(original)
        try FileManager.default.removeItem(at: source)
        let copied = try JSONDecoder().decode(ToolSnapshot.self, from: messageBytes)
        XCTAssertEqual(copied, original)
        XCTAssertNil(copied.textArchiveRef)
        let newStore = ChatStore(root: destination)
        let rebuilt = await newStore.boundedDisplaySnapshot(copied, sessionId: "b")
        let ref = try XCTUnwrap(rebuilt.textArchiveRef)
        XCTAssertTrue(ref.relativePath.hasPrefix("b/.tool-snapshot-cache/"))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent(ref.relativePath), encoding: .utf8), original.text)
    }
    func testRemoteDisplayUsesSameHiddenBoundedCache() async throws {
        let root = try directory()
        let store = ChatStore(root: root)
        let original = snapshot(String(repeating: "remote file input\n", count: 20000))
        let display = await store.boundedDisplaySnapshot(original, sessionId: "remote")
        let ref = try XCTUnwrap(display.textArchiveRef)
        XCTAssertTrue(ref.relativePath.hasPrefix("remote/.tool-snapshot-cache/"))
        XCTAssertLessThanOrEqual(display.text!.utf8.count, 8192)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(ref.relativePath), encoding: .utf8), original.text)
        let records = await store.dirtyRecords()
        XCTAssertTrue(records.isEmpty)
    }
    func testConcurrentDuplicatesUseOneVerifiedArchive() async throws {
        let root = try directory()
        let original = snapshot(String(repeating: "same", count: 20000))
        let results = try await withThrowingTaskGroup(of: ToolSnapshot.self) { group in
            for _ in 0..<4 {
                group.addTask { try ToolSnapshotTextStorage.boundedSnapshot(original, in: root, relativeDirectory: "sid") }
            }
            var values: [ToolSnapshot] = []
            for try await value in group { values.append(value) }
            return values
        }
        XCTAssertEqual(results.count, 4)
        XCTAssertTrue(results.allSatisfy { $0 == results.first })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }
}
