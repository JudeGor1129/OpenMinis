import Foundation
import XCTest
#if canImport(MinisWire)
@testable import MinisWire
#else
@testable import Minis
#endif

/// Full production request builders are executed; resulting URLRequest stays in memory.
/// This fixture never creates or uses URLSession; every auth value is synthetic.
final class WorkBuddyWireTests: XCTestCase {
    private let history = "literal history: 雪/\"quoted\"\\\nsecond line"

    private func provider(baseURL: String = "https://www.workbuddy.ai/v2", global: Bool = true,
                          context: WorkBuddyGlobalChatRequestContext = WorkBuddyGlobalChatRequestContext(),
                          resolve: @escaping @Sendable () -> String? = { "fixture-conversation" }) -> OpenAIProvider {
        let model = LLMModel(id: "wb-fixture-model", displayName: "Fixture", provider: "WorkBuddy Global")
        let p = OpenAIProvider(apiKey: "", model: model, customBaseURL: baseURL, appendV1Suffix: false)
        p.usesWorkBuddyGlobalChat = global
        let poisoned = ["Cookie": "fixture-cookie", "Host": "attacker.invalid", "Authorization": "poison",
                        "X-Conversation-ID": "poison", "X-Conversation-Request-ID": "poison",
                        "X-Conversation-Message-ID": "poison", "X-Injected": "poison"]
        p.extraHeaders = poisoned
        p.perRequestHeaders = { _ in poisoned }
        p.authorizedRequestHeaders = { url in
            guard WorkBuddyGlobalAPI.isChatURL(url) else { throw WorkBuddyGlobalError.untrustedEndpoint }
            return try await context.authorizedHeaders(resolveConversationID: resolve) {
                ["Authorization": "Bearer fixture-only-not-a-credential", "X-Domain": "www.workbuddy.ai",
                 "X-User-Id": "fixture-user", "X-Enterprise-Id": "fixture-enterprise"]
            }
        }
        return p
    }

    private func json(_ request: URLRequest, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody, file: file, line: line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
    }

