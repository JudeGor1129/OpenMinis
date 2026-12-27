import Foundation
import SQLite3

/// Local-only companion table, intentionally without a cascading FK. The legacy
/// provider upsert uses REPLACE; a label/sync update must NOT delete a binding.
/// Explicit instance removal clears both records in one savepoint instead.
enum ProviderAdapterBindingStorage {
    struct Record: Equatable, Sendable {
        let instanceID: String
        let binding: ProviderAdapterBinding?
        let versionToken: String
    }
    enum Failure: Error, Equatable {
        case unavailable, invalidInstanceID, missingInstance, conflict, corruptRecord
        case uneditableRecord
        case sqlite(Int32)
    }

    // Portable tests execute these literal production statements unchanged.
    static let createSQL = """
        CREATE TABLE IF NOT EXISTS provider_adapter_bindings (
            instance_id TEXT PRIMARY KEY NOT NULL,
            raw_json BLOB CHECK (raw_json IS NULL OR (typeof(raw_json) = 'blob' AND length(raw_json) BETWEEN 1 AND 131072)),
            version_token TEXT NOT NULL CHECK (typeof(version_token) = 'text' AND length(version_token) = 36),
            updated_at REAL NOT NULL
        )
        """
    static let loadSQL = """
        SELECT b.raw_json, b.version_token, b.instance_id FROM provider_instances AS p
        LEFT JOIN provider_adapter_bindings AS b ON b.instance_id = p.id
        WHERE p.id = ?1
        """
    static let insertSQL = """
        INSERT INTO provider_adapter_bindings (instance_id, raw_json, version_token, updated_at)
        SELECT ?1, ?2, ?3, ?4 WHERE EXISTS (SELECT 1 FROM provider_instances WHERE id = ?1)
        ON CONFLICT(instance_id) DO NOTHING
        """
    static let updateSQL = """
        UPDATE provider_adapter_bindings SET raw_json = ?2, version_token = ?3, updated_at = ?4
        WHERE instance_id = ?1 AND version_token = ?5 AND raw_json IS ?6
          AND EXISTS (SELECT 1 FROM provider_instances WHERE id = ?1)
        """
    static let clearSQL = """
        UPDATE provider_adapter_bindings SET raw_json = NULL, version_token = ?2, updated_at = ?3
        WHERE instance_id = ?1 AND version_token = ?4 AND raw_json IS ?5
          AND EXISTS (SELECT 1 FROM provider_instances WHERE id = ?1)
        """
    static let deleteInstanceSQL = "DELETE FROM provider_instances WHERE id = ?1"
    static let deleteOrphanSQL = "DELETE FROM provider_adapter_bindings WHERE instance_id = ?1"
    static let beginDeleteSQL = "SAVEPOINT minis_adapter_instance_delete"
    static let finishDeleteSQL = "RELEASE SAVEPOINT minis_adapter_instance_delete"
    static let rollbackDeleteSQL = "ROLLBACK TO SAVEPOINT minis_adapter_instance_delete"

    static func ensureSchema(db: OpaquePointer) throws {
        try execute(db, createSQL)
        // An incompatible existing table must cause an error, not a reset.
        let s = try prepare(db, loadSQL)
        sqlite3_finalize(s)
    }

    /// Runtime lookup never allocates a tombstone row. An absent row means
    /// there is no adapter configured; storage/schema failures still throw.
    static func readIfPresent(db: OpaquePointer, instanceID: String) throws -> ProviderAdapterBinding? {
        try validateID(instanceID)
        return try readRecord(db: db, instanceID: instanceID)?.binding
    }

