import Foundation
import XCTest
@testable import Minis

final class ProviderInboundRetryJournalTests: XCTestCase {
    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("provider-retry.json"))
    }
    private func record(_ id: String = "i") -> PortableRecord {
        PortableRecord(id: .init(type: "ProviderInstanceV3", id: id),
                       fields: ["label": .string("fixture")],
                       unknownFields: ["future": .json("{\"preserve\":true}")],
                       updatedAt: Date(timeIntervalSince1970: 7))
    }
    func testDeletionSurvivesJournalReopen() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            let event = try journal.receive(instanceID: "i", record: nil)
            XCTAssertEqual(try ProviderInboundRetryJournal(url: url).entries, [event])
        }
    }
    func testNewUpsertSupersedesOldDeleteAcrossReopen() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            let old = try journal.receive(instanceID: "i", record: nil)
            let newest = try journal.receive(instanceID: "i", record: record())
            XCTAssertFalse(journal.isCurrent(old))
            let reopened = try ProviderInboundRetryJournal(url: url)
            XCTAssertEqual(reopened.entries, [newest])
            XCTAssertEqual(reopened.entries.first?.record, record())
        }
    }
    func testNewUpsertSupersedesPinnedFailedDeleteAcrossRestart() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            let queuedDelete = try journal.receive(instanceID: "i", record: nil)
            let pinnedDelete = try journal.observeDeletion(queuedDelete, revision: String(repeating: "c", count: 64))
            let newerUpdate = try journal.receive(instanceID: "i", record: record())
            XCTAssertFalse(journal.isCurrent(pinnedDelete))
            let reopened = try ProviderInboundRetryJournal(url: url)
            XCTAssertEqual(reopened.entries, [newerUpdate])
            XCTAssertEqual(reopened.entries.first?.record?.fields["label"], .string("fixture"))
            XCTAssertThrowsError(try journal.complete(pinnedDelete))
        }
    }
    func testStaleCompletionCannotEraseNewerIntent() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            let old = try journal.receive(instanceID: "i", record: nil)
            let newest = try journal.receive(instanceID: "i", record: record())
            XCTAssertThrowsError(try journal.complete(old))
            XCTAssertEqual(journal.entries, [newest])
            try journal.complete(newest)
            XCTAssertTrue(try ProviderInboundRetryJournal(url: url).entries.isEmpty)
        }
    }
    func testFingerprintIsPinnedAndNotSilentlyUpdated() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            let initial = try journal.receive(instanceID: "i", record: nil)
            let observed = try journal.observeDeletion(initial, revision: String(repeating: "a", count: 64))
            XCTAssertThrowsError(try journal.observeDeletion(observed, revision: String(repeating: "b", count: 64)))
            XCTAssertThrowsError(try journal.complete(initial))
            XCTAssertEqual(try ProviderInboundRetryJournal(url: url).entries, [observed])
        }
    }
    func testFailedWritePreservesPriorBytesAndMemory() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            let event = try journal.receive(instanceID: "i", record: nil)
            let bytes = try Data(contentsOf: url)
            let held = url.appendingPathExtension("held")
            try FileManager.default.moveItem(at: url, to: held)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            XCTAssertThrowsError(try journal.complete(event))
            XCTAssertEqual(journal.entries, [event])
            XCTAssertEqual(try Data(contentsOf: held), bytes)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: held, to: url)
            XCTAssertEqual(try ProviderInboundRetryJournal(url: url).entries, [event])
        }
    }
    func testUnknownVersionsFieldsAndCorruptionAreNotReset() throws {
        try fixture { url in
            for text in ["{\"schemaVersion\":2,\"entries\":[]}",
                         "{\"schemaVersion\":1,\"entries\":[],\"future\":true}", "broken JSON"] {
                let raw = Data(text.utf8)
                try raw.write(to: url)
                XCTAssertThrowsError(try ProviderInboundRetryJournal(url: url))
                XCTAssertEqual(try Data(contentsOf: url), raw)
            }
        }
    }
    func testInvalidAndOversizeRecordsDoNotCreateAFile() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            XCTAssertThrowsError(try journal.receive(instanceID: "different-id", record: record()))
            XCTAssertThrowsError(try journal.receive(instanceID: "bad\0id", record: nil))
            let huge = PortableRecord(id: .init(type: "ProviderInstanceV3", id: "i"),
                                      fields: ["huge": .string(String(repeating: "x", count: ProviderInboundRetryJournal.maximumRecordBytes))], updatedAt: Date())
            XCTAssertThrowsError(try journal.receive(instanceID: "i", record: huge))
            XCTAssertTrue(journal.entries.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }
    func testDistinctInstanceOrderRemainsDeterministic() throws {
        try fixture { url in
            var journal = try ProviderInboundRetryJournal(url: url)
            _ = try journal.receive(instanceID: "a", record: nil)
            _ = try journal.receive(instanceID: "b", record: nil)
            _ = try journal.receive(instanceID: "a", record: record("a"))
            XCTAssertEqual(journal.entries.map(\.instanceID), ["b", "a"])
            XCTAssertEqual(try ProviderInboundRetryJournal(url: url).entries, journal.entries)
        }
    }
}
