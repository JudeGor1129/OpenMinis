import Foundation
import XCTest
@testable import Minis

final class ProviderAdapterCompilerTests: XCTestCase {
    private let destination = ProviderAdapterDestination(origin: "https://relay.example", basePath: "/v1", allowsLoopbackHTTP: false)

    private func profile(schema: Int = 1, wire: String = "openai-chat", path: String = "chat/completions", auth: String = "bearer", headers: [String: String] = [:], body: [String: AdapterJSONValue] = [:], revision: Int = 1) -> ProviderAdapterProfile {
        ProviderAdapterProfile(schemaVersion: schema, profileID: "test.standard", revision: revision, wireProtocol: wire, inferencePath: path, modelsPath: "models", authentication: auth, headers: headers, bodyDefaults: body, allowsToolCalls: true)
    }

    private func rejected(_ value: ProviderAdapterProfile, _ error: ProviderAdapterError, destination d: ProviderAdapterDestination? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ProviderAdapterCompiler.compile(value, destination: d ?? destination), file: file, line: line) {
            XCTAssertEqual($0 as? ProviderAdapterError, error, file: file, line: line)
        }
    }

    func testChatAndResponsesPaths() throws {
        let chat = try ProviderAdapterCompiler.compile(profile(), destination: destination)
        XCTAssertEqual(chat.inferenceURL.absoluteString, "https://relay.example/v1/chat/completions")
        XCTAssertEqual(chat.modelsURL?.absoluteString, "https://relay.example/v1/models")
        let responses = try ProviderAdapterCompiler.compile(profile(wire: "openai-responses", path: "responses"), destination: destination)
        XCTAssertEqual(responses.inferenceURL.path, "/v1/responses")
        XCTAssertEqual(responses.wireProtocol, "openai-responses")
    }

    func testUnknownSchemaAndProtocolFailClosed() {
        rejected(profile(schema: 2), .unsupportedSchema)
        rejected(profile(wire: "anthropic"), .unsupportedProtocol)
        rejected(profile(auth: "custom-script"), .unsupportedAuthentication)
        rejected(profile(revision: 0), .invalidIdentity)
    }

    func testHeaderNormalization() throws {
        let value = try ProviderAdapterCompiler.compile(profile(headers: ["X-Tenant": "fixture", "User-Agent": "Minis"]), destination: destination)
        XCTAssertEqual(value.headers, ["x-tenant": "fixture", "user-agent": "Minis"])
    }

    func testAuthenticationAndRoutingHeadersAreProtected() {
        for key in ["AUTHORIZATION", "Api-Key", "X-Api-Key", "Host", "Cookie", "Content-Length", "X-Minis-Net-Tag", "Proxy-Custom", "X-Conversation-Id"] {
            rejected(profile(headers: [key: "not-a-secret"]), .reservedHeader)
        }
    }

    func testHeaderInjectionAndCaseCollisionRejected() {
        rejected(profile(headers: ["X-Tenant": "ok\r\nInjected: bad"]), .invalidHeader)
        rejected(profile(headers: ["X Tenant": "ok"]), .invalidHeader)
        rejected(profile(headers: ["X-Tenant": "a", "x-tenant": "b"]), .invalidHeader)
    }

    func testCoreBodyCannotBeReplaced() {
        for key in ["model", "messages", "input", "tools", "stream", "instructions", "tool_choice", "conversation", "background"] {
            rejected(profile(body: [key: .null]), .reservedBodyKey)
        }
    }

    func testJSONTypesArePreserved() throws {
        let body: [String: AdapterJSONValue] = ["store": .bool(false), "seed": .integer(7), "label": .string("false"), "metadata": .object(["tags": .array([.string("fixture"), .null])])]
        let original = profile(body: body)
        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(ProviderAdapterProfile.self, from: data)
        let compiled = try ProviderAdapterCompiler.compile(restored, destination: destination)
        XCTAssertEqual(compiled.bodyDefaults, body)
        XCTAssertNotEqual(body["store"], body["label"])
    }

    func testLargeIntegerRoundTripWithoutDoubleConversion() throws {
        let value = AdapterJSONValue.integer(Int64.max)
        XCTAssertEqual(try JSONDecoder().decode(AdapterJSONValue.self, from: JSONEncoder().encode(value)), value)
    }

    func testNonfiniteAndUnsafeDoubleRejected() {
        for number in [Double.nan, Double.infinity, -Double.infinity, 9_007_199_254_740_992] {
            rejected(profile(body: ["value": .number(number)]), .invalidJSONValue)
        }
    }

    func testNestingAndNodeLimits() {
        var value = AdapterJSONValue.null
        for _ in 0..<18 { value = .array([value]) }
        rejected(profile(body: ["nested": value]), .configurationTooLarge)
        rejected(profile(body: ["wide": .array(Array(repeating: .null, count: 513))]), .configurationTooLarge)
    }

    func testConfigurationSizeLimits() {
        rejected(profile(headers: Dictionary(uniqueKeysWithValues: (0..<33).map { ("X-\($0)", "v") })), .configurationTooLarge)
        rejected(profile(body: ["long": .string(String(repeating: "v", count: 8193))]), .configurationTooLarge)
    }

    func testPathTraversalAndHostSwitchRejected() {
        for path in ["../responses", "/responses", "//evil.example/responses", "https://evil.example", "a/../responses", "%2e%2e/responses", "a//b", "responses?key=x", "a\\b", "responses#x", ""] {
            rejected(profile(path: path), .invalidEndpoint)
        }
    }

    func testOriginCredentialsQueriesAndPrefixesRejected() {
        for origin in ["https://user:pass@relay.example", "https://relay.example?key=x", "https://relay.example/#fragment", "https://relay.example/v1", "file:///tmp", "https://relay.example:0"] {
            rejected(profile(), .invalidEndpoint, destination: .init(origin: origin, basePath: "/v1", allowsLoopbackHTTP: false))
        }
    }

    func testCleartextRequiresExplicitLoopback() throws {
        for origin in ["http://relay.example", "http://192.168.1.1"] {
            rejected(profile(), .invalidEndpoint, destination: .init(origin: origin, basePath: "", allowsLoopbackHTTP: true))
        }
        rejected(profile(), .invalidEndpoint, destination: .init(origin: "http://127.0.0.1:8765", basePath: "", allowsLoopbackHTTP: false))
        let local = try ProviderAdapterCompiler.compile(profile(), destination: .init(origin: "http://127.0.0.1:8765", basePath: "", allowsLoopbackHTTP: true))
        XCTAssertEqual(local.inferenceURL.absoluteString, "http://127.0.0.1:8765/chat/completions")
    }

    func testInvalidBasePathCannotEscape() {
        for path in ["v1", "/v1/", "/../v1", "/v1?key=x", "//evil", "/%2f"] {
            rejected(profile(), .invalidEndpoint, destination: .init(origin: "https://relay.example", basePath: path, allowsLoopbackHTTP: false))
        }
    }

    func testCompilationDoesNotMutateProfile() throws {
        let original = profile(headers: ["X-Tenant": "same"], body: ["store": .bool(false)])
        let before = try JSONEncoder().encode(original)
        _ = try ProviderAdapterCompiler.compile(original, destination: destination)
        XCTAssertEqual(try JSONDecoder().decode(ProviderAdapterProfile.self, from: before), original)
        XCTAssertEqual(original.headers.keys.first, "X-Tenant")
    }
}

final class UnavailableAgentProviderTests: XCTestCase {
    func testUnsupportedAndMissingNeverReturnAStream() async {
        for reason in [ProviderUnavailableError.missingInstance, .unsupportedType] {
            let provider: any AgentProvider = UnavailableAgentProvider(model: .gpt4oMini, reason: reason)
            do {
                _ = try await provider.streamAgentMessage(messages: [], systemPrompt: nil, tools: [], maxTokens: 1)
                XCTFail("Unavailable provider unexpectedly returned a stream")
            } catch {
                XCTAssertEqual(error as? ProviderUnavailableError, reason)
            }
        }
    }
}
