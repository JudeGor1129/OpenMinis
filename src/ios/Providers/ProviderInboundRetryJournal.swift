import Foundation

/// Bounded write-ahead journal for ProviderInstanceV3 inbound work.
/// New arrivals and retries share one serialized owner, so old deletes cannot
/// overtake newer updates. The wire's encrypted secretBlob remains opaque.
struct ProviderInboundRetryJournal {
    struct Entry: Codable, Equatable {
        let token: UUID
        let instanceID: String
        let receivedAt: Date
        let record: PortableRecord? // nil means delete
        let observedRevision: String?
    }
    private struct Envelope: Codable { let schemaVersion: Int; let entries: [Entry] }
    enum Failure: Error { case unsupportedFormat, invalidEntry, tooLarge, staleToken }
    static let maximumEntries = 512
    static let maximumBytes = 4 * 1024 * 1024
    static let maximumRecordBytes = 131_072
    private let url: URL
    private(set) var entries: [Entry]

    init(url: URL) throws {
        self.url = url
        do {
            let bytes = try Data(contentsOf: url)
            guard bytes.count <= Self.maximumBytes else { throw Failure.tooLarge }
            let object = try JSONSerialization.jsonObject(with: bytes)
            guard let dictionary = object as? [String: Any],
                  Set(dictionary.keys) == Set(["schemaVersion", "entries"]),
                  let rows = dictionary["entries"] as? [[String: Any]] else { throw Failure.unsupportedFormat }
            let known: Set<String> = ["token", "instanceID", "receivedAt", "record", "observedRevision"]
            guard rows.allSatisfy({ Set($0.keys).isSubset(of: known) }) else { throw Failure.unsupportedFormat }
            let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
            guard envelope.schemaVersion == 1 else { throw Failure.unsupportedFormat }
            try Self.validate(envelope.entries)
            entries = envelope.entries
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            entries = []
        }
    }

    /// Persist intent before touching SQLite. Ingress order locally defines
    /// replacement: a later upsert replaces an older queued delete for its ID.
    @discardableResult
    mutating func receive(instanceID: String, record: PortableRecord?, now: Date = Date()) throws -> Entry {
        let entry = Entry(token: UUID(), instanceID: instanceID, receivedAt: now,
                          record: record, observedRevision: nil)
        var next = entries.filter { $0.instanceID != instanceID }
        next.append(entry)
        try commit(next)
        return entry
    }

    /// Pin the exact observed row revision before attempting its deletion.
    @discardableResult
    mutating func observeDeletion(_ entry: Entry, revision: String) throws -> Entry {
        guard let index = entries.firstIndex(where: { $0.token == entry.token }),
              entries[index] == entry, entry.record == nil,
              entry.observedRevision == nil, Self.validRevision(revision) else { throw Failure.staleToken }
        let observed = Entry(token: entry.token, instanceID: entry.instanceID,
                             receivedAt: entry.receivedAt, record: nil, observedRevision: revision)
        var next = entries
        next[index] = observed
        try commit(next)
        return observed
    }

    /// CAS completion: stale callbacks cannot erase newer intent. Failed file
    /// writes leave the prior bytes and in-memory queue unchanged.
    mutating func complete(_ entry: Entry) throws {
        guard entries.contains(entry) else { throw Failure.staleToken }
        try commit(entries.filter { $0.token != entry.token })
    }
    func isCurrent(_ entry: Entry) -> Bool { entries.contains(entry) }

    private mutating func commit(_ next: [Entry]) throws {
        try Self.validate(next)
        let bytes = try JSONEncoder().encode(Envelope(schemaVersion: 1, entries: next))
        guard bytes.count <= Self.maximumBytes else { throw Failure.tooLarge }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try bytes.write(to: url, options: .atomic)
        #endif
        entries = next
    }

    private static func validRevision(_ text: String) -> Bool {
        text == "missing" || (text.utf8.count == 64 && text.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        })
    }
    private static func validate(_ values: [Entry]) throws {
        guard values.count <= maximumEntries else { throw Failure.tooLarge }
        guard Set(values.map(\.instanceID)).count == values.count,
              Set(values.map(\.token)).count == values.count else { throw Failure.invalidEntry }
        for value in values {
            guard !value.instanceID.isEmpty, value.instanceID.utf8.count <= 128,
                  !value.instanceID.utf8.contains(0), value.receivedAt.timeIntervalSince1970.isFinite else { throw Failure.invalidEntry }
            if let revision = value.observedRevision {
                guard value.record == nil, validRevision(revision) else { throw Failure.invalidEntry }
            }
            if let record = value.record {
                guard record.id.type == "ProviderInstanceV3", record.id.id == value.instanceID,
                      record.assets.isEmpty, value.observedRevision == nil else { throw Failure.invalidEntry }
                guard try JSONEncoder().encode(record).count <= maximumRecordBytes else { throw Failure.tooLarge }
            }
        }
    }
}

