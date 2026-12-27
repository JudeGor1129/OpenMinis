import Foundation

/// Reads and writes PendingShare data to the App Group shared container.
/// Compiled into both the main app target and the Share Extension target.
enum SharedContainerStore {
    static let appGroupID = "group.com.openminis.app"

    private static let pendingShareKey = "pendingShare"

    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    /// Directory in the shared container for transferring attachment files.
    static var sharedFileDirectory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("ShareExtension", isDirectory: true)
    }

    // MARK: - Write (called by Share Extension)

    static func savePendingShare(_ share: PendingShare) {
        let defaults = sharedDefaults
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(share) {
            if let dir = sharedFileDirectory {
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try data.write(to: dir.appendingPathComponent("pending-share.json"), options: .atomic)
                } catch {
                    NSLog("[Share] Cannot persist share manifest: %@", error.localizedDescription)
                }
            }
            defaults?.set(data, forKey: pendingShareKey)
            defaults?.synchronize()
        }
    }

    // MARK: - Read & Consume (called by main app)

    static func loadPendingShare() -> PendingShare? {
        let fileData = sharedFileDirectory.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent("pending-share.json"))
        }
        guard let data = fileData ?? sharedDefaults?.data(forKey: pendingShareKey) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PendingShare.self, from: data)
    }

    static func clearPendingShare() {
        if let dir = sharedFileDirectory {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("pending-share.json"))
        }
        sharedDefaults?.removeObject(forKey: pendingShareKey)
        sharedDefaults?.synchronize()
    }

    /// Remove only attachments owned by a cancelled share; other buffered shares stay intact.
    static func cleanSharedFiles(for share: PendingShare) {
        guard let dir = sharedFileDirectory else { return }
        for item in share.items where item.kind == .attachment {
            let name = item.value
            guard !name.isEmpty, name != ".", name != "..",
                  URL(fileURLWithPath: name).lastPathComponent == name,
                  !name.contains("/") else { continue }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Remove all files from the shared transfer directory.
    static func cleanSharedFiles() {
        guard let dir = sharedFileDirectory else { return }
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
    }
}
