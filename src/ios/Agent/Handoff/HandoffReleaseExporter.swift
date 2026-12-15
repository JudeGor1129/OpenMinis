import CryptoKit
import Foundation

/// Same minisbak/1 + MBK1 format as official BackupCrypto/BackupZipWriter;
/// deliberately never exports credentials, chat rows, settings or live files.
enum HandoffReleaseExporter {
    enum Protection {
        case passphrase(String)
        case ecies(P256.KeyAgreement.PublicKey)
        /// Callers must deliver this key through an authenticated channel.
        case wrapped(SymmetricKey)
    }
    static func export(names: Set<String>, protection: Protection) async throws -> URL {
        try await BackupActivityLock.shared.withLock(.export) {
            let documents = try await HandoffReleaseStore.shared.selectedDocuments(names)
            return try makePackage(documents, protection: protection)
        }
    }
    private static func makePackage(_ documents: [(String, Data)], protection: Protection) throws -> URL {
        let transfer = UUID().uuidString.lowercased(), now = Date()
        let keyMode: String, keys: BackupCrypto.Keys, kdf: BackupManifest.Encryption.KDF
        var target: HandoffManifestBlock.Target?
        switch protection {
        case .passphrase(let password):
            guard password.count >= 12, password.utf8.count <= 1024 else { throw HandoffReleaseError.passwordRequired }
            keyMode = "passphrase"; kdf = BackupCrypto.currentKDF(salt: BackupCrypto.makeSalt())
            keys = try BackupCrypto.deriveKeys(passphrase: password, kdf: kdf)
        case .ecies(let recipient):
            let bundle = HandoffOfflineCrypto.randomBundleKey()
            let fields = try HandoffOfflineCrypto.eciesWrap(bundleKey: bundle, transferId: transfer, recipient: recipient)
            keyMode = "ecies"; kdf = HandoffOfflineCrypto.eciesKDF(fields)
            keys = BackupCrypto.keys(bundleKey: bundle); target = .init(deviceFp: fields.rcpt)
        case .wrapped(let bundle):
            guard bundle.bitCount == 256 else { throw HandoffReleaseError.wrongKey }
            keyMode = "wrapped"; keys = BackupCrypto.keys(bundleKey: bundle)
            kdf = .init(alg: HandoffOfflineCrypto.wrappedAlg, mKib: nil, t: nil, p: nil, iterations: nil,
                        salt: BackupCrypto.makeSalt().base64EncodedString())
        }
        let items = try documents.map { name, data -> HandoffItem in
            guard let kind = HandoffReleasePolicy.kind(for: name) else { throw HandoffReleaseError.unsupportedScope }
            return HandoffItem(id: HandoffItem.itemId(kind, String(name.dropLast(3))), kind: kind, title: name,
                               updatedAt: now, contentHash: HandoffHash.sha256Hex(data), bytes: Int64(data.count))
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let block = HandoffManifestBlock(transferId: transfer, mode: "copy", createdAt: now,
            source: .init(deviceFp: nil, deviceName: "Minis", platform: "ios", appVersion: version, syncUniverse: nil),
            target: target, scope: .init(items: items.map(\.id)), items: items, excluded: [],
            includesCredentials: false, credentials: [], key: keyMode)
        var payload: [String: Data] = [:], hashes: [String: String] = [:]
        for (name, data) in documents {
            let path = "data/memory/\(name).enc"
            var cipher = BackupCrypto.magic
            if !data.isEmpty {
                let box = try AES.GCM.seal(data, using: keys.dataKey, authenticating: Data("\(path)#0".utf8))
                guard let combined = box.combined else { throw HandoffReleaseError.invalidPackage }
                var length = UInt32(combined.count).bigEndian
                cipher.append(Data(bytes: &length, count: 4)); cipher.append(combined)
            }
            payload[path] = cipher; hashes[path] = HandoffHash.sha256Hex(cipher)
        }
        let total = documents.reduce(0) { $0 + $1.1.count }
        let manifest = BackupManifest(createdAt: now, app: .init(platform: "ios", version: version,
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"), deviceName: "Minis", backupId: transfer,
            categories: ["memory": .init(entries: items.count, bytes: Int64(total), encrypted: true, includesCredentials: false)],
            limits: .unlimited, encryption: .init(scheme: BackupCrypto.scheme, kdf: kdf, verifier: keys.verifier),
            integrity: hashes, manifestMac: nil, snapshotAt: now, handoff: block)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = try encoder.encode(manifest)
        payload["manifest.json"] = raw
        payload["manifest.mac"] = Data(BackupCrypto.manifestMAC(rawBytes: raw, key: keys.macKey).utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Handoff-\(transfer).minisbak")
        do {
            let writer = try BackupZipWriter(url: url)
            for name in payload.keys.sorted() { try writer.addData(payload[name]!, name: name) }
            try writer.close()
            // Read back and verify the package before offering it to Share.
            let opened: HandoffReleaseReceiver.Opened
            switch protection {
            case .passphrase(let password): opened = try HandoffReleaseReceiver.open(url, password: password)
            case .wrapped(let bundle): opened = try HandoffReleaseReceiver.open(url, password: nil, bundleKey: bundle)
            case .ecies:
                // Sender has no recipient private key; verify stored bytes and
                // MAC, not a fabricated successful recipient decrypt.
                let written = try HandoffReleaseArchive.read(url)
                guard written == payload else { throw HandoffReleaseError.invalidPackage }
                return url
            }
            guard opened.documents.count == documents.count else { throw HandoffReleaseError.invalidPackage }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
