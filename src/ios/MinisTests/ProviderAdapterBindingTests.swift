import Foundation
import CryptoKit
import XCTest
@testable import Minis

final class ProviderAdapterBindingTests: XCTestCase {
    func testScriptReceiptIsNotALegacyTransport() throws {
        let digest = String(repeating: "9a", count: 32)
        let good = try ProviderAdapterBinding(preserving: Data(("js-v1:" + digest).utf8))
        XCTAssertTrue(good.isScriptReceipt)
        XCTAssertThrowsError(try good.resolve())
        for text in ["js-v1:", "js-v2:" + digest, "js-v1:" + digest + "0", "js-v1:" + digest.uppercased()] {
            XCTAssertFalse(try ProviderAdapterBinding(preserving: Data(text.utf8)).isScriptReceipt)
        }
    }

    private func made() throws -> ProviderAdapterBinding {
        let p = ProviderAdapterProfile(schemaVersion: 1, profileID: "fixture", revision: 3, wireProtocol: "openai-chat", inferencePath: "chat/completions", modelsPath: nil, authentication: "bearer", headers: [:], bodyDefaults: ["seed": .integer(Int64.max), "store": .bool(false)], allowsToolCalls: true)
        return try .make(profile: p, destination: .init(origin: "https://relay.example", basePath: "/v1", allowsLoopbackHTTP: false))
    }
    private func edit(_ change: (inout [String: Any]) throws -> Void) throws -> ProviderAdapterBinding {
        var o = try XCTUnwrap(JSONSerialization.jsonObject(with: made().rawJSON) as? [String: Any])
        try change(&o)
        return try .init(preserving: JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]))
    }
    func testRoundTripTypesAndIdentity() throws {
        let original = try made()
        let restored = try ProviderAdapterBinding(preserving: original.rawJSON)
        XCTAssertEqual(restored, original)
        let p = try restored.resolve()
        XCTAssertEqual(p.revision, 3)
        XCTAssertEqual(p.bodyDefaults["seed"], .integer(Int64.max))
        XCTAssertEqual(p.bodyDefaults["store"], .bool(false))
    }
    func testFutureAndDamagedBytesPreservedButRejected() throws {
        for raw in [Data(" {\"bindingVersion\":99,\"future\":true}\n".utf8), Data("broken JSON".utf8)] {
            let value = try ProviderAdapterBinding(preserving: raw)
            XCTAssertEqual(value.rawJSON, raw)
            XCTAssertThrowsError(try value.resolve())
        }
    }
    func testUnknownFieldsAndCredentialSlotRejected() throws {
        XCTAssertThrowsError(try edit { $0["future"] = true }.resolve())
        XCTAssertThrowsError(try edit { $0["credentialRef"] = "inline-secret" }.resolve())
        XCTAssertThrowsError(try edit {
            var d = try XCTUnwrap($0["destination"] as? [String: Any]); d["future"] = true; $0["destination"] = d
        }.resolve())
    }
    func testHashAndBase64Rejected() throws {
        XCTAssertThrowsError(try edit { $0["snapshotSHA256"] = String(repeating: "0", count: 64) }.resolve())
        XCTAssertThrowsError(try edit { $0["snapshotBase64"] = "!" }.resolve())
    }
    func testUnknownSnapshotFieldRejectedWithValidHash() throws {
        let value = try edit { envelope in
            let bytes = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(envelope["snapshotBase64"] as? String)))
            var p = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            p["future"] = true
            let raw = try JSONSerialization.data(withJSONObject: p, options: [.sortedKeys, .withoutEscapingSlashes])
            envelope["snapshotBase64"] = raw.base64EncodedString()
            envelope["snapshotSHA256"] = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertThrowsError(try value.resolve())
    }
    func testDuplicateAndNonCanonicalJSONRejected() throws {
        let value = try made()
        XCTAssertThrowsError(try ProviderAdapterBinding(preserving: Data(" ".utf8) + value.rawJSON).resolve())
        let text = try XCTUnwrap(String(data: value.rawJSON, encoding: .utf8))
        let duplicate = text.replacingOccurrences(of: "\"bindingVersion\":1", with: "\"bindingVersion\":1,\"bindingVersion\":1")
        XCTAssertNotEqual(text, duplicate)
        XCTAssertThrowsError(try ProviderAdapterBinding(preserving: Data(duplicate.utf8)).resolve())
    }
    func testBounds() {
        XCTAssertThrowsError(try ProviderAdapterBinding(preserving: Data()))
        XCTAssertThrowsError(try ProviderAdapterBinding(preserving: Data(repeating: 1, count: ProviderAdapterBinding.maximumBytes + 1)))
    }

    func testCredentialFreeTemplateRoundTripsWithoutReplacingOrigin() throws {
        var original = ProviderAdapterDraft()
        original.origin = "https://destination.example"
        original.base = "/v2"
        original.responses = true
        original.inference = "responses"
        original.models = "models"
        original.headers = "{\"x-region\":\"west\"}"
        var templateData = try original.exportTemplateData()
        let text = try XCTUnwrap(String(data: templateData, encoding: .utf8))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("destination.example"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("authorization"))
        XCTAssertFalse(text.localizedCaseInsensitiveContains("api-key"))

        var destination = ProviderAdapterDraft()
        destination.origin = "https://other.example"
        try destination.importTemplate(templateData)
        XCTAssertEqual(destination.origin, "https://other.example")
        XCTAssertEqual(destination.base, "/v2")
        XCTAssertTrue(destination.responses)
        XCTAssertEqual(try destination.makeBinding().verifiedSnapshot().profile.wireProtocol, "openai-responses")

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: templateData) as? [String: Any])
        object["api_key"] = "must-not-import"
        templateData = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try destination.importTemplate(templateData))
    }

    func testTemplateRejectsInlineCredentialHeadersAndUnknownFields() throws {
        var draft = ProviderAdapterDraft()
        draft.origin = "https://relay.example"
        draft.headers = "{\"x-api-key\":\"public-looking-but-secret\"}"
        XCTAssertThrowsError(try draft.exportTemplateData())

        draft.headers = "{}"
        var data = try draft.exportTemplateData()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["futureField"] = true
        data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try draft.importTemplate(data))
    }
}
