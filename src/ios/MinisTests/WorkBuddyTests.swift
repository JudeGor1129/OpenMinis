import XCTest
@testable import Minis

/// Synthetic responses only. These tests do not call WorkBuddy, change
/// Keychain, sign in, or send a check-in.
final class WorkBuddyTests: XCTestCase {
    func testCheckInPresenterStateMatrix() {
        typealias State = WorkBuddyCheckInPresentation.State
        let available = WorkBuddyCheckInStatus(active: true, checkedIn: false, credit: nil)
        let inactive = WorkBuddyCheckInStatus(active: false, checkedIn: false, credit: nil)
        let checked = WorkBuddyCheckInStatus(active: true, checkedIn: true, credit: 25)
        let creditError = WorkBuddyDataError.invalidCredits.localizedDescription
        let claimError = WorkBuddyDataError.checkInFailed.localizedDescription
        let rows: [(WorkBuddyCheckInStatus?, String?, State)] = [
            (nil, nil, .unknown), (nil, creditError, .failed), (nil, claimError, .failed),
            (nil, WorkBuddyDataError.invalidCheckIn.localizedDescription, .failed),
            (inactive, nil, .inactive), (inactive, creditError, .inactive), (inactive, claimError, .inactive),
            (available, nil, .available), (available, creditError, .available), (available, claimError, .failed),
            (checked, nil, .checkedIn), (checked, creditError, .checkedIn), (checked, claimError, .checkedIn),
            (.init(active: false, checkedIn: true, credit: nil), nil, .checkedIn),
        ]
        for (status, error, base) in rows {
            for enabled in [false, true] {
                for busy in [false, true] {
                    let value = WorkBuddyCheckInPresentation(status: status, isBusy: busy, isEnabled: enabled, error: error)
                    let expected: State = busy ? .querying : (base == .available && !enabled ? .providerDisabled : base)
                    XCTAssertEqual(value.state, expected)
                    XCTAssertEqual(value.canClaim, expected == .available)
                    XCTAssertEqual(value.canRefresh, !busy)
                    XCTAssertFalse(value.buttonTitle.isEmpty)
                    XCTAssertFalse(value.message.isEmpty)
                }
            }
        }
    }

    func testCheckInPresenterExplainsUnknownInactiveAndFailure() {
        let unknown = WorkBuddyCheckInPresentation(status: nil, isBusy: false, isEnabled: true, error: nil)
        let inactive = WorkBuddyCheckInPresentation(status: .init(active: false, checkedIn: false, credit: nil),
            isBusy: false, isEnabled: true, error: nil)
        let failed = WorkBuddyCheckInPresentation(status: nil, isBusy: false, isEnabled: true, error: "fixture-status-error")
        XCTAssertEqual(unknown.buttonTitle, AppLocalized("Check-in status unknown"))
        XCTAssertEqual(unknown.message, AppLocalized("Refresh to check today's check-in status."))
        XCTAssertEqual(inactive.buttonTitle, AppLocalized("Check-in unavailable"))
        XCTAssertEqual(inactive.message, AppLocalized("The provider reports that check-in is inactive. No claim will be sent while it is inactive. Refresh later to check again."))
        XCTAssertEqual(failed.buttonTitle, AppLocalized("Check-in not confirmed"))
        XCTAssertEqual(failed.message, AppLocalized("Could not confirm the check-in status or result. Refresh the status before trying again."))
        XCTAssertNotEqual(unknown.message, inactive.message)
        XCTAssertNotEqual(unknown.message, failed.message)
        for value in [unknown, inactive, failed] {
            XCTAssertFalse(value.canClaim)
            XCTAssertTrue(value.canRefresh)
        }
        let busy = WorkBuddyCheckInPresentation(status: nil, isBusy: true, isEnabled: true, error: "fixture-old-error")
        XCTAssertEqual(busy.buttonTitle, AppLocalized("Checking check-in status…"))
        XCTAssertEqual(busy.message, AppLocalized("Checking today's check-in status. Please wait."))
    }

