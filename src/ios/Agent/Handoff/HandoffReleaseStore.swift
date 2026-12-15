import Darwin
import Foundation

/// Serialises Handoff writes; durable before-images are written before the
/// first mutation. Content checks are repeated inside coordinated writes.
actor HandoffReleaseStore {
    static let shared = HandoffReleaseStore()
    enum Choice: String, CaseIterable, Identifiable {
        case skip, importNew, replace
        var id: String { rawValue }
        var title: String {
            switch self { case .skip: return AppLocalized("Keep local / skip"); case .importNew: return AppLocalized("Import new"); case .replace: return AppLocalized("Replace local (undo available)") }
        }
    }
    struct Row: Identifiable {
        let document: HandoffReleaseReceiver.Document
        let localHash: String?
        var id: String { document.id }
        var identical: Bool { localHash == document.item.contentHash }
    }
    struct Preview {
        let opened: HandoffReleaseReceiver.Opened
        let rows: [Row]
    }
    private struct Entry: Codable {
        let name: String
        let before: Data?
        let afterHash: String
    }
    private struct Receipt: Codable {
        let created: Date
        let entries: [Entry]
    }
    private var root: URL { AIChatViewModel.minisMemoryPersistentDir }
    private var receiptURL: URL {
        AppDirectories.applicationSupport.appendingPathComponent("HandoffRelease/undo.json")
    }

    func availableNames() throws -> [String] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { HandoffReleasePolicy.kind(for: $0) != nil }.sorted()
    }
    func selectedDocuments(_ names: Set<String>) throws -> [(String, Data)] {
        guard !names.isEmpty, names.count <= HandoffReleasePolicy.maxItems else { throw HandoffReleaseError.nothingSelected }
        var result: [(String, Data)] = [], count = 0
        for name in names.sorted() {
            guard let data = try read(name) else { throw HandoffReleaseError.unsafeFile }
            count += data.count
            guard count <= HandoffReleasePolicy.maxPayloadBytes else { throw HandoffReleaseError.limitExceeded }
            result.append((name, data))
        }
        return result
    }
    func preview(_ opened: HandoffReleaseReceiver.Opened) throws -> Preview {
        let rows = try opened.documents.map { document in
            Row(document: document, localHash: try read(document.name).map { HandoffHash.sha256Hex($0) })
        }
        return Preview(opened: opened, rows: rows)
    }
    func apply(_ preview: Preview, choices: [String: Choice]) async throws -> Int {
        try await BackupActivityLock.shared.withLock(.restore) {
            guard await MainActor.run(body: { !SessionLockStore.shared.appIsLocked }) else {
                throw HandoffReleaseError.unsafeFile
            }
            return try await self.applyLocked(preview, choices: choices)
        }
    }
    private func applyLocked(_ preview: Preview, choices: [String: Choice]) throws -> Int {
        guard choices.keys.allSatisfy({ key in preview.rows.contains { $0.id == key } }) else { throw HandoffReleaseError.invalidPackage }
        let selected = preview.rows.filter { (choices[$0.id] ?? .skip) != .skip }
        guard !selected.isEmpty else { throw HandoffReleaseError.nothingSelected }
        // A second import must not silently discard the last recovery receipt.
        if try currentReceipt() != nil { throw HandoffReleaseError.interrupted }
        var entries: [Entry] = []
        for row in selected {
            let before = try read(row.document.name)
            guard before.map({ HandoffHash.sha256Hex($0) }) == row.localHash else { throw HandoffReleaseError.localChanged }
            let choice = choices[row.id] ?? .skip
            guard !row.identical, (before == nil && choice == .importNew) || (before != nil && choice == .replace),
                  HandoffHash.sha256Hex(row.document.data) == row.document.item.contentHash else { throw HandoffReleaseError.invalidPackage }
            entries.append(Entry(name: row.document.name, before: before, afterHash: row.document.item.contentHash))
        }
        guard entries.reduce(0, { $0 + ($1.before?.count ?? 0) }) <= HandoffReleasePolicy.maxPayloadBytes else {
            throw HandoffReleaseError.limitExceeded
        }
        try save(Receipt(created: Date(), entries: entries))
        do {
            for row in selected {
                try write(row.document.name, data: row.document.data, expected: row.localHash)
            }
        } catch {
            // Retain the receipt even on partial failure. Undo accepts either
            // the unchanged before-image or the imported after-image.
            throw HandoffReleaseError.interrupted
        }
        return selected.count
    }
    func canUndo() throws -> Bool { try currentReceipt() != nil }
    func undo() async throws -> Int {
        try await BackupActivityLock.shared.withLock(.restore) {
            guard await MainActor.run(body: { !SessionLockStore.shared.appIsLocked }) else {
                throw HandoffReleaseError.unsafeFile
            }
            return try await self.undoLocked()
        }
    }
    private func undoLocked() throws -> Int {
        guard let receipt = try currentReceipt() else { throw HandoffReleaseError.undoUnavailable }
        for e in receipt.entries {
            let digest = try read(e.name).map { HandoffHash.sha256Hex($0) }
            guard digest == e.afterHash || digest == e.before.map({ HandoffHash.sha256Hex($0) }) else {
                throw HandoffReleaseError.localChanged
            }
        }
        for e in receipt.entries {
            let digest = try read(e.name).map { HandoffHash.sha256Hex($0) }
            if digest == e.before.map({ HandoffHash.sha256Hex($0) }) { continue }
            try write(e.name, data: e.before, expected: e.afterHash)
        }
        try FileManager.default.removeItem(at: receiptURL)
        return receipt.entries.count
    }
    /// Explicit UI confirmation required; does not mutate imported documents.
    func discardUndo() throws {
        if FileManager.default.fileExists(atPath: receiptURL.path) { try FileManager.default.removeItem(at: receiptURL) }
    }
    private func save(_ receipt: Receipt) throws {
        let dir = receiptURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        var protected = dir
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try protected.setResourceValues(values)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        let encoded = try encoder.encode(receipt)
        guard encoded.count <= 24 * 1024 * 1024 else { throw HandoffReleaseError.limitExceeded }
        try encoded.write(to: receiptURL, options: [.atomic, .completeFileProtection])
    }
    private func currentReceipt() throws -> Receipt? {
        guard FileManager.default.fileExists(atPath: receiptURL.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: receiptURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 24 * 1024 * 1024 else { throw HandoffReleaseError.unsafeFile }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL))
        guard receipt.created <= Date().addingTimeInterval(300) else { throw HandoffReleaseError.invalidPackage }
        guard Date().timeIntervalSince(receipt.created) <= HandoffReleasePolicy.undoLifetime else {
            // Expired before-images are not retained indefinitely.
            try FileManager.default.removeItem(at: receiptURL)
            return nil
        }
        guard !receipt.entries.isEmpty, receipt.entries.count <= HandoffReleasePolicy.maxItems,
              Set(receipt.entries.map(\.name)).count == receipt.entries.count else { throw HandoffReleaseError.invalidPackage }
        for e in receipt.entries {
            guard HandoffReleasePolicy.kind(for: e.name) != nil, HandoffReleasePolicy.validHash(e.afterHash),
                  (e.before?.count ?? 0) <= HandoffReleasePolicy.maxDocumentBytes else { throw HandoffReleaseError.invalidPackage }
        }
        guard receipt.entries.reduce(0, { $0 + ($1.before?.count ?? 0) }) <= HandoffReleasePolicy.maxPayloadBytes else {
            throw HandoffReleaseError.invalidPackage
        }
        return receipt
    }

    private func directory(create: Bool) throws -> Int32? {
        if create { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let fd = root.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
        if fd < 0 {
            if !create && errno == ENOENT { return nil }
            throw HandoffReleaseError.unsafeFile
        }
        return fd
    }
    private func read(_ name: String) throws -> Data? {
        guard HandoffReleasePolicy.kind(for: name) != nil else { throw HandoffReleaseError.unsafeFile }
        guard let dir = try directory(create: false) else { return nil }
        defer { Darwin.close(dir) }
        return try read(name, directory: dir)
    }
    private func read(_ name: String, directory: Int32) throws -> Data? {
        let fd = name.withCString { openat(directory, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw HandoffReleaseError.unsafeFile
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size >= 0, info.st_size <= HandoffReleasePolicy.maxDocumentBytes else { throw HandoffReleaseError.unsafeFile }
        let data = try handle.read(upToCount: HandoffReleasePolicy.maxDocumentBytes + 1) ?? Data()
        guard data.count <= HandoffReleasePolicy.maxDocumentBytes, String(data: data, encoding: .utf8) != nil else {
            throw HandoffReleaseError.unsafeFile
        }
        return data
    }
    private func write(_ name: String, data: Data?, expected: String?) throws {
        guard HandoffReleasePolicy.kind(for: name) != nil else { throw HandoffReleaseError.unsafeFile }
        var coordinationError: NSError?, operationError: Error?
        NSFileCoordinator().coordinate(writingItemAt: root.appendingPathComponent(name), options: [], error: &coordinationError) { _ in
            do {
                guard let dir = try directory(create: true) else { throw HandoffReleaseError.unsafeFile }
                defer { Darwin.close(dir) }
                guard try read(name, directory: dir).map({ HandoffHash.sha256Hex($0) }) == expected else {
                    throw HandoffReleaseError.localChanged
                }
                if let data = data {
                    let temporary = ".handoff-\(UUID().uuidString)"
                    let fd = temporary.withCString { openat(dir, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600)) }
                    guard fd >= 0 else { throw HandoffReleaseError.unsafeFile }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer {
                        try? handle.close()
                        _ = temporary.withCString { unlinkat(dir, $0, 0) }
                    }
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                    guard try read(name, directory: dir).map({ HandoffHash.sha256Hex($0) }) == expected else {
                        throw HandoffReleaseError.localChanged
                    }
                    let result = temporary.withCString { source in name.withCString { renameat(dir, source, dir, $0) } }
                    guard result == 0 else { throw HandoffReleaseError.unsafeFile }
                } else {
                    guard name.withCString({ unlinkat(dir, $0, 0) }) == 0 else { throw HandoffReleaseError.unsafeFile }
                }
                _ = fsync(dir)
            } catch { operationError = error }
        }
        if let error = coordinationError { throw error }
        if let error = operationError { throw error }
    }
}
