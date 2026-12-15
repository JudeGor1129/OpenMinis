import CryptoKit
import Foundation

/// Deliberately small Release profile: no automatic whole-backup restore.
enum HandoffContentHash {
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.towardZero)) }
    static func textHash(_ text: String) -> String { HandoffHash.sha256Hex(Data(text.utf8)) }
}
// HandoffHash and HandoffJSON live in HandoffCanonicalJSON.swift.
enum HandoffReleaseError: LocalizedError {
    case invalidPackage, unsupportedScope, encryptionRequired, passwordRequired, wrongKey
    case localChanged, unsafeFile, limitExceeded, nothingSelected, undoUnavailable, interrupted
    var errorDescription: String? {
        switch self {
        case .invalidPackage: return AppLocalized("Handoff validation failed. No unverified content was imported.")
        case .unsupportedScope: return AppLocalized("This Release supports GLOBAL.md and dated memory Markdown only. Other scopes, credentials, moves and partial packages are refused.")
        case .encryptionRequired: return AppLocalized("An authenticated encrypted Handoff package is required.")
        case .passwordRequired: return AppLocalized("Enter the Handoff passphrase, or receive using the intended device key.")
        case .wrongKey: return AppLocalized("The passphrase or device key does not match this Handoff.")
        case .localChanged: return AppLocalized("Local content changed since review. Verify again and choose each action again.")
        case .unsafeFile: return AppLocalized("A document path is unsafe, unreadable, or is not a regular UTF-8 file.")
        case .limitExceeded: return AppLocalized("Handoff exceeds this Release's limits (64 documents, 1 MiB each, 16 MiB total).")
        case .nothingSelected: return AppLocalized("Select documents and explicitly choose each import action.")
        case .undoUnavailable: return AppLocalized("No unexpired Handoff undo receipt is available.")
        case .interrupted: return AppLocalized("Import was interrupted. Use Undo Handoff to recover; its durable receipt was retained.")
        }
    }
}
enum HandoffReleasePolicy {
    static let maxItems = 64
    static let maxDocumentBytes = 1024 * 1024
    static let maxPayloadBytes = 16 * 1024 * 1024
    static let maxArchiveBytes = 24 * 1024 * 1024
    static let maxManifestBytes = 256 * 1024
    static let undoLifetime: TimeInterval = 7 * 24 * 60 * 60
    static func validHash(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func kind(for name: String) -> HandoffItem.Kind? {
        if name == "GLOBAL.md" { return .memoryGlobal }
        guard name.utf8.count == 13, name.hasSuffix(".md") else { return nil }
        let day = String(name.dropLast(3))
        guard day.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
        guard let date = f.date(from: day), f.string(from: date) == day else { return nil }
        return .memoryDaily
    }
    static func name(for item: HandoffItem) throws -> String {
        let name: String
        switch item.knownKind {
        case .memoryGlobal: name = "GLOBAL.md"
        case .memoryDaily: name = item.recordId + ".md"
        default: throw HandoffReleaseError.unsupportedScope
        }
        guard let kind = kind(for: name), item.id == HandoffItem.itemId(kind, String(name.dropLast(3))),
              item.kind == kind.rawValue else { throw HandoffReleaseError.invalidPackage }
        return name
    }
}