    func testCheckInPresenterDoesNotInferEligibilityFromReward() {
        for credit in [nil, Decimal.zero, Decimal(25)] as [Decimal?] {
            for active in [false, true] {
                for checked in [false, true] {
                    let status = WorkBuddyCheckInStatus(active: active, checkedIn: checked, credit: credit)
                    let value = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: true, error: nil)
                    XCTAssertEqual(value.canClaim, active && !checked)
                    if checked { XCTAssertEqual(value.state, .checkedIn) }
                }
            }
        }
    }

    func testCheckInPresenterCreditErrorsDoNotInventCheckInFailure() {
        for status in [WorkBuddyCheckInStatus(active: false, checkedIn: false, credit: nil),
                       .init(active: true, checkedIn: false, credit: nil),
                       .init(active: true, checkedIn: true, credit: 25)] {
            let original = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: true, error: nil)
            for error in ["fixture-credit-network-error", WorkBuddyDataError.invalidCredits.localizedDescription] {
                let value = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: true, error: error)
                XCTAssertEqual(value.state, original.state)
                XCTAssertEqual(value.canClaim, original.canClaim)
                XCTAssertEqual(value.buttonTitle, original.buttonTitle)
                XCTAssertEqual(value.message, original.message)
            }
        }
    }

    func testCheckInPresenterRequiresSeparateRefreshAfterInvalidation() {
        let available = WorkBuddyCheckInStatus(active: true, checkedIn: false, credit: nil)
        let confirmed = WorkBuddyCheckInPresentation(status: available, isBusy: false, isEnabled: true, error: nil)
        XCTAssertTrue(confirmed.canClaim)
        let invalidated = WorkBuddyCheckInPresentation(status: nil, isBusy: false, isEnabled: true, error: "fixture-status-error")
        XCTAssertEqual(invalidated.state, .failed)
        XCTAssertFalse(invalidated.canClaim)
        XCTAssertTrue(invalidated.canRefresh)
        // The store's known cooldown/unconfirmed-result error also requires a
        // separate refresh even when its last status was active and unclaimed.
        let unconfirmed = WorkBuddyCheckInPresentation(status: available, isBusy: false, isEnabled: true,
            error: WorkBuddyDataError.checkInFailed.localizedDescription)
        XCTAssertEqual(unconfirmed.state, .failed)
        XCTAssertFalse(unconfirmed.canClaim)
        XCTAssertTrue(unconfirmed.canRefresh)
        let stillUnknown = WorkBuddyCheckInPresentation(status: nil, isBusy: false, isEnabled: true, error: nil)
        XCTAssertFalse(stillUnknown.canClaim)
        let refreshed = WorkBuddyCheckInPresentation(status: available, isBusy: false, isEnabled: true, error: nil)
        XCTAssertTrue(refreshed.canClaim)
        let disabled = WorkBuddyCheckInPresentation(status: available, isBusy: false, isEnabled: false, error: nil)
        XCTAssertFalse(disabled.canClaim)
        XCTAssertTrue(disabled.canRefresh)
        XCTAssertEqual(disabled.message, AppLocalized("This provider is disabled. Refresh is still available; enable it before checking in."))
    }

    func testCheckInPresenterShowsOnlyReportedReward() {
        let noReward = WorkBuddyCheckInPresentation(status: .init(active: true, checkedIn: true, credit: nil),
            isBusy: false, isEnabled: true, error: nil)
        XCTAssertEqual(noReward.message, AppLocalized("Checked in today"))
        for credit in [Decimal.zero, Decimal(string: "25.125")!] {
            let value = WorkBuddyCheckInPresentation(status: .init(active: true, checkedIn: true, credit: credit),
                isBusy: false, isEnabled: true, error: nil)
            XCTAssertEqual(value.message, String(format: AppLocalized("Checked in today (+%@ credits)"), WorkBuddyNumber.display(credit)))
            XCTAssertFalse(value.canClaim)
        }
    }

    func testCheckInPresenterPreservesInactiveParserContract() throws {
        // Existing parser intentionally ignores today_* when active is false.
        // This test records that limitation; it does not change API semantics.
        let parsed = try WorkBuddyCheckInStatus.parse(["code": 0,
            "data": ["active": false, "today_checked_in": true, "today_credit": 25]])
        XCTAssertFalse(parsed.active)
        XCTAssertFalse(parsed.checkedIn)
        XCTAssertNil(parsed.credit)
        let value = WorkBuddyCheckInPresentation(status: parsed, isBusy: false, isEnabled: true, error: nil)
        XCTAssertEqual(value.state, .inactive)
        XCTAssertFalse(value.canClaim)
        // If a trusted model does carry checkedIn=true, never offer a repeat claim.
        let explicit = WorkBuddyCheckInPresentation(status: .init(active: false, checkedIn: true, credit: 25),
            isBusy: false, isEnabled: true, error: nil)
        XCTAssertEqual(explicit.state, .checkedIn)
        XCTAssertFalse(explicit.canClaim)
    }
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

    func testGlobalRoutesStayOnTheInternationalOrigin() throws {
        let state = try XCTUnwrap(WorkBuddyGlobalAPI.makeRequest(.begin).url)
        XCTAssertEqual(state.absoluteString, "https://www.workbuddy.ai/v2/plugin/auth/state?platform=workbuddy-ai")
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.token("state-A.123")).url?.query, "state=state-A.123")
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.account).url?.path, "/v2/plugin/account")
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.accounts).url?.path, "/v2/plugin/accounts")
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.models("enterprise-A")).url?.path,
                       "/console/enterprises/enterprise-A/config/models")
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.models(nil)).url?.path,
                       "/console/enterprises/personal/config/models")
        for route in [WorkBuddyGlobalAPI.Route.account, .refresh] {
            XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(route).url?.host, "www.workbuddy.ai")
        }
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.models("../escape")))
    }

    func testGlobalChatRequiresExactInternationalHTTPSPath() throws {
        XCTAssertTrue(WorkBuddyGlobalAPI.isChatURL(try XCTUnwrap(
            URL(string: "https://www.workbuddy.ai/v2/chat/completions"))))
        for raw in ["http://www.workbuddy.ai/v2/chat/completions",
                    "https://www.workbuddy.ai:444/v2/chat/completions",
                    "https://u@www.workbuddy.ai/v2/chat/completions",
                    "https://www.workbuddy.ai/v2/chat/completions?x=1",
                    "https://www.workbuddy.ai/v2/chat/completions#x",
                    "https://www.workbuddy.cn/v2/chat/completions",
                    "https://copilot.tencent.com/v2/chat/completions",
                    "https://www.workbuddy.ai/v2/responses"] {
            XCTAssertFalse(WorkBuddyGlobalAPI.isChatURL(try XCTUnwrap(URL(string: raw))), raw)
        }
    }

    func testGlobalHandoffRejectsForeignAndMismatchedStates() throws {
        let accepted: [String: Any] = ["state": "state-A.123",
            "authUrl": "https://www.workbuddy.ai/login?platform=workbuddy-ai&state=state-A.123"]
        XCTAssertEqual(try WorkBuddyGlobalAPI.handoff(accepted).state, "state-A.123")
        for (label, value) in [
            ("foreign", ["state": "s", "authUrl": "https://www.workbuddy.cn/login?state=s"]),
            ("http", ["state": "s", "authUrl": "http://www.workbuddy.ai/login?state=s"]),
            ("userinfo", ["state": "s", "authUrl": "https://u@www.workbuddy.ai/login?state=s"]),
            ("fragment", ["state": "s", "authUrl": "https://www.workbuddy.ai/login?state=s#x"]),
            ("mismatch", ["state": "s", "authUrl": "https://www.workbuddy.ai/login?state=other"]),
        ] as [(String, [String: Any])] {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.handoff(value), label)
        }
    }

    func testGlobalGrantAndAccountParsingKeepIdentityBound() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let grant = try WorkBuddyGlobalGrant.parse([
            "accessToken": "fixture-access", "refreshToken": "fixture-refresh",
            "expiresIn": 120, "refreshExpiresIn": 3600,
        ], now: now)
        XCTAssertEqual(grant.expiresAt, now.addingTimeInterval(120))
        XCTAssertEqual(grant.refreshToken, "fixture-refresh")
        XCTAssertThrowsError(try WorkBuddyGlobalGrant.parse([
            "accessToken": "fixture", "expiresAt": 1_800_000_060.0,
        ], now: now))
        let personal = try WorkBuddyGlobalAccount.parse(["uid": "fixture-user", "type": "personal"])
        let team = try WorkBuddyGlobalAccount.parse([
            "uid": "fixture-user", "type": "exclusive", "enterpriseId": "fixture-team",
        ])
        XCTAssertNotEqual(personal.identityKey, team.identityKey)
        XCTAssertThrowsError(try WorkBuddyGlobalAccount.parse([
            "uid": "fixture-user", "type": "personal", "enterpriseId": "fixture-team",
        ]))
        XCTAssertThrowsError(try WorkBuddyGlobalAccount.parse([
            "uid": "fixture-user", "type": "personal", "pluginEnabled": false,
        ]))
    }

    func testGlobalCatalogPreservesAccountScopedRows() throws {
        let rows: [[String: Any]] = [
            ["id": "chat-a", "name": "Chat A", "tags": ["chat"], "supportsImages": true],
            ["id": "chat-b", "name": "Chat B", "tags": ["chat", "coding"], "supportsReasoning": true],
            ["id": "embedding", "name": "Embedding", "tags": ["embedding"]],
            ["id": "disabled", "name": "Disabled", "tags": ["chat"], "disabled": true],
            ["id": "chat-a", "name": "Duplicate", "tags": ["chat"]],
        ]
        let parsed = try WorkBuddyModelsAPI.parseGlobalRows(rows)
        XCTAssertEqual(parsed.map(\.id), ["chat-a", "chat-b"])
        XCTAssertTrue(parsed[0].modalityOverride?.contains(.imageInput) == true)
        XCTAssertTrue(parsed[1].supportsReasoning == true)
        XCTAssertTrue(parsed.allSatisfy { $0.provider == "WorkBuddy AI" })
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalRows([]))
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalRows([["id": "embedding", "tags": ["embedding"]]]))
        XCTAssertEqual(try WorkBuddyModelsAPI.parseGlobalRows([["id": "untagged", "name": "Untagged"]]).map(\.id), ["untagged"])
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalRows([["id": "../../escape", "tags": ["chat"]]]))
    }
}