    private func assertAuthorized(_ request: URLRequest, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(request.url?.absoluteString, "https://www.workbuddy.ai/v2/chat/completions", file: file, line: line)
        XCTAssertEqual(request.httpMethod, "POST", file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only-not-a-credential", file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Domain"), "www.workbuddy.ai", file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-Id"), "fixture-user", file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Enterprise-Id"), "fixture-enterprise", file: file, line: line)
        for name in ["Cookie", "Host", "X-Injected"] {
            XCTAssertNil(request.value(forHTTPHeaderField: name), file: file, line: line)
        }
        XCTAssertFalse(request.httpShouldHandleCookies, file: file, line: line)
        for name in ["X-Conversation-ID", "X-Conversation-Request-ID", "X-Conversation-Message-ID"] {
            XCTAssertNotNil(request.value(forHTTPHeaderField: name), file: file, line: line)
            XCTAssertNotEqual(request.value(forHTTPHeaderField: name), "poison", file: file, line: line)
        }
    }

    func testStreamRawPreparesDefaultSystemHistoryAndToolContinuationWithoutTransport() async throws {
        let p = provider()
        let request = try await p.makeStreamRawRequest(body: [
            "model": p.model.id, "messages": [["role": "user", "content": history]],
            "tools": [["type": "function", "function": ["name": "fixture_tool"]]],
            "tool_choice": "auto", "stream": true
        ], isResponsesAPI: false)
        assertAuthorized(request)
        let body = try json(request)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertFalse((messages.first?["content"] as? String ?? "").isEmpty)
        XCTAssertEqual(messages.filter { ($0["role"] as? String) == "system" }.count, 1)
        XCTAssertEqual(messages.last?["content"] as? String, history)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual((body["tools"] as? [[String: Any]])?.count, 1)
    }

    func testChatBuilderDoesNotDuplicateSystemAndNilPromptGetsDefault() async throws {
        let p = provider()
        let prompt = "caller system text — preserve exactly"
        let request = try await p.buildChatCompletionsRequest(systemPrompt: nil,
            messages: [["role": "system", "content": prompt], ["role": "user", "content": history]],
            tools: nil, maxTokens: 64, stream: true)
        assertAuthorized(request)
        let body = try json(request)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.filter { ($0["role"] as? String) == "system" }.count, 1)
        XCTAssertEqual(messages.first?["content"] as? String, prompt)
        XCTAssertEqual(messages.last?["content"] as? String, history)
        XCTAssertEqual(body["stream"] as? Bool, true)

        let quick = try await p.buildChatCompletionsRequest(systemPrompt: nil,
            messages: [["role": "user", "content": history]], tools: nil, maxTokens: 32, stream: true)
        let quickMessages = try XCTUnwrap(try json(quick)["messages"] as? [[String: Any]])
        XCTAssertEqual(quickMessages.first?["role"] as? String, "system")
        XCTAssertFalse((quickMessages.first?["content"] as? String ?? "").isEmpty)
        XCTAssertEqual(quickMessages.filter { ($0["role"] as? String) == "system" }.count, 1)
    }

    func testAuthorizedConversationHeadersSurviveAndObserveDraftPromotion() async throws {
        let context = WorkBuddyGlobalChatRequestContext()
        let current = WireConversationID()
        let p = provider(context: context, resolve: { current.value() })
        func build() async throws -> URLRequest {
            try await p.buildChatCompletionsRequest(systemPrompt: nil,
                messages: [["role": "user", "content": "draft promotion"]], tools: nil, maxTokens: 16, stream: true)
        }
        let draft = try await build()
        XCTAssertEqual(draft.value(forHTTPHeaderField: "X-Conversation-ID"), "draft-session")
        current.promote()
        let saved = try await build()
        XCTAssertEqual(saved.value(forHTTPHeaderField: "X-Conversation-ID"), "saved-session")
        XCTAssertEqual(saved.value(forHTTPHeaderField: "X-User-Id"), "fixture-user")
        XCTAssertEqual(saved.value(forHTTPHeaderField: "X-Enterprise-Id"), "fixture-enterprise")
        XCTAssertEqual(saved.value(forHTTPHeaderField: "X-Conversation-Request-ID"), draft.value(forHTTPHeaderField: "X-Conversation-Request-ID"))
        XCTAssertNotEqual(saved.value(forHTTPHeaderField: "X-Conversation-Message-ID"), draft.value(forHTTPHeaderField: "X-Conversation-Message-ID"))
        assertAuthorized(draft)
        assertAuthorized(saved)
    }

    func testNonGlobalAndDomesticProvidersDoNotReceiveGlobalWireMutation() async throws {
        for base in ["https://wire-fixture.invalid/v1", "https://www.workbuddy.cn/v2"] {
            let p = provider(baseURL: base, global: false)
            p.authorizedRequestHeaders = nil
            p.extraHeaders = [:]
            p.perRequestHeaders = nil
            let request = try await p.buildChatCompletionsRequest(systemPrompt: nil,
                messages: [["role": "user", "content": history]], tools: nil, maxTokens: 24, stream: true)
            let messages = try XCTUnwrap(try json(request)["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.count, 1)
            XCTAssertEqual(messages[0]["role"] as? String, "user")
            XCTAssertEqual(messages[0]["content"] as? String, history)
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Conversation-ID"))
        }
    }

    func testExplicitSystemParameterAndExistingSystemsRemainIntact() async throws {
        let p = provider()
        for previous in [false, true] {
            var messages: [[String: Any]] = [["role": "user", "content": history]]
            if previous { messages.insert(["role": "system", "content": "existing"], at: 0) }
            let request = try await p.buildChatCompletionsRequest(systemPrompt: "explicit",
                messages: messages, tools: nil, maxTokens: 64, stream: true)
            let result = try XCTUnwrap(try json(request)["messages"] as? [[String: Any]])
            XCTAssertEqual(result.count, messages.count + 1)
            XCTAssertEqual(result.first?["content"] as? String, "explicit")
            XCTAssertEqual(try JSONSerialization.data(withJSONObject: Array(result.dropFirst()), options: [.sortedKeys]),
                           try JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys]))
        }
    }

    func testToolHistoryPreservedAndBothBuildersShareTurnButNotCallID() async throws {
        let context = WorkBuddyGlobalChatRequestContext()
        context.beginUserTurn()
        let p = provider(context: context)
        let messages: [[String: Any]] = [
            ["role": "user", "content": history],
            ["role": "assistant", "content": NSNull(), "tool_calls": [["id": "call-fixture", "type": "function", "function": ["name": "fixture_tool", "arguments": "{}"]]]],
            ["role": "tool", "tool_call_id": "call-fixture", "content": "tool result"]
        ]
        let body: [String: Any] = ["model": p.model.id, "messages": messages, "stream": true, "max_completion_tokens": 33,
                                  "tools": [["type": "function", "function": ["name": "fixture_tool"]]], "tool_choice": "auto"]
        let first = try await p.makeStreamRawRequest(body: body, isResponsesAPI: false)
        let second = try await p.buildChatCompletionsRequest(systemPrompt: nil, messages: messages, tools: nil, maxTokens: 33, stream: true)
        let output = try json(first)
        let result = try XCTUnwrap(output["messages"] as? [[String: Any]])
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: Array(result.dropFirst()), options: [.sortedKeys]),
                       try JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys]))
        XCTAssertEqual(output["max_tokens"] as? Int, 33)
        XCTAssertNil(output["max_completion_tokens"])
        XCTAssertEqual(output["tool_choice"] as? String, "auto")
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Conversation-Request-ID"), second.value(forHTTPHeaderField: "X-Conversation-Request-ID"))
        XCTAssertNotEqual(first.value(forHTTPHeaderField: "X-Conversation-Message-ID"), second.value(forHTTPHeaderField: "X-Conversation-Message-ID"))
        context.beginUserTurn()
        let next = try await p.makeStreamRawRequest(body: body, isResponsesAPI: false)
        XCTAssertNotEqual(first.value(forHTTPHeaderField: "X-Conversation-Request-ID"), next.value(forHTTPHeaderField: "X-Conversation-Request-ID"))
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Conversation-ID"), next.value(forHTTPHeaderField: "X-Conversation-ID"))
        for request in [first, second, next] { assertAuthorized(request) }
    }

    func testAuthSuspensionSnapshotsOldTurnButObservesPromotedConversation() async throws {
        let context = WorkBuddyGlobalChatRequestContext()
        let current = WireConversationID()
        context.beginUserTurn()
        let before = context.headers(conversationID: nil)
        let result = try await context.authorizedHeaders(resolveConversationID: { current.value() }) {
            await Task.yield()
            context.beginUserTurn()
            current.promote()
            return ["X-Conversation-ID": "poison", "X-Conversation-Request-ID": "poison"]
        }
        XCTAssertEqual(result["X-Conversation-Request-ID"], before["X-Conversation-Request-ID"])
        XCTAssertNotEqual(result["X-Conversation-Request-ID"], context.headers(conversationID: nil)["X-Conversation-Request-ID"])
        XCTAssertEqual(result["X-Conversation-ID"], "saved-session")
        XCTAssertNotEqual(result["X-Conversation-Message-ID"], before["X-Conversation-Message-ID"])
    }

    func testStandaloneContextSeparatesTurnsAndContextsWithoutLosingFallback() async throws {
        let context = WorkBuddyGlobalChatRequestContext(preservesRequestIDAcrossCalls: false)
        let p = provider(context: context, resolve: { nil })
        let body: [String: Any] = ["model": p.model.id, "messages": [["role": "user", "content": "fixture"]]]
        let a = try await p.makeStreamRawRequest(body: body, isResponsesAPI: false)
        let b = try await p.makeStreamRawRequest(body: body, isResponsesAPI: false)
        XCTAssertEqual(a.value(forHTTPHeaderField: "X-Conversation-ID"), b.value(forHTTPHeaderField: "X-Conversation-ID"))
        XCTAssertNotEqual(a.value(forHTTPHeaderField: "X-Conversation-Request-ID"), b.value(forHTTPHeaderField: "X-Conversation-Request-ID"))
        XCTAssertNotEqual(a.value(forHTTPHeaderField: "X-Conversation-Message-ID"), b.value(forHTTPHeaderField: "X-Conversation-Message-ID"))
        let other = provider(resolve: { nil })
        let c = try await other.makeStreamRawRequest(body: body, isResponsesAPI: false)
        XCTAssertNotEqual(a.value(forHTTPHeaderField: "X-Conversation-ID"), c.value(forHTTPHeaderField: "X-Conversation-ID"))
    }

    func testCancelledAuthorizationNeverReturnsPreparedRequest() async throws {
        let p = provider()
        p.authorizedRequestHeaders = { _ in throw CancellationError() }
        for raw in [true, false] {
            do {
                if raw {
                    _ = try await p.makeStreamRawRequest(body: ["model": p.model.id, "messages": []], isResponsesAPI: false)
                } else {
                    _ = try await p.buildChatCompletionsRequest(systemPrompt: nil, messages: [], tools: nil, maxTokens: 8, stream: true)
                }
                XCTFail("cancelled authorization returned a request")
            } catch is CancellationError {} catch { XCTFail("cancellation translated: \(error)") }
        }
    }

    func testMaliciousURLIsRejectedBeforeTransport() async throws {
        let p = provider(baseURL: "https://attacker.invalid/v2")
        do {
            _ = try await p.buildChatCompletionsRequest(systemPrompt: nil,
                messages: [["role": "user", "content": "fixture only"]], tools: nil, maxTokens: 8, stream: true)
            XCTFail("untrusted route must be rejected during preparation")
        } catch {
            XCTAssertTrue(error is WorkBuddyGlobalError)
        }
    }
}

private final class WireConversationID: @unchecked Sendable {
    private let lock = NSLock()
    private var current = "draft-session"
    func value() -> String { lock.lock(); defer { lock.unlock() }; return current }
    func promote() { lock.lock(); defer { lock.unlock() }; current = "saved-session" }
}
