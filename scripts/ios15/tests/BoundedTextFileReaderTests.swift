import Foundation
import XCTest
@testable import BoundedReaderFixtures

/// Only synthetic files. The runner copies the production helper verbatim into
/// a dependency-free Swift package; no Swift algorithm is replaced by Python.
final class BoundedTextFileReaderTests: XCTestCase {
    private typealias Reader = BoundedTextFileReader

    private func withFile<T>(_ bytes: Data, _ body: (URL) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try body(url)
    }

    private func read(_ text: String, offset: Int = 1, lines: Int? = nil,
                      limit: Int = 80_000, tail: Bool = false) throws -> Reader.Result {
        try withFile(Data(text.utf8)) {
            try Reader.read(url: $0, options: .init(offset: offset, lines: lines, maxLength: limit, tail: tail))
        }
    }

    func testUntruncatedWindowsMatchBaselineComponentsIncludingEmptyLines() throws {
        let lineLimits: [Int?] = [nil, 0, 1, 2, Int.max]
        for text in ["", "abc", "a\nb\nc", "a\n\n", "\n", "甲\r\n乙\r\n", "e\u{301}\n🙂\nend"] {
            let all = text.components(separatedBy: "\n")
            for tail in [false, true] {
                for offset in [Int.min, -1, 0, 1, 2, 4, Int.max] {
                    for lines in lineLimits {
                        let start = tail ? all.count - min(lines ?? all.count, all.count)
                            : min(max(1, offset) - 1, all.count)
                        let count = min(lines ?? (all.count - start), all.count - start)
                        let expected = all[start..<(start + count)].joined(separator: "\n")
                        let result = try read(text, offset: offset, lines: lines, tail: tail)
                        XCTAssertEqual(result.content, expected)
                        XCTAssertEqual(result.totalLines, all.count)
                        XCTAssertEqual(result.byteCount, text.utf8.count)
                        XCTAssertEqual(result.selectedLines, count)
                        XCTAssertEqual(result.displayStart, start + 1)
                        XCTAssertEqual(result.displayEnd, start + count)
                        XCTAssertFalse(result.truncated)
                        XCTAssertNil(result.nextOffset)
                    }
                }
            }
        }
    }

    func testHeadPagesWholeLinesWithoutSkipping() throws {
        let text = "aa\nbb\ncccc\nlast"
        let first = try read(text, limit: 7)
        XCTAssertEqual(first.content, "aa\nbb")
        XCTAssertEqual(first.displayStart, 1)
        XCTAssertEqual(first.displayEnd, 2)
        XCTAssertEqual(first.nextOffset, 3)
        let second = try read(text, offset: try XCTUnwrap(first.nextOffset), limit: 80)
        XCTAssertEqual(second.content, "cccc\nlast")
        XCTAssertFalse(second.truncated)
        let offsetPage = try read(text, offset: 2, limit: 4)
        XCTAssertEqual(offsetPage.content, "bb")
        XCTAssertEqual(offsetPage.nextOffset, 3)
    }

    func testPartialSingleLineNeverInventsResumeOffset() throws {
        let result = try read("abcdefghijk\nnext", limit: 4)
        XCTAssertEqual(result.content, "abcd")
        XCTAssertTrue(result.partialHeadLine)
        XCTAssertNil(result.nextOffset)
        XCTAssertTrue(result.fileOutput(path: "fixture").contains("partial line"))
        let tail = try read("abcdefghijk", limit: 4, tail: true)
        XCTAssertEqual(tail.content, "hijk")
        XCTAssertNil(tail.nextOffset)
    }

    func testTailIgnoresOffsetAndKeepsTheActualEnd() throws {
        let result = try read("first\nsecond\nlast", offset: Int.max, lines: 2, limit: 8, tail: true)
        XCTAssertEqual(result.content, "last")
        XCTAssertEqual(result.displayStart, 3)
        XCTAssertEqual(result.displayEnd, 3)
        XCTAssertNil(result.nextOffset)
        let emptyLast = try read("a\nb\n", limit: 1, tail: true)
        XCTAssertEqual(emptyLast.content, "")
        XCTAssertEqual(emptyLast.displayStart, 3)
        XCTAssertEqual(emptyLast.displayEnd, 3)
        XCTAssertTrue(emptyLast.truncated)
    }

    func testCRLFUsesLFLineSemanticsEvenDuringCharacterClipping() throws {
        let head = try read("aa\r\nbb\r\ncc", limit: 4)
        XCTAssertEqual(head.content, "aa\r")
        XCTAssertEqual(head.displayEnd, 1)
        XCTAssertEqual(head.nextOffset, 2)
        let tail = try read("aa\r\nbb\r\ncc", limit: 4, tail: true)
        XCTAssertEqual(tail.content, "cc")
        XCTAssertEqual(tail.displayStart, 3)
    }

