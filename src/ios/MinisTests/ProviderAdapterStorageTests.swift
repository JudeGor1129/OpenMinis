import Foundation
import SQLite3
import XCTest
@testable import Minis

final class ProviderAdapterStorageTests: XCTestCase {
    private var db: OpaquePointer!
    private let id = "fixture"
    private func sql(_ text: String) throws {
        let rc = sqlite3_exec(db, text, nil, nil, nil)
        guard rc == SQLITE_OK else { throw FixtureError.sqlite(rc) }
    }
    private enum FixtureError: Error { case sqlite(Int32) }
    override func setUpWithError() throws {
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        try sql("CREATE TABLE provider_instances(id TEXT PRIMARY KEY, label TEXT DEFAULT '')")
        try sql("INSERT INTO provider_instances(id) VALUES ('fixture')")
        try ProviderAdapterBindingStorage.ensureSchema(db: db)
    }
    override func tearDownWithError() throws { sqlite3_close(db); db = nil }
    private func load() throws -> ProviderAdapterBindingStorage.Record {
        try ProviderAdapterBindingStorage.load(db: db, instanceID: id)
    }
    private func value() throws -> ProviderAdapterBinding {
        let p = ProviderAdapterProfile(schemaVersion: 1, profileID: "fixture", revision: 1, wireProtocol: "openai-responses", inferencePath: "responses", modelsPath: nil, authentication: "bearer", headers: [:], bodyDefaults: [:], allowsToolCalls: true)
        return try .make(profile: p, destination: .init(origin: "https://relay.example", basePath: "/v1", allowsLoopbackHTTP: false))
    }
    private func save(_ expected: ProviderAdapterBindingStorage.Record) throws -> ProviderAdapterBindingStorage.Record {
        try ProviderAdapterBindingStorage.save(db: db, instanceID: id, binding: value(), expected: expected)
    }
    private func failure(_ e: ProviderAdapterBindingStorage.Failure, _ action: () throws -> Void) {
        XCTAssertThrowsError(try action()) { XCTAssertEqual($0 as? ProviderAdapterBindingStorage.Failure, e) }
    }
    func testRuntimeSelectNeverAllocatesAndRejectsMissingParent() throws {
        let changes = sqlite3_total_changes(db)
        XCTAssertNil(try ProviderAdapterBindingStorage.readIfPresent(db: db, instanceID: id))
        XCTAssertEqual(sqlite3_total_changes(db), changes)
        failure(.missingInstance) { _ = try ProviderAdapterBindingStorage.readIfPresent(db: db, instanceID: "absent") }
        let empty = try load()
        XCTAssertNil(try ProviderAdapterBindingStorage.readIfPresent(db: db, instanceID: id))
        let saved = try save(empty)
        XCTAssertEqual(try ProviderAdapterBindingStorage.readIfPresent(db: db, instanceID: id), saved.binding)
        _ = try ProviderAdapterBindingStorage.clear(db: db, expected: saved)
        XCTAssertNil(try ProviderAdapterBindingStorage.readIfPresent(db: db, instanceID: id))
    }

    func testRuntimeSelectRejectsCorruptTombstone() throws {
        _ = try load()
        try sql("UPDATE provider_adapter_bindings SET version_token = '000000000000000000000000000000000000'")
        failure(.corruptRecord) { _ = try ProviderAdapterBindingStorage.readIfPresent(db: db, instanceID: id) }
    }

    func testEmptyObservationIsStableAndVersioned() throws {
        let a = try load()
        XCTAssertNil(a.binding)
        XCTAssertEqual(a, try load())
        XCTAssertNotNil(UUID(uuidString: a.versionToken))
    }
    func testCASAndStaleClearRejected() throws {
        let empty = try load()
        let a = try save(empty)
        failure(.conflict) { _ = try save(empty) }
        let b = try save(a)
        failure(.conflict) { _ = try save(a) }
        failure(.conflict) { _ = try ProviderAdapterBindingStorage.clear(db: db, expected: a) }
        XCTAssertEqual(try load(), b)
    }
    func testEmptyToBoundToClearedABARejected() throws {
        let empty = try load()
        let bound = try save(empty)
        let cleared = try ProviderAdapterBindingStorage.clear(db: db, expected: bound)
        XCTAssertNil(cleared.binding)
        XCTAssertNotEqual(empty.versionToken, cleared.versionToken)
        failure(.conflict) { _ = try save(empty) }
        failure(.conflict) { _ = try save(bound) }
        let fresh = try save(cleared)
        XCTAssertEqual(try load(), fresh)
    }
    func testFutureAndDamagedRecordsCannotBeOrdinarilyOverwritten() throws {
        for text in [" {\"bindingVersion\":99,\"future\":true}\n", "broken JSON"] {
            try sql("DELETE FROM provider_adapter_bindings")
            let raw = Data(text.utf8)
            var s: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, ProviderAdapterBindingStorage.insertSQL, -1, &s, nil), SQLITE_OK)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            XCTAssertEqual(sqlite3_bind_text(s, 1, id, -1, transient), SQLITE_OK)
            let rc = raw.withUnsafeBytes { sqlite3_bind_blob(s, 2, $0.baseAddress, Int32($0.count), transient) }
            XCTAssertEqual(rc, SQLITE_OK)
            XCTAssertEqual(sqlite3_bind_text(s, 3, UUID().uuidString, -1, transient), SQLITE_OK)
            XCTAssertEqual(sqlite3_bind_double(s, 4, 1), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(s), SQLITE_DONE)
            sqlite3_finalize(s)
            let record = try load()
            XCTAssertEqual(record.binding?.rawJSON, raw)
            failure(.uneditableRecord) { _ = try save(record) }
            XCTAssertEqual(try load(), record)
            let cleared = try ProviderAdapterBindingStorage.clear(db: db, expected: record)
            XCTAssertNil(cleared.binding)
        }
    }
    func testLegacyReplaceKeepsBinding() throws {
        let saved = try save(load())
        try sql("INSERT OR REPLACE INTO provider_instances VALUES ('fixture','remote label')")
        XCTAssertEqual(try load(), saved)
    }
    func testCleanupFailureRollsBackBothRows() throws {
        let saved = try save(load())
        try sql("CREATE TRIGGER reject_cleanup BEFORE DELETE ON provider_adapter_bindings BEGIN SELECT RAISE(ABORT,'fixture'); END")
        XCTAssertThrowsError(try ProviderAdapterBindingStorage.deleteInstance(db: db, instanceID: id))
        XCTAssertEqual(try load(), saved)
        try sql("DROP TRIGGER reject_cleanup")
        try ProviderAdapterBindingStorage.deleteInstance(db: db, instanceID: id)
        failure(.missingInstance) { _ = try load() }
        try sql("INSERT INTO provider_instances(id) VALUES ('fixture')")
        let fresh = try load()
        XCTAssertNil(fresh.binding)
        XCTAssertNotEqual(fresh.versionToken, saved.versionToken)
    }
    func testNestedTransactionRollbackPreservesBinding() throws {
        let saved = try save(load())
        try sql("BEGIN IMMEDIATE")
        try ProviderAdapterBindingStorage.deleteInstance(db: db, instanceID: id)
        try sql("ROLLBACK")
        XCTAssertEqual(try load(), saved)
    }
    func testReadErrorAndInvalidIDNotEmptyResult() throws {
        failure(.invalidInstanceID) { _ = try ProviderAdapterBindingStorage.load(db: db, instanceID: "bad\0id") }
        try sql("DROP TABLE provider_adapter_bindings")
        XCTAssertThrowsError(try load())
    }
}