    /// Every observation, including an empty slot, has a persisted version token.
    /// Clears retain a tombstone so even an empty editor cannot win an ABA race.
    /// This read may allocate an empty slot; errors never masquerade as absence.
    static func load(db: OpaquePointer, instanceID: String) throws -> Record {
        try validateID(instanceID)
        // Allocate once without replacing any existing (including unknown) bytes.
        let initial = try prepare(db, insertSQL)
        defer { sqlite3_finalize(initial) }
        try bind(instanceID, at: 1, to: initial)
        try check(sqlite3_bind_null(initial, 2))
        try bind(UUID().uuidString, at: 3, to: initial)
        try check(sqlite3_bind_double(initial, 4, Date().timeIntervalSince1970))
        let inserted = sqlite3_step(initial)
        guard inserted == SQLITE_DONE else { throw Failure.sqlite(inserted) }
        guard let record = try readRecord(db: db, instanceID: instanceID) else { throw Failure.corruptRecord }
        return record
    }

    private static func readRecord(db: OpaquePointer, instanceID: String) throws -> Record? {
        let s = try prepare(db, loadSQL)
        defer { sqlite3_finalize(s) }
        try bind(instanceID, at: 1, to: s)
        let rc = sqlite3_step(s)
        guard rc == SQLITE_ROW else {
            if rc == SQLITE_DONE { throw Failure.missingInstance }
            throw Failure.sqlite(rc)
        }
        // A parent with no companion is the NULL side of the LEFT JOIN.
        guard sqlite3_column_type(s, 2) != SQLITE_NULL else { return nil }
        guard sqlite3_column_type(s, 1) == SQLITE_TEXT,
              sqlite3_column_bytes(s, 1) == 36,
              let tokenText = sqlite3_column_text(s, 1) else { throw Failure.corruptRecord }
        let count = Int(sqlite3_column_bytes(s, 0))
        let token = String(cString: tokenText)
        guard token.utf8.count == 36, UUID(uuidString: token) != nil else { throw Failure.corruptRecord }
        let binding: ProviderAdapterBinding?
        if sqlite3_column_type(s, 0) == SQLITE_NULL {
            binding = nil
        } else {
            guard sqlite3_column_type(s, 0) == SQLITE_BLOB, count > 0,
                  count <= ProviderAdapterBinding.maximumBytes,
                  let pointer = sqlite3_column_blob(s, 0) else { throw Failure.corruptRecord }
            binding = try ProviderAdapterBinding(preserving: Data(bytes: pointer, count: count))
        }
        return Record(instanceID: instanceID, binding: binding, versionToken: token)
    }

    /// Writes require the exact record observed by the editor. A fresh nonce on
    /// each write also prevents a stale editor winning after clear + recreate.
    /// No await is allowed while borrowing the owning DB actor's handle.
    static func save(db: OpaquePointer, instanceID: String, binding: ProviderAdapterBinding,
                     expected: Record) throws -> Record {
        try validateID(instanceID)
        if !binding.isScriptReceipt { _ = try binding.resolve() }
        guard expected.instanceID == instanceID else { throw Failure.conflict }
        // Never normalize/overwrite a future or damaged record via ordinary
        // save. Explicit clear is the only escape hatch for inspected bytes.
        let current = try load(db: db, instanceID: instanceID)
        guard current == expected else { throw Failure.conflict }
        if let oldBinding = current.binding {
            guard oldBinding.isScriptReceipt == binding.isScriptReceipt else { throw Failure.uneditableRecord }
            do { if !oldBinding.isScriptReceipt { _ = try oldBinding.resolve() } }
            catch { throw Failure.uneditableRecord }
        }
        let token = UUID().uuidString
        let s = try prepare(db, updateSQL)
        defer { sqlite3_finalize(s) }
        try bind(instanceID, at: 1, to: s)
        try bind(binding.rawJSON, at: 2, to: s)
        try bind(token, at: 3, to: s)
        try check(sqlite3_bind_double(s, 4, Date().timeIntervalSince1970))
        try bind(expected.versionToken, at: 5, to: s)
        if let old = expected.binding { try bind(old.rawJSON, at: 6, to: s) }
        else { try check(sqlite3_bind_null(s, 6)) }
        let rc = sqlite3_step(s)
        guard rc == SQLITE_DONE else { throw Failure.sqlite(rc) }
        guard sqlite3_changes(db) == 1 else { throw Failure.conflict }
        return Record(instanceID: instanceID, binding: binding, versionToken: token)
    }

