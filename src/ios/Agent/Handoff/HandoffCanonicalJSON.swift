import CryptoKit
import Foundation

/// Official SHA-256 and length-prefixed ECIES transcript primitives.
enum HandoffHash {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// `lp(x) = u32be(len(x)) || x`, every field of a derivation.
    static func lp(_ d: Data) -> Data {
        var n = UInt32(d.count).bigEndian
        var out = Data(bytes: &n, count: 4)
        out.append(d)
        return out
    }

    static func lp(_ s: String) -> Data { lp(Data(s.utf8)) }

    static func cat(_ parts: Data...) -> Data { parts.reduce(into: Data()) { $0.append($1) } }
}
