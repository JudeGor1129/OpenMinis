import Foundation
import SQLite3
import XCTest
@testable import Minis

/// Exercises the real DB actor in the App XCTest target. Uses only temporary
/// files; never ProviderConfigStore.shared, the user's DB, or model accounts.
final class ProviderSnapshotCommitTests: XCTestCase {
    private enum FixtureError: Error { case sqlite(Int32) }
    private func sql(_ handle: OpaquePointer, _ query: String) throws {
        let rc = sqlite3_exec(handle, query, nil, nil, nil)
        guard rc == SQLITE_OK else { throw FixtureError.sqlite(rc) }
    }
    private func fixture(_ body: (ProviderConfigDB, OpaquePointer, URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("providers.db")
        let db = try ProviderConfigDB(url: url)
        var opened: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle = opened else { sqlite3_close(opened); throw FixtureError.sqlite(rc) }
        defer { sqlite3_close(handle) }
        let inserted = await db.upsertInstanceFromInbound(id: "i", label: "fixture", providerType: "openAI", credentialType: "apiKey", customBaseURL: nil, appendV1Suffix: true, imageEndpointMode: nil, imageEndpointResolved: nil, isEnabled: true, sortOrder: 0, secretBlob: nil, secretKind: nil, secretUpdatedAt: nil, createdAt: 1, updatedAt: 1, extrasJson: nil, customUserAgent: nil)
        XCTAssertTrue(inserted)
        try await body(db, handle, url)
    }

    func testFreshSchemaCanCommitAndReopenSnapshot() async throws {
        try await fixture { db, _, url in
            var snapshot = await db.dumpProviderConfig()
            XCTAssertEqual(snapshot.instances.count, 1)
            snapshot.instances[0].label = "after commit"
            let success = await db.bulkReplace(from: snapshot)
            XCTAssertTrue(success)
            let reopened = try ProviderConfigDB(url: url)
            let restored = await reopened.dumpProviderConfig()
            XCTAssertEqual(restored.instances.first?.label, "after commit")
        }
    }

    func testRejectedBindingCleanupRollsBackSnapshotAndMigration() async throws {
        try await fixture { db, handle, url in
            let slot = try await db.adapterBinding(instanceID: "i")
            try sql(handle, "CREATE TRIGGER reject_cleanup BEFORE DELETE ON provider_adapter_bindings BEGIN SELECT RAISE(ABORT,'fixture'); END")
            let success = await db.bulkReplace(from: .empty)
            XCTAssertFalse(success)
            let restored = await db.dumpProviderConfig()
            XCTAssertEqual(restored.instances.map(\.id), ["i"])
            let current = try await db.adapterBinding(instanceID: "i")
            XCTAssertEqual(current, slot)
            let jsonURL = url.deletingLastPathComponent().appendingPathComponent("legacy.json")
            try JSONEncoder().encode(ProviderConfig.empty).write(to: jsonURL)
            let migrated = await db.migrateFromLegacyJSON(at: jsonURL)
            XCTAssertFalse(migrated)
            try sql(handle, "DROP TRIGGER reject_cleanup")
            let retry = await db.bulkReplace(from: .empty)
            XCTAssertTrue(retry)
        }
    }

    func testFailedAndIgnoredWritesDoNotCommitPartialDeletes() async throws {
        try await fixture { db, handle, _ in
            let snapshot = await db.dumpProviderConfig()
            var edited = snapshot
            edited.instances[0].label = "must not land"
            for action in ["ABORT,'fixture'", "IGNORE"] {
                try sql(handle, "CREATE TRIGGER reject_update BEFORE UPDATE ON provider_instances BEGIN SELECT RAISE(\(action)); END")
                let success = await db.bulkReplace(from: edited)
                XCTAssertFalse(success)
                let actual = await db.dumpProviderConfig()
                XCTAssertEqual(actual.instances.first?.label, "fixture")
                try sql(handle, "DROP TRIGGER reject_update")
            }
            let success = await db.bulkReplace(from: edited)
            XCTAssertTrue(success)
        }
    }

    func testMissingColumnIsFailureNotEmptyReadOrDestructiveRepair() async throws {
        try await fixture { db, handle, _ in
            try sql(handle, "ALTER TABLE provider_model_groups RENAME COLUMN added_members_json TO future_members")
            let success = await db.bulkReplace(from: .empty)
            XCTAssertFalse(success)
            let rows = await db.loadAllInstanceRows()
            XCTAssertEqual(rows.count, 1)
            try sql(handle, "SELECT future_members FROM provider_model_groups")
        }
    }

    func testParentUpdateKeepsUnchangedChildRows() async throws {
        try await fixture { db, _, _ in
            let encoded = try JSONEncoder().encode(LLMModel.gpt4oMini)
            let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
            let inserted = await db.upsertEntryFromInbound(id: "entry", providerInstanceId: "i", baseModelJson: text, overridesJson: nil, isCustom: false, isHidden: false, userModifiedAt: nil, sortOrder: 0, updatedAt: 1, extrasJson: nil)
            XCTAssertTrue(inserted)
            var snapshot = await db.dumpProviderConfig()
            XCTAssertEqual(snapshot.modelEntries.count, 1)
            snapshot.instances[0].label = "parent edit"
            let success = await db.bulkReplace(from: snapshot)
            XCTAssertTrue(success)
            let actual = await db.dumpProviderConfig()
            XCTAssertEqual(actual.modelEntries.map(\.uuid), ["entry"])
        }
    }

    func testDuplicateIDsDoNotCommit() async throws {
        try await fixture { db, _, _ in
            var snapshot = await db.dumpProviderConfig()
            snapshot.instances.append(snapshot.instances[0])
            let duplicate = await db.bulkReplace(from: snapshot)
            XCTAssertFalse(duplicate)
            let remaining = await db.loadAllInstanceRows()
            XCTAssertEqual(remaining.count, 1)
        }
    }
}