enum ProviderInboundApplyDisposition: Equatable { case applied, deferred, notDurable }

@MainActor
final class ProviderInboundRetryCoordinator {
    typealias EntryApplier = @MainActor (ProviderInboundRetryJournal.Entry) async -> Bool
    static let shared = ProviderInboundRetryCoordinator()
    private let journalURL = ContainerLocator.libraryDirectory
        .appendingPathComponent("MinisChat/provider-instance-inbound-retry.json")
    private var journal: ProviderInboundRetryJournal?
    private var tail: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryDelay: TimeInterval = 5
    private var lastApplier: EntryApplier?
    private var executionEnabled = false

    private init() { _ = reloadJournalIfNeeded() }

    /// Retries are owned by the sync lifecycle. A stopped engine may retain
    /// durable entries, but it must not mutate provider rows in the background.
    func setExecutionEnabled(_ enabled: Bool) {
        executionEnabled = enabled
        if enabled {
            if journal?.entries.isEmpty == false { scheduleRetryIfNeeded() }
        } else {
            retryTask?.cancel()
            retryTask = nil
        }
    }

    func submit(instanceID: String, record: PortableRecord?, using applier: @escaping EntryApplier) async -> ProviderInboundApplyDisposition {
        lastApplier = applier
        let result = await serialized {
            guard self.reloadJournalIfNeeded(), var journal = self.journal else { return ProviderInboundApplyDisposition.notDurable }
            let entry: ProviderInboundRetryJournal.Entry
            do {
                entry = try journal.receive(instanceID: instanceID, record: record)
                self.journal = journal
            } catch { return .notDurable }
            guard self.executionEnabled else { return .deferred }
            return await self.apply(entry, using: applier)
        }
        if result == .deferred { scheduleRetryIfNeeded() }
        return result
    }

    func retryPending(using applier: @escaping EntryApplier) async {
        lastApplier = applier
        guard executionEnabled else { return }
        await serialized {
            guard self.executionEnabled,
                  self.reloadJournalIfNeeded(), let journal = self.journal else { return }
            for entry in journal.entries {
                guard self.executionEnabled else { break }
                guard self.journal?.isCurrent(entry) == true else { continue }
                _ = await self.apply(entry, using: applier)
            }
        }
        if journal?.entries.isEmpty == false { scheduleRetryIfNeeded() }
        else { retryDelay = 5 }
    }

    /// The serialized deletion applier pins before issuing its compare-and-delete.
    func pinDeletion(_ entry: ProviderInboundRetryJournal.Entry, revision: String) throws -> ProviderInboundRetryJournal.Entry {
        guard var journal else { throw ProviderInboundRetryJournal.Failure.unsupportedFormat }
        let observed = try journal.observeDeletion(entry, revision: revision)
        self.journal = journal
        return observed
    }

    private func apply(_ original: ProviderInboundRetryJournal.Entry,
                       using applier: EntryApplier) async -> ProviderInboundApplyDisposition {
        guard let initial = journal, initial.isCurrent(original) else { return .applied }
        var entry = original
        if entry.record == nil && entry.observedRevision == nil {
            guard await applier(entry), executionEnabled else { return .deferred }
            guard let refreshed = journal,
                  let pinned = refreshed.entries.first(where: { $0.token == entry.token }),
                  pinned.observedRevision != nil else { return .deferred }
            entry = pinned
            journal = refreshed
        } else {
            guard await applier(entry), executionEnabled else { return .deferred }
        }
        guard var current = journal, current.isCurrent(entry) else { return .applied }
        do {
            try current.complete(entry)
            journal = current
            return .applied
        } catch { return .deferred }
    }

    private func reloadJournalIfNeeded() -> Bool {
        if journal != nil { return true }
        do {
            journal = try ProviderInboundRetryJournal(url: journalURL)
            return true
        } catch {
            // Corruption/unknown schema is preserved; never reset to an empty queue.
            return false
        }
    }

    private func scheduleRetryIfNeeded() {
        guard executionEnabled, retryTask == nil,
              journal?.entries.isEmpty == false, let applier = lastApplier else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            await self.retryPending(using: applier)
        }
    }

    private func serialized<T>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let current = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        tail = Task { @MainActor in _ = await current.value }
        return await current.value
    }
}