    /// Absence in legacy sync data is NOT a clear command. Explicit removal is
    /// permitted even for unknown schemas, but only for the inspected record.
    static func clear(db: OpaquePointer, expected: Record) throws -> Record {
        try validateID(expected.instanceID)
        let s = try prepare(db, clearSQL)
        defer { sqlite3_finalize(s) }
        try bind(expected.instanceID, at: 1, to: s)
        let token = UUID().uuidString
        try bind(token, at: 2, to: s)
        try check(sqlite3_bind_double(s, 3, Date().timeIntervalSince1970))
        try bind(expected.versionToken, at: 4, to: s)
        if let old = expected.binding { try bind(old.rawJSON, at: 5, to: s) }
        else { try check(sqlite3_bind_null(s, 5)) }
        let rc = sqlite3_step(s)
        guard rc == SQLITE_DONE else { throw Failure.sqlite(rc) }
        guard sqlite3_changes(db) == 1 else { throw Failure.conflict }
        return Record(instanceID: expected.instanceID, binding: nil, versionToken: token)
    }

    static func deleteInstance(db: OpaquePointer, instanceID: String) throws {
        try validateID(instanceID)
        try execute(db, beginDeleteSQL)
        do {
            for (index, sql) in [deleteInstanceSQL, deleteOrphanSQL].enumerated() {
                let s = try prepare(db, sql)
                defer { sqlite3_finalize(s) }
                try bind(instanceID, at: 1, to: s)
                let rc = sqlite3_step(s)
                guard rc == SQLITE_DONE else { throw Failure.sqlite(rc) }
                if index == 0 {
                    // A BEFORE DELETE trigger may use RAISE(IGNORE), which
                    // returns SQLITE_DONE without removing the parent. Never
                    // proceed to binding cleanup or report success in that case.
                    let removedParent = sqlite3_changes(db) == 1
                    if !removedParent {
                        let probe = try prepare(db, "SELECT 1 FROM provider_instances WHERE id = ?1")
                        defer { sqlite3_finalize(probe) }
                        try bind(instanceID, at: 1, to: probe)
                        let probeResult = sqlite3_step(probe)
                        guard probeResult == SQLITE_DONE else {
                            if probeResult != SQLITE_ROW { throw Failure.sqlite(probeResult) }
                            throw Failure.conflict
                        }
                    }
                } else {
                    let probe = try prepare(db, "SELECT 1 FROM provider_adapter_bindings WHERE instance_id = ?1")
                    defer { sqlite3_finalize(probe) }
                    try bind(instanceID, at: 1, to: probe)
                    let probeResult = sqlite3_step(probe)
                    guard probeResult == SQLITE_DONE else { throw Failure.conflict }
                }
            }
            try execute(db, finishDeleteSQL)
        } catch {
            // Cleanup failure must not commit a deleted parent + stale binding.
            // Never RELEASE (commit) a savepoint whose rollback failed.
            try execute(db, rollbackDeleteSQL)
            try execute(db, finishDeleteSQL)
            throw error
        }
    }

    private static func validateID(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 128, !id.utf8.contains(0) else {
            throw Failure.invalidInstanceID
        }
    }
    private static func check(_ rc: Int32) throws {
        guard rc == SQLITE_OK else { throw Failure.sqlite(rc) }
    }
    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var s: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &s, nil)
        guard rc == SQLITE_OK, let s else {
            sqlite3_finalize(s)
            throw Failure.sqlite(rc)
        }
        return s
    }
    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }
    private static func bind(_ text: String, at index: Int32, to s: OpaquePointer) throws {
        try check(sqlite3_bind_text(s, index, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }
    private static func bind(_ data: Data, at index: Int32, to s: OpaquePointer) throws {
        let rc = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(s, index, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        try check(rc)
    }
}
