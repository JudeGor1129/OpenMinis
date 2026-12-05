import XCTest
@testable import Minis

/// Synthetic responses only. These tests do not call WorkBuddy, change
/// Keychain, sign in, or send a check-in.
final class WorkBuddyTests: XCTestCase {
    func testRoutesStayAtTheFirstPartyOrigin() throws {
        let expected: [(WorkBuddyAPI.Route, String, String)] = [
            (.begin, "POST", "/v2/plugin/auth/state"),
            (.token("state-A.123"), "GET", "/v2/plugin/auth/token"),
            (.loginAccount("state-A.123"), "GET", "/v2/plugin/login/account"),
            (.refresh, "POST", "/v2/plugin/auth/token/refresh"),
            (.accounts, "GET", "/v2/plugin/accounts"),
            (.models, "GET", "/console/enterprises/personal/models"),
            (.credits, "POST", "/billing/meter/get-user-resource-summary"),
            (.checkInStatus, "POST", "/billing/meter/checkin-status"),
            (.claim, "POST", "/billing/meter/daily-checkin"),
        ]
        for (route, method, path) in expected {
            let request = try WorkBuddyAPI.makeRequest(route)
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "www.workbuddy.cn")
            XCTAssertEqual(url.path, path)
            XCTAssertEqual(request.httpMethod, method)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.httpBody, method == "POST" ? Data("{}".utf8) : nil)
        }
        let auth = try WorkBuddyAPI.makeRequest(.token("state-A.123")).url
        XCTAssertEqual(auth?.query, "state=state-A.123")
        XCTAssertThrowsError(try WorkBuddyAPI.makeRequest(.accounts, headers: ["Authorization": "a\rb"]))
    }

    func testHandoffAndChatRejectUntrustedURLs() throws {
        let positive = ["authUrl": "https://www.workbuddy.cn/login?state=state-A", "state": "state-A"]
        XCTAssertEqual(try WorkBuddyAPI.authorization(from: positive).state, "state-A")
        for bad in ["http://www.workbuddy.cn/login", "https://www.workbuddy.cn.evil.example/login",
                    "https://u@www.workbuddy.cn/login", "https://www.workbuddy.cn:8181/login",
                    "https://www.workbuddy.cn/login?state=other", "https://www.workbuddy.cn/login?state=state-A&state=state-A"] {
            XCTAssertThrowsError(try WorkBuddyAPI.authorization(from: ["authUrl": bad, "state": "state-A"]), bad)
        }
        let chat = "https://www.workbuddy.cn/v2/chat/completions"
        XCTAssertTrue(WorkBuddyAPI.isChatURL(try XCTUnwrap(URL(string: chat))))
        for bad in [chat + "?redirect=1", chat + "#x", chat + "/", "https://copilot.tencent.com/v2/chat/completions",
                    "https://www.workbuddy.cn/v2/chat/%63ompletions", "https://www.workbuddy.cn/v2/responses"] {
            XCTAssertFalse(WorkBuddyAPI.isChatURL(try XCTUnwrap(URL(string: bad))), bad)
        }
    }

    func testPollOnlyContinuesOnExplicitPending() throws {
        let pending = WorkBuddyAPI.Reply(http: 400, json: ["code": 11217])
        XCTAssertTrue(pending.isPending(11217))
        XCTAssertFalse(pending.isPending(12151))
        XCTAssertFalse(WorkBuddyAPI.Reply(http: 429, json: ["code": 11217]).isPending(11217))
        XCTAssertFalse(WorkBuddyAPI.Reply(http: 200, json: ["code": true]).isPending(11217))
        XCTAssertThrowsError(try WorkBuddyAPI.Reply(http: 200, json: ["code": 7, "data": [:]]).payload())
        XCTAssertThrowsError(try WorkBuddyAPI.Reply(http: 200, json: ["code": false, "data": [:]]).payload())
        XCTAssertThrowsError(try WorkBuddyAPI.Reply(http: 307, json: ["code": 0, "data": [:]]).payload())
    }

    func testRefreshUsesAbsoluteMillisecondsAndRelativeSeconds() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let json: [String: Any] = ["accessToken": "fixture-access", "expiresAt": 1_800_000_060_000.0,
                                   "refreshToken": "fixture-refresh", "refreshExpiresIn": 3_600]
        let original = try WorkBuddyGrant.parse(json, now: now)
        XCTAssertEqual(original.expires, now.addingTimeInterval(60))
        XCTAssertEqual(original.refreshExpires, now.addingTimeInterval(3600))
        let rotated = try WorkBuddyGrant.parse(["accessToken": "fixture-rotated", "expiresIn": 120], previous: original, now: now)
        XCTAssertEqual(rotated.expires, now.addingTimeInterval(120))
        XCTAssertEqual(rotated.refresh, original.refresh)
        let account = try WorkBuddyAccount.parse(["type": "personal", "uid": "fixture-one"])
        let session = WorkBuddyTokenStorage(sessionID: UUID(), grant: original, account: account, pendingGrant: rotated)
        let restored = try JSONDecoder().decode(WorkBuddyTokenStorage.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored, session)
        XCTAssertEqual(restored.pendingGrant?.refresh, original.refresh)
        let invalid: [[String: Any]] = [["accessToken": "fixture", "expiresAt": 1_800_000_060],
                                        ["accessToken": "bad\nheader"], ["accessToken": "fixture", "domain": "workbuddy.cn.evil.example"]]
        for bad in invalid {
            XCTAssertThrowsError(try WorkBuddyGrant.parse(bad, now: now))
        }
    }

    func testAccountRefreshMustConfirmTheSamePersonalAccount() throws {
        let personal = ["type": "personal", "uid": "fixture-one"]
        let other = ["type": "personal", "uid": "fixture-two"]
        let team = ["type": "exclusive", "uid": "fixture-one", "enterpriseId": "team-one"]
        XCTAssertEqual(try WorkBuddyAccount.confirm("fixture-one", with: ["accounts": [other, personal]]).uid, "fixture-one")
        for accounts in [[team], [other], [personal, personal], []] {
            XCTAssertThrowsError(try WorkBuddyAccount.confirm("fixture-one", with: ["accounts": accounts]))
        }
    }

    func testCreditsRemainDecimalAndUnknownPlanIsNotInvented() throws {
        let packages: [[String: Any]] = [
            ["PackageCode": "plan-fixture", "CycleTotalCapacity": 200,
             "CycleUsedCapacity": 50, "CycleRemainCapacity": 150],
            ["PackageCode": "extra-fixture", "CycleTotalCapacity": "337",
             "CycleUsedCapacity": "63.125", "CycleRemainCapacity": "273.875"],
        ]
        func reply(_ plan: String, _ packages: [[String: Any]]) -> [String: Any] {
            ["code": 0, "data": ["SubscriptionPackageCode": plan, "Packages": packages]]
        }
        let credits = try WorkBuddyCredits.parse(reply("plan-fixture", packages))
        XCTAssertEqual(credits.plan?.used, 50)
        XCTAssertEqual(credits.total.remaining, Decimal(string: "423.875"))
        XCTAssertNil(try WorkBuddyCredits.parse(reply("unknown", packages)).plan)
        var invalid = packages
        invalid[1]["CycleRemainCapacity"] = nil
        XCTAssertThrowsError(try WorkBuddyCredits.parse(reply("plan-fixture", invalid)))
        XCTAssertNil(WorkBuddyNumber.decimal(NSNumber(value: true)))
        XCTAssertNil(WorkBuddyNumber.decimal("-1"))
        XCTAssertNil(WorkBuddyNumber.decimal("10\n"))
        XCTAssertNil(WorkBuddyNumber.decimal("2x"))
    }

    func testCheckInUsesServerFlagsRatherThanRewardAssumptions() throws {
        let inactive = try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": false]])
        XCTAssertFalse(inactive.active)
        XCTAssertNil(inactive.credit)
        let received = try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": true, "today_checked_in": true, "today_credit": 25]])
        XCTAssertTrue(received.checkedIn)
        XCTAssertEqual(received.credit, 25)
        XCTAssertThrowsError(try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": true]]))
        XCTAssertThrowsError(try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": 1]]))
    }

    func testQuotaDescriptorRecognizesWorkBuddyWithoutRelayProbes() throws {
        let kind = try XCTUnwrap(QuotaInstanceDescriptor.ProviderKind(rawValue: "workBuddy"))
        var descriptor = QuotaInstanceDescriptor(instanceId: "fixture", label: "WorkBuddy",
            providerKind: kind, isOAuth: true, isEnabled: true, customBaseURL: nil)
        for host in [nil, "https://api.deepseek.com", "https://relay.example/v1"] as [String?] {
            for channel in [false, true] {
                descriptor.customBaseURL = host
                descriptor.isOpenCodeChannel = channel
                XCTAssertEqual(QuotaVendorDetector.vendor(for: descriptor), .unknown)
                XCTAssertEqual(QuotaAdapterRegistry.adapter(for: descriptor).adapterId, "unsupported.unknown")
            }
        }
        descriptor.isOpenCodeChannel = false
        descriptor.customBaseURL = nil
        descriptor.providerKind = .githubCopilot
        XCTAssertEqual(QuotaVendorDetector.vendor(for: descriptor), .githubCopilot)
        descriptor.providerKind = .openAI
        XCTAssertEqual(QuotaVendorDetector.vendor(for: descriptor), .codexSubscription)
        descriptor.customBaseURL = "https://api.deepseek.com"
        XCTAssertEqual(QuotaVendorDetector.vendor(for: descriptor), .deepSeek)
    }

    func testCatalogIsAccountScopedAndPreservesServerCapabilities() throws {
        let response: [String: Any] = ["code": 0, "data": [
            "agents": [["name": "cli", "models": ["image-capable", "text-only", "disabled"]]],
            "models": [
                ["id": "image-capable", "name": "Image input", "supportsImages": true],
                ["id": "text-only"], ["id": "image-capable"], ["id": "not-allowed"],
                ["id": "disabled", "disabled": true],
            ] as [[String: Any]],
        ]]
        let models = try WorkBuddyModelsAPI.parse(response)
        XCTAssertEqual(models.map(\.id), ["image-capable", "text-only"])
        XCTAssertEqual(models[0].modalityOverride, [.textInput, .textOutput, .imageInput])
        XCTAssertEqual(models[1].modalityOverride, .textOnly)
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parse(["data": ["models": []]]))
    }
}
