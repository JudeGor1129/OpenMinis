import Foundation
import XCTest
@testable import Minis

/// Full app fixtures. Stop at the production URLRequest builder; no network or credentials.
final class ProviderAdapterRequestTests: XCTestCase {
    private func makeProvider(responses: Bool) throws -> OpenAIProvider {
        var draft = ProviderAdapterDraft()
        draft.origin = "https://fixture.invalid"
        draft.base = "/gateway/v2"
        draft.selectProtocol(responses: responses)
        draft.apiKeyHeader = responses
        draft.headers = #"{"X-Public":"template"}"#
        draft.defaults = #"{"temperature":0.2,"flag":true}"#
        let provider = OpenAIProvider(apiKey: "fixture")
        provider.configureAdapter(try ProviderAdapterRuntime(compiled: draft.makeBinding().resolve()))
        provider.overrideTemperature = 0.4
        provider.extraHeaders = ["X-Public":"model"]
        return provider
    }

    func testProtocolAuthAndDefaultsMatchAgent() async throws {
        for responses in [false, true] {
            let provider = try makeProvider(responses: responses)
            let messages: [[String:Any]] = [["role":"user", "content":"offline"]]
            let plain: URLRequest
            if responses {
                plain = try await provider.buildResponsesAPIRequest(systemPrompt: nil, messages: messages, tools: nil, maxTokens: 12, stream: true)
            } else {
                plain = try await provider.buildChatCompletionsRequest(systemPrompt: nil, messages: messages, tools: nil, maxTokens: 12, stream: true)
            }
            let field = responses ? "input" : "messages"
            let agent = try await provider.makeStreamRawRequest(body: ["model":provider.model.id, field:messages, "stream":true], isResponsesAPI: responses)
            for request in [plain, agent] {
                XCTAssertEqual(request.url?.host, "fixture.invalid")
                XCTAssertEqual(request.url?.path, responses ? "/gateway/v2/responses" : "/gateway/v2/chat/completions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Public"), "model")
                XCTAssertEqual(request.value(forHTTPHeaderField: "api-key"), responses ? "fixture" : nil)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), responses ? nil : "Bearer fixture")
                XCTAssertFalse(request.httpShouldHandleCookies)
                let bytes = try XCTUnwrap(request.httpBody)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String:Any])
                XCTAssertEqual(json["temperature"] as? Double, 0.4)
                XCTAssertEqual(json["flag"] as? Bool, true)
                XCTAssertNotNil(json[field])
            }
        }
    }

    func testPerCallExtrasAndPathGuard() async throws {
        let provider = try makeProvider(responses: false)
        provider.chatExtraBody = ["temperature":0.8]
        let request = try await provider.buildChatCompletionsRequest(systemPrompt: nil, messages: [], tools: nil, maxTokens: 8, stream: true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertEqual(json["temperature"] as? Double, 0.8)
        provider.chatExtraBody = ["tools":[["type":"function"]]]
        do {
            _ = try await provider.buildChatCompletionsRequest(systemPrompt: nil, messages: [], tools: nil, maxTokens: 8, stream: true)
            XCTFail("protected passthrough")
        } catch { XCTAssertEqual(error as? ProviderAdapterRuntimeError, .reservedBodyKey) }
        provider.absoluteEndpointOverride = "/wrong"
        do {
            _ = try await provider.makeStreamRawRequest(body: [:], isResponsesAPI: false)
            XCTFail("endpoint override")
        } catch { XCTAssertEqual(error as? ProviderAdapterRuntimeError, .perCallEndpointOverrideUnsupported) }
    }

    func testCatalogIsAuthoritativeAndDeduplicated() throws {
        let result = try OpenAIModelsAPI.parseAdapterModels(Data(#"{"data":[{"id":"a"},{"id":"a"},{"id":"b"}]}"#.utf8))
        XCTAssertEqual(result.map(\.id), ["a", "b"])
        for payload in ["{}", #"{"data":[]}"#, #"{"data":[{"id":" "}]}"#, #"{"data":[{"id":"ok"},{}]}"#] {
            XCTAssertThrowsError(try OpenAIModelsAPI.parseAdapterModels(Data(payload.utf8)))
        }
    }
}
