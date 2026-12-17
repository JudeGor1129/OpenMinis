import Foundation
import XCTest
@testable import Minis

/// Tests use URLRequest values only. No transport, store, or Keychain is opened.
final class ProviderAdapterRuntimeTests: XCTestCase {
    private func fixture() -> ProviderAdapterDraft {
        var form = ProviderAdapterDraft()
        form.origin = "https://fixture.invalid:8443"
        form.headers = #"{"X-Tenant":"default"}"#
        form.defaults = #"{"temperature":0.4,"flag":false,"format":{"types":["a",2,null]}}"#
        return form
    }

    func testDraftRevisionAndPathSelection() throws {
        var form = fixture()
        form.selectProtocol(responses: true)
        XCTAssertEqual(form.inference, "responses")
        form.inference = "gateway/ask"
        form.selectProtocol(responses: false)
        XCTAssertEqual(form.inference, "gateway/ask")
        let original = try form.makeBinding()
        var edited = try ProviderAdapterDraft(binding: original)
        let restored = try edited.makeBinding().resolve()
        XCTAssertEqual(restored.inferenceURL.absoluteString, "https://fixture.invalid:8443/v1/gateway/ask")
        XCTAssertEqual(restored.revision, 2)
        XCTAssertEqual(restored.bodyDefaults, try original.resolve().bodyDefaults)
        edited.resetOptions()
        XCTAssertEqual(edited.origin, form.origin)
        XCTAssertEqual(edited.inference, "chat/completions")
        XCTAssertEqual(try edited.makeBinding().resolve().revision, 2)
    }

    func testPostReplacesAllInheritedHeadersAndBody() throws {
        let runtime = try ProviderAdapterRuntime(compiled: fixture().makeBinding().resolve())
        var req = URLRequest(url: URL(string: "https://ignored.invalid")!)
        req.httpMethod = "POST"
        req.httpBody = Data([1])
        for name in ["Cookie", "Host", "api-key", "x-api-key", "Authorization", "X-Stale"] {
            req.setValue("discard", forHTTPHeaderField: name)
        }
        try runtime.apply(to: &req, credential: "fixture", wireProtocol: .chatCompletions, headers: ["X-Tenant":"model"])
        XCTAssertEqual(req.url?.absoluteString, "https://fixture.invalid:8443/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "authorization"), "Bearer fixture")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-tenant"), "model")
        XCTAssertNil(req.httpBody)
        XCTAssertFalse(req.httpShouldHandleCookies)
        XCTAssertFalse(req.allHTTPHeaderFields?.values.contains("discard") ?? true)
    }

    func testTypedDefaultsNeverReplaceProvidedValues() throws {
        let runtime = try ProviderAdapterRuntime(compiled: fixture().makeBinding().resolve())
        var body: [String:Any] = ["temperature":0.75, "model":"m"]
        try runtime.applyBodyDefaults(to: &body, wireProtocol: .chatCompletions)
        XCTAssertEqual(body["temperature"] as? Double, 0.75)
        XCTAssertEqual(body["flag"] as? Bool, false)
        let values = try XCTUnwrap((body["format"] as? [String:Any])?["types"] as? [Any])
        XCTAssertEqual(values[1] as? Int64, 2)
        XCTAssertTrue(values[2] is NSNull)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(body))
    }

    func testModelsGETHasOneCredentialAndNoImplicitEndpoint() throws {
        var form = fixture()
        form.apiKeyHeader = true
        let runtime = try ProviderAdapterRuntime(compiled: form.makeBinding().resolve())
        let req = try runtime.modelsRequest(credential: "fixture")
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertEqual(req.url?.path, "/v1/models")
        XCTAssertFalse(req.httpShouldHandleCookies)
        XCTAssertEqual(req.value(forHTTPHeaderField: "api-key"), "fixture")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        form.models = ""
        let manual = try ProviderAdapterRuntime(compiled: form.makeBinding().resolve())
        XCTAssertThrowsError(try manual.modelsRequest(credential: "fixture")) {
            XCTAssertEqual($0 as? ProviderAdapterRuntimeError, .modelsEndpointNotConfigured)
        }
    }

    func testBadCredentialsAndMethodAreRejected() throws {
        let runtime = try ProviderAdapterRuntime(compiled: fixture().makeBinding().resolve())
        var req = URLRequest(url: runtime.compiled.inferenceURL)
        req.httpMethod = "GET"
        XCTAssertThrowsError(try runtime.apply(to: &req, credential: "fixture", wireProtocol: .chatCompletions))
        req.httpMethod = "POST"
        for value in ["", "\t", "A\nB", "a\rb", String(repeating: "x", count: 16_385)] {
            XCTAssertThrowsError(try runtime.apply(to: &req, credential: value, wireProtocol: .chatCompletions))
            XCTAssertThrowsError(try runtime.modelsRequest(credential: value))
        }
        XCTAssertThrowsError(try runtime.apply(to: &req, credential: "fixture", wireProtocol: .responses))
    }

    func testOverridesCannotSupplyRoutingOrProtocolFields() throws {
        let runtime = try ProviderAdapterRuntime(compiled: fixture().makeBinding().resolve())
        for key in ["proxy-x", "Cookie", "host", "API-Key", "authorization", "X-Minis-Net-Tag"] {
            XCTAssertThrowsError(try runtime.validateOverrides(headers: [key:"v"], body: [:]))
        }
        for key in ["input", "messages", "stream", "tools", "instructions", "model"] {
            XCTAssertThrowsError(try runtime.validateOverrides(headers: [:], body: [key:"v"]))
        }
    }

    func testToolsAndMediaFailLocally() throws {
        var form = fixture()
        form.allowsTools = false
        let runtime = try ProviderAdapterRuntime(compiled: form.makeBinding().resolve())
        for item in [["role":"tool"], ["type":"function_call_output"], ["type":"image_url"]] {
            var body: [String:Any] = ["messages":[item]]
            XCTAssertThrowsError(try runtime.applyBodyDefaults(to: &body, wireProtocol: .chatCompletions))
        }
        var plain: [String:Any] = ["tools":[], "tool_choice":"none"]
        XCTAssertNoThrow(try runtime.applyBodyDefaults(to: &plain, wireProtocol: .chatCompletions))
    }
}