    func testZeroLimitsAndNegativeArgumentsNeverTrapOrSkipLines() throws {
        for tail in [false, true] {
            let noLines = try read("a\nb", lines: 0, tail: tail)
            XCTAssertEqual(noLines.content, "")
            XCTAssertEqual(noLines.selectedLines, 0)
            XCTAssertFalse(noLines.truncated)
            let noChars = try read("a\nb", limit: 0, tail: tail)
            XCTAssertEqual(noChars.content, "")
            XCTAssertTrue(noChars.truncated)
            XCTAssertEqual(noChars.displayEnd - noChars.displayStart + 1, 0)
            XCTAssertNil(noChars.nextOffset)
        }
        XCTAssertThrowsError(try Reader.Options(lines: -1, maxLength: 1))
        XCTAssertThrowsError(try Reader.Options(maxLength: -1))
        XCTAssertThrowsError(try Reader.Options(maxLength: Int.min))
        let capped = try Reader.Options(offset: Int.min, lines: Int.max, maxLength: Int.max)
        XCTAssertEqual(capped.offset, 1)
        XCTAssertEqual(capped.maxLength, 80_000)
        XCTAssertEqual(capped.byteBudget, 320_004)
        // An empty file is one empty component, not a missing line.
        XCTAssertEqual(try read("", limit: 0).displayEnd, 1)
        let emptyFirst = try read("\naaaa", limit: 1)
        XCTAssertEqual(emptyFirst.displayEnd, 1)
        XCTAssertEqual(emptyFirst.nextOffset, 2)
    }

    func testUTF8ScalarsAcrossProbeAndReadChunkBoundaries() throws {
        for padding in [509, 510, 511, 512, 32_766, 32_767, 33_277, 33_278, 33_279] {
            let text = String(repeating: "a", count: padding) + "🙂e\u{301}中文\nlast"
            let result = try read(text)
            XCTAssertEqual(result.content, text)
            XCTAssertEqual(result.totalLines, 2)
        }
    }

