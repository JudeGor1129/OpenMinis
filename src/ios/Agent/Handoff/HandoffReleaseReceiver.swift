import CryptoKit
import Foundation

/// Authenticates every byte before producing the immutable import preview.
/// No importer, store or CloudKit write occurs in this layer.
enum HandoffReleaseReceiver {
    struct Document: Identifiable {
        let item: HandoffItem
        let name: String
        let data: Data
        var id: String { item.id }
    }
    struct Opened {
        let transferID: String
        let sourceName: String
        let documents: [Document]
    }

    /// Routing is deliberately fail-closed: unreadable manifests go to the
    /// Handoff rejection UI, never silently into a whole-backup restore.
    static func containsHandoffMarker(at url: URL) -> Bool {
        do {
            let raw = try HandoffReleaseArchive.routingManifest(url)
            guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return true }
            return object.keys.contains("handoff")
        } catch { return true }
    }

    static func open(_ url: URL, password: String?, agreementKey: P256.KeyAgreement.PrivateKey? = nil,
                     bundleKey: SymmetricKey? = nil) throws -> Opened {
        let files = try HandoffReleaseArchive.read(url)
        guard let raw = files["manifest.json"], let macData = files["manifest.mac"], macData.count <= 128,
              let mac = String(data: macData, encoding: .utf8),
              let macBytes = Data(base64Encoded: mac.trimmingCharacters(in: .whitespacesAndNewlines)), macBytes.count == 32 else {
            throw HandoffReleaseError.invalidPackage
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        decoder.userInfo[BackupManifest.handoffDecodingKey] = true
        let manifest = try decoder.decode(BackupManifest.self, from: raw)
        guard manifest.format == BackupFormat.current, let block = manifest.handoff,
              block.v == HandoffManifestBlock.version, !block.transferId.isEmpty,
              block.transferId.utf8.count <= 128 else { throw HandoffReleaseError.invalidPackage }
        guard let enc = manifest.encryption, enc.scheme == BackupCrypto.scheme else { throw HandoffReleaseError.encryptionRequired }
        let keys = try keys(for: enc, block: block, password: password, agreementKey: agreementKey, bundleKey: bundleKey)
        guard BackupCrypto.verifierMatches(enc.verifier, keys: keys) else { throw HandoffReleaseError.wrongKey }
        try BackupCrypto.verifyManifestMAC(rawBytes: raw, expected: mac.trimmingCharacters(in: .whitespacesAndNewlines), key: keys.macKey)
        // Never re-encode a lossy decoded manifest to decide authenticity.
        guard block.mode == "copy", !block.includesCredentials, block.credentials.isEmpty, block.excluded.isEmpty,
              !block.items.isEmpty, block.items.count <= HandoffReleasePolicy.maxItems,
              manifest.limits.skippedFiles == 0, manifest.limits.skippedBytes == 0,
              Set(manifest.categories.keys) == Set(["memory"]) else { throw HandoffReleaseError.unsupportedScope }
        let ids = block.items.map(\.id)
        guard Set(ids).count == ids.count, Set(block.scope.items) == Set(ids), block.scope.items.count == ids.count else {
            throw HandoffReleaseError.invalidPackage
        }
        // Check raw item count as defence against a future lenient decoder.
        guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              object["format"] as? String == BackupFormat.current,
              let handoff = object["handoff"] as? [String: Any], let rawItems = handoff["items"] as? [Any],
              rawItems.count == ids.count else { throw HandoffReleaseError.invalidPackage }
        var documents: [Document] = [], paths = Set<String>(), names = Set<String>(), total = 0
        for item in block.items {
            guard item.dependsOn.isEmpty, item.flags.isEmpty, item.messages == nil, item.credentialTags == nil,
                  item.bytes >= 0, item.bytes <= HandoffReleasePolicy.maxDocumentBytes,
                  HandoffReleasePolicy.validHash(item.contentHash) else { throw HandoffReleaseError.unsupportedScope }
            let name = try HandoffReleasePolicy.name(for: item)
            guard names.insert(name).inserted else { throw HandoffReleaseError.invalidPackage }
            let path = "data/memory/\(name).enc"
            paths.insert(path)
            guard let cipher = files[path], let expected = manifest.integrity[path],
                  HandoffReleasePolicy.validHash(expected), HandoffHash.sha256Hex(cipher) == expected else {
                throw HandoffReleaseError.invalidPackage
            }
            let plain = try decrypt(cipher, key: keys.dataKey, path: path)
            guard plain.count == item.bytes, String(data: plain, encoding: .utf8) != nil,
                  HandoffHash.sha256Hex(plain) == item.contentHash else { throw HandoffReleaseError.invalidPackage }
            total += plain.count
            guard total <= HandoffReleasePolicy.maxPayloadBytes else { throw HandoffReleaseError.limitExceeded }
            documents.append(Document(item: item, name: name, data: plain))
        }
        guard Set(manifest.integrity.keys) == paths, Set(files.keys) == paths.union(["manifest.json", "manifest.mac"]),
              let stat = manifest.categories["memory"], stat.entries == documents.count,
              stat.bytes == total, stat.encrypted, stat.includesCredentials != true else { throw HandoffReleaseError.invalidPackage }
        return Opened(transferID: block.transferId, sourceName: block.source.deviceName, documents: documents)
    }

    private static func keys(for enc: BackupManifest.Encryption, block: HandoffManifestBlock, password: String?,
                             agreementKey: P256.KeyAgreement.PrivateKey?, bundleKey: SymmetricKey?) throws -> BackupCrypto.Keys {
        switch enc.kdf.alg {
        case HandoffOfflineCrypto.eciesAlg:
            guard block.key == "ecies", let key = agreementKey,
                  let fields = HandoffOfflineCrypto.eciesFields(from: enc.kdf), fields.eph.count <= 256,
                  fields.wrapped.count == 60,
                  block.target == nil || block.target?.deviceFp == fields.rcpt else { throw HandoffReleaseError.wrongKey }
            let bundle = try HandoffOfflineCrypto.eciesUnwrap(fields, transferId: block.transferId, recipientKey: key)
            guard bundle.bitCount == 256 else { throw HandoffReleaseError.wrongKey }
            return BackupCrypto.keys(bundleKey: bundle)
        case HandoffOfflineCrypto.wrappedAlg:
            // This key must come from an authenticated transport; never from a
            // user-editable manifest field or persisted in this file's metadata.
            guard block.key == "wrapped", let key = bundleKey, key.bitCount == 256 else { throw HandoffReleaseError.wrongKey }
            return BackupCrypto.keys(bundleKey: key)
        case "pbkdf2-hmac-sha256":
            guard block.key == "passphrase", block.target == nil,
                  let salt = Data(base64Encoded: enc.kdf.salt), salt.count == BackupCrypto.saltBytes,
                  let iterations = enc.kdf.iterations, (600_000...2_000_000).contains(iterations) else {
                throw HandoffReleaseError.invalidPackage
            }
            guard let password = password, !password.isEmpty, password.utf8.count <= 1024 else { throw HandoffReleaseError.passwordRequired }
            return try BackupCrypto.deriveKeys(passphrase: password, kdf: enc.kdf)
        default: throw BackupCrypto.CryptoError.unsupportedKDF(enc.kdf.alg)
        }
    }

    /// The exact official MBK1/AES-GCM/AAD format, with allocation bounds
    /// checked BEFORE consuming an untrusted segment length.
    static func decrypt(_ cipher: Data, key: SymmetricKey, path: String) throws -> Data {
        guard cipher.starts(with: BackupCrypto.magic) else { throw HandoffReleaseError.invalidPackage }
        var cursor = 4, index = 0, plain = Data()
        while cursor < cipher.count {
            guard cursor <= cipher.count - 4 else { throw HandoffReleaseError.invalidPackage }
            var length = 0
            for byte in cipher[cursor..<(cursor + 4)] { length = (length << 8) | Int(byte) }
            cursor += 4
            guard length >= 28, length <= HandoffReleasePolicy.maxDocumentBytes + 28, length <= cipher.count - cursor else {
                throw HandoffReleaseError.invalidPackage
            }
            let box = try AES.GCM.SealedBox(combined: cipher.subdata(in: cursor..<(cursor + length)))
            let segment = try AES.GCM.open(box, using: key, authenticating: Data("\(path)#\(index)".utf8))
            guard segment.count <= HandoffReleasePolicy.maxDocumentBytes - plain.count else { throw HandoffReleaseError.limitExceeded }
            plain.append(segment); cursor += length; index += 1
        }
        return plain
    }
}
