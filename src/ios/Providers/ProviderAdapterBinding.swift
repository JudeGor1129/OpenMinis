import Foundation
import CryptoKit

/// Stored bytes are authoritative. Unknown versions/fields (and even corrupt
/// payloads within the size limit) remain recoverable without being rewritten.
/// Only resolve() interprets them, and it never reads a secret or sends traffic.
struct ProviderAdapterBinding: Equatable, Sendable {
    static let maximumBytes = 131_072
    let rawJSON: Data

    init(preserving rawJSON: Data) throws {
        guard !rawJSON.isEmpty, rawJSON.count <= Self.maximumBytes else {
            throw ProviderAdapterBindingError.configurationTooLarge
        }
        self.rawJSON = rawJSON
    }

    // The old envelope stays opaque on upgrade. An API 1 receipt has no URL,
    // headers or credentials, and is never a valid legacy transport profile.
    var isScriptReceipt: Bool {
        rawJSON.count == 70 && rawJSON.starts(with: "js-v1:".utf8) &&
            rawJSON.dropFirst(6).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private struct Header: Decodable { let bindingVersion: Int }
    private struct Envelope: Codable {
        let bindingVersion: Int
        let credentialRef: String
        let destination: ProviderAdapterDestination
        let snapshotBase64: String
        let snapshotSHA256: String
    }
    private static let envelopeKeys: Set<String> = [
        "bindingVersion", "credentialRef", "destination", "snapshotBase64", "snapshotSHA256"
    ]
    private static let destinationKeys: Set<String> = ["origin", "basePath", "allowsLoopbackHTTP"]
    private static let profileKeys: Set<String> = [
        "schemaVersion", "profileID", "revision", "wireProtocol", "inferencePath",
        "modelsPath", "authentication", "headers", "bodyDefaults", "allowsToolCalls"
    ]

    /// The initial credential vocabulary is intentionally one symbolic slot.
    /// The secret itself is neither accepted nor serialized by this interface.
    static func make(profile: ProviderAdapterProfile, destination: ProviderAdapterDestination) throws -> Self {
        _ = try ProviderAdapterCompiler.compile(profile, destination: destination)
        let snapshot = try canonicalJSON(JSONEncoder().encode(profile))
        guard snapshot.count <= ProviderAdapterCompiler.maximumBytes else {
            throw ProviderAdapterBindingError.configurationTooLarge
        }
        let envelope = Envelope(
            bindingVersion: 1, credentialRef: "instance.apiKey", destination: destination,
            snapshotBase64: snapshot.base64EncodedString(), snapshotSHA256: digest(snapshot)
        )
        return try Self(preserving: canonicalJSON(JSONEncoder().encode(envelope)))
    }

    /// Future code must cross this interface before constructing any runtime.
    /// Checking the exact hashed bytes avoids silently normalizing away data.
    /// Hashes detect corruption, not authenticity or a trusted template author.
    func resolve() throws -> CompiledProviderAdapter {
        try verifiedSnapshot().compiled
    }

    func verifiedSnapshot() throws -> (profile: ProviderAdapterProfile, destination: ProviderAdapterDestination, compiled: CompiledProviderAdapter) {
        let object = try Self.object(rawJSON)
        let header: Header
        do { header = try JSONDecoder().decode(Header.self, from: rawJSON) }
        catch { throw ProviderAdapterBindingError.invalidBinding }
        guard header.bindingVersion == 1 else { throw ProviderAdapterBindingError.unsupportedVersion }
        guard Set(object.keys) == Self.envelopeKeys,
              let destinationObject = object["destination"] as? [String: Any],
              Set(destinationObject.keys) == Self.destinationKeys else {
            throw ProviderAdapterBindingError.unsupportedFields
        }
        // For executable v1 payloads the canonical encoding is mandatory. This
        // also rejects duplicate keys, since canonical serialization collapses
        // them and therefore cannot equal their original byte representation.
        guard try Self.canonicalJSON(rawJSON) == rawJSON else {
            throw ProviderAdapterBindingError.nonCanonicalJSON
        }
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: rawJSON) }
        catch { throw ProviderAdapterBindingError.invalidBinding }
        guard envelope.credentialRef == "instance.apiKey" else {
            throw ProviderAdapterBindingError.unsupportedCredential
        }
        guard envelope.snapshotBase64.utf8.count <= 87_384,
              let snapshot = Data(base64Encoded: envelope.snapshotBase64),
              !snapshot.isEmpty, snapshot.count <= ProviderAdapterCompiler.maximumBytes else {
            throw ProviderAdapterBindingError.invalidSnapshot
        }
        guard envelope.snapshotSHA256.utf8.count == 64,
              envelope.snapshotSHA256 == Self.digest(snapshot) else {
            throw ProviderAdapterBindingError.snapshotHashMismatch
        }
        let snapshotObject = try Self.object(snapshot)
        guard Set(snapshotObject.keys).isSubset(of: Self.profileKeys) else {
            throw ProviderAdapterBindingError.unsupportedFields
        }
        guard try Self.canonicalJSON(snapshot) == snapshot else {
            throw ProviderAdapterBindingError.nonCanonicalJSON
        }
        let profile: ProviderAdapterProfile
        do { profile = try JSONDecoder().decode(ProviderAdapterProfile.self, from: snapshot) }
        catch { throw ProviderAdapterBindingError.invalidSnapshot }
        let compiled = try ProviderAdapterCompiler.compile(profile, destination: envelope.destination)
        return (profile, envelope.destination, compiled)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func object(_ bytes: Data) throws -> [String: Any] {
        guard !bytes.isEmpty, bytes.count <= maximumBytes else {
            throw ProviderAdapterBindingError.configurationTooLarge
        }
        let decoded: Any
        do { decoded = try JSONSerialization.jsonObject(with: bytes) }
        catch { throw ProviderAdapterBindingError.invalidBinding }
        guard let result = decoded as? [String: Any] else { throw ProviderAdapterBindingError.invalidBinding }
        // Iterative inspection prevents an unbounded recursive validation walk.
        var pending: [(Any, Int)] = [(result, 0)]
        var count = 0
        while let (node, depth) = pending.popLast() {
            count += 1
            guard count <= 4096, depth <= 20 else { throw ProviderAdapterBindingError.configurationTooLarge }
            if let values = node as? [String: Any] {
                for value in values.values { pending.append((value, depth + 1)) }
            } else if let values = node as? [Any] {
                for value in values { pending.append((value, depth + 1)) }
            }
        }
        return result
    }

    private static func canonicalJSON(_ bytes: Data) throws -> Data {
        let value = try object(bytes)
        do { return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) }
        catch { throw ProviderAdapterBindingError.invalidBinding }
    }
}

enum ProviderAdapterBindingError: String, Error {
    case configurationTooLarge, invalidBinding, unsupportedVersion, unsupportedFields
    case nonCanonicalJSON, unsupportedCredential, invalidSnapshot, snapshotHashMismatch
}