    func testStrictUTF8RejectsInvalidBytesOutsideRequestedWindow() throws {
        let invalid: [[UInt8]] = [
            [0x80], [0xc0, 0xaf], [0xe0, 0x80, 0x80], [0xed, 0xa0, 0x80],
            [0xf4, 0x90, 0x80, 0x80], [0xf5, 0x80, 0x80, 0x80], [0xe2, 0x28, 0xa1], [0xf0, 0x9f]
        ]
        for bytes in invalid {
            for padding in [511, 33_279] {
                var data = Data("good\n".utf8)
                data.append(Data(repeating: 0x61, count: padding - data.count))
                data.append(contentsOf: bytes)
                try withFile(data) { url in
                    for tail in [false, true] {
                        for lines in [0, 1] {
                            XCTAssertThrowsError(try Reader.read(url: url,
                                options: .init(lines: lines, maxLength: 0, tail: tail))) { error in
                                guard case Reader.ReadError.invalidUTF8 = error else {
                                    return XCTFail("Expected invalidUTF8, got \(error)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testBinaryProbeIsLimitedToFirst512BytesAndHasBoundedHex() throws {
        var data = Data(repeating: 0xff, count: 1024)
        data[511] = 0
        try withFile(data) { url in
            let result = try Reader.read(url: url, options: .init(maxLength: 1))
            XCTAssertEqual(result.binaryPreview?.split(separator: " ").count, 64)
            XCTAssertEqual(result.diagnostics.bytesVisited, 512)
            XCTAssertTrue(result.fileOutput(path: "fixture").contains("binary file"))
            XCTAssertLessThanOrEqual(result.hostOutput(path: "fixture", root: "ios", outputLimit: 20).count, 20)
        }
        var text = Data(repeating: 0x61, count: 512)
        text.append(0)
        try withFile(text) { url in
            let result = try Reader.read(url: url, options: .init(maxLength: 1024))
            XCTAssertNil(result.binaryPreview)
            XCTAssertEqual(result.content.utf8.count, 513)
        }
    }

    func testCombiningAndZWJSequencesHaveAHardByteBudget() throws {
        // One Character can exceed the nominal 4 bytes per Character bound.
        let giant = "e" + String(repeating: "\u{301}", count: 40_000)
        let text = "ok\n" + giant + "\nEND"
        let head = try read(text, limit: 16)
        XCTAssertTrue(head.byteLimited)
        XCTAssertEqual(head.content, "ok")
        XCTAssertEqual(head.nextOffset, 2)
        let tail = try read(text, limit: 16, tail: true)
        XCTAssertTrue(tail.byteLimited)
        XCTAssertEqual(tail.content, "END")
        for result in [head, tail] {
            XCTAssertLessThanOrEqual(result.content.utf8.count, result.options.byteBudget)
            XCTAssertLessThanOrEqual(result.diagnostics.maxBufferedBytes,
                                     2 * result.options.byteBudget + Reader.chunkSize)
        }
        let single = try read(giant, limit: 1)
        XCTAssertEqual(single.content, "")
        XCTAssertNil(single.nextOffset)
        XCTAssertEqual(single.displayEnd, 0)
        let family = "👩‍👩‍👧‍👦"
        let ordinary = try read(family + family + "done", limit: 1)
        XCTAssertEqual(ordinary.content, family)
        XCTAssertFalse(ordinary.byteLimited)
    }

    func testLongSingleLineAndScalarCutsCannotSkipItsRemainder() throws {
        let text = String(repeating: "x", count: 250_000) + "\nlast"
        let head = try read(text, limit: 16)
        XCTAssertEqual(head.content, String(repeating: "x", count: 16))
        XCTAssertTrue(head.byteLimited)
        XCTAssertTrue(head.partialHeadLine)
        XCTAssertNil(head.nextOffset)
        XCTAssertEqual(head.totalLines, 2)
        let end = try read(text, lines: 1, limit: 16, tail: true)
        XCTAssertEqual(end.content, "last")
        XCTAssertFalse(end.truncated)
        for scalar in ["é", "中", "🙂"] {
            let run = String(repeating: scalar, count: 5000)
            for tail in [false, true] {
                let result = try read(run, limit: 3, tail: tail)
                XCTAssertEqual(result.content, String(repeating: scalar, count: 3))
                XCTAssertTrue(result.byteLimited)
                XCTAssertNil(result.nextOffset)
                XCTAssertLessThanOrEqual(result.content.utf8.count, result.options.byteBudget)
            }
        }
    }

    func testLargeFileMetadataAndLogicalBufferRemainBounded() throws {
        try withFile(Data()) { url in
            let writer = try FileHandle(forWritingTo: url)
            let block = Data((String(repeating: "x", count: 1023) + "\n").utf8)
            for _ in 0..<8192 { try writer.write(contentsOf: block) }
            try writer.write(contentsOf: Data("END".utf8))
            try writer.close()
            for tail in [false, true] {
                let result = try Reader.read(url: url, options: .init(maxLength: 2048, tail: tail))
                XCTAssertEqual(result.byteCount, 8_388_611)
                XCTAssertEqual(result.totalLines, 8193)
                XCTAssertTrue(result.truncated)
                XCTAssertLessThanOrEqual(result.content.utf8.count, result.options.byteBudget)
                XCTAssertLessThanOrEqual(result.diagnostics.maxBufferedBytes,
                                         2 * result.options.byteBudget + Reader.chunkSize)
                XCTAssertGreaterThanOrEqual(result.diagnostics.bytesVisited, UInt64(result.byteCount))
                XCTAssertLessThanOrEqual(result.diagnostics.bytesVisited,
                    UInt64(result.byteCount + (tail ? result.options.byteBudget : 0)))
                if tail { XCTAssertTrue(result.content.hasSuffix("END")) }
                else { XCTAssertEqual(result.nextOffset, 3) }
            }
        }
    }

    func testHostFormatterReservesMetadataWithoutLosingTailEnd() throws {
        let text = (0..<100).map { "line-\($0)" }.joined(separator: "\n") + "\nEND"
        let result = try read(text, limit: 200, tail: true)
        let output = result.hostOutput(path: "/fixture", root: "ish", outputLimit: 120)
        XCTAssertLessThanOrEqual(output.count, 120)
        XCTAssertTrue(output.contains("END\n…[truncated"))
        XCTAssertTrue(output.contains("root=ish"))
        XCTAssertEqual(result.hostOutput(path: "/fixture", root: "ios", outputLimit: 0), "")
        for limit in 1...100 {
            XCTAssertLessThanOrEqual(result.hostOutput(path: "/fixture", root: "ios", outputLimit: limit).count, limit)
        }
        let full = try read("a\nb", lines: 1)
        XCTAssertEqual(full.hostOutput(path: "/fixture", root: "IOS", outputLimit: 1000),
                       "/fixture (root=ios, 3 bytes, 2 lines) [showing 1 lines]\n\na")
    }

    func testPreviewIsBoundedAndDoesNotValidateUnrequestedRemainder() throws {
        var data = Data("one\ntwo\n".utf8)
        data.append(0xff)
        try withFile(data) { url in
            XCTAssertEqual(try Reader.readPreview(at: url, maxLines: 1), "one")
            XCTAssertEqual(try Reader.readPreview(at: url, maxLines: 0), "")
            XCTAssertEqual(try Reader.readPreview(at: url, maxUTF8Bytes: 0), "")
            XCTAssertThrowsError(try Reader.readPreview(at: url, maxLines: -1))
            XCTAssertThrowsError(try Reader.readPreview(at: url))
        }
        let giant = "e" + String(repeating: "\u{301}", count: 10_000)
        try withFile(Data(giant.utf8)) { url in
            XCTAssertEqual(try Reader.readPreview(at: url, maxUTF8Bytes: 8192), "")
        }
        try withFile(Data("abc🙂def".utf8)) { url in
            let preview = try Reader.readPreview(at: url, maxUTF8Bytes: 5)
            XCTAssertEqual(preview, "ab")
            XCTAssertLessThanOrEqual(preview.utf8.count, 5)
        }
    }
}
