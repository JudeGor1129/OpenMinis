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
            (inactive, nil, .inactive), (inactive, creditError, .inactive),
            (inactive, WorkBuddyDataError.invalidCheckIn.localizedDescription, .inactive),
            (inactive, claimError, .inactive),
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
            (.checkInStatus, "POST", "/v2/billing/meter/checkin-status"),
            (.checkInActivityStatus, "POST", "/v2/billing/meter/checkin-activity-status"),
            (.claim, "POST", "/v2/billing/meter/daily-checkin"),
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

    func testDomesticCheckInV2RequestsUseExactURLsWithoutChangingIdentity() throws {
        let headers = ["Authorization": "Bearer fixture-access", "X-User-Id": "fixture-user",
                       "X-Domain": "fixture-domain"]
        let paths: [(WorkBuddyAPI.Route, String)] = [
            (.checkInActivityStatus, "/v2/billing/meter/checkin-activity-status"),
            (.checkInStatus, "/v2/billing/meter/checkin-status"),
            (.claim, "/v2/billing/meter/daily-checkin"),
        ]
        for (route, path) in paths {
            // Request construction only: no network, refresh, login or claim runs.
            let request = try WorkBuddyAPI.makeRequest(route, headers: headers)
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://www.workbuddy.cn" + path)
            XCTAssertEqual(url.path.components(separatedBy: "/v2/").count, 2)
            XCTAssertNil(url.query)
            XCTAssertNil(url.fragment)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.httpBody, Data("{}".utf8))
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Minis-WorkBuddy/1")
            for (name, value) in headers { XCTAssertEqual(request.value(forHTTPHeaderField: name), value) }
            XCTAssertThrowsError(try WorkBuddyAPI.makeRequest(route,
                headers: ["Authorization": "Bearer bad\r\nheader"]))
        }
        XCTAssertEqual(try WorkBuddyAPI.makeRequest(.credits).url?.absoluteString,
                       "https://www.workbuddy.cn/billing/meter/get-user-resource-summary")
        XCTAssertEqual(try WorkBuddyAPI.makeRequest(.begin).url?.absoluteString,
                       "https://www.workbuddy.cn/v2/plugin/auth/state?platform=CLI")
    }

    @MainActor
    func testCheckInV2ActivityStatusCannotProbeLegacyForMorePermissiveEligibility() async throws {
        for checked in [false, true] {
            var requests: [String] = []
            let reading = try await WorkBuddyCheckInReader.read { route in
                let request = try WorkBuddyAPI.makeRequest(route)
                let url = try XCTUnwrap(request.url)
                requests.append(url.absoluteString)
                if route.path == "/v2/billing/meter/checkin-activity-status" {
                    return .init(http: 200, json: ["code": 0, "data": [
                        "active": false, "today_checked_in": checked]])
                }
                // Trap: a faulty alternate-eligibility probe would return active=true.
                return .init(http: 200, json: ["code": 0, "data": [
                    "active": true, "today_checked_in": false]])
            }
            XCTAssertEqual(requests, ["https://www.workbuddy.cn/v2/billing/meter/checkin-activity-status"])
            XCTAssertEqual(reading.source, .activity)
            XCTAssertFalse(reading.status.active)
            let presentation = WorkBuddyCheckInPresentation(status: reading.status, isBusy: false,
                isEnabled: true, error: nil)
            XCTAssertFalse(presentation.canClaim)
            XCTAssertTrue(presentation.canRefresh)
        }

        var paths: [String] = []
        let eligible = try await WorkBuddyCheckInReader.read { route in
            paths.append(route.path)
            return .init(http: 200, json: ["code": 0, "data": [
                "active": true, "today_checked_in": false]])
        }
        let confirmed = try await WorkBuddyCheckInReader.read(source: eligible.source) { route in
            paths.append(route.path)
            return .init(http: 200, json: ["code": 0, "data": [
                "active": true, "today_checked_in": true, "today_credit": 25]])
        }
        XCTAssertEqual(paths, ["/v2/billing/meter/checkin-activity-status",
                               "/v2/billing/meter/checkin-activity-status"])
        XCTAssertEqual(confirmed.source, eligible.source)
        XCTAssertTrue(confirmed.status.checkedIn)
        // This models the read/confirmation seam, not a real claim or Store run.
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
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.loginAccount("state-A.123")).url?.path, "/v2/plugin/login/account")
        XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(.accounts).url?.path, "/v2/plugin/accounts")
        let enterprise: WorkBuddyGlobalAPI.Route = .models("enterprise-A")
        let personal: WorkBuddyGlobalAPI.Route = .models(nil)
        for (route, scope) in [(enterprise, "enterprise-A"), (personal, "personal")] {
            let request = try WorkBuddyGlobalAPI.makeRequest(route, accessToken: "fixture-access")
            XCTAssertEqual(request.url?.absoluteString, "https://www.workbuddy.ai/console/enterprises/\(scope)/models")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
        for route in [WorkBuddyGlobalAPI.Route.loginAccount("state-A.123"), .refresh] {
            XCTAssertEqual(try WorkBuddyGlobalAPI.makeRequest(route).url?.host, "www.workbuddy.ai")
        }
        for bad in ["../escape", ".", "..", "personal", "", "%2F", "a?b", "#fragment"] {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.models(bad)), bad)
        }
    }

    func testGlobalModelCatalogRoutesUseOfficialAccountModelsEndpoint() throws {
        let personal = try WorkBuddyGlobalAPI.makeRequest(.models(nil), accessToken: "fixture-access",
            extraHeaders: ["X-User-Id": "fixture-user", "X-Requested-With": "XMLHttpRequest"])
        XCTAssertEqual(personal.url?.absoluteString, "https://www.workbuddy.ai/console/enterprises/personal/models")
        XCTAssertEqual(personal.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
        XCTAssertEqual(personal.value(forHTTPHeaderField: "X-User-Id"), "fixture-user")
        XCTAssertEqual(personal.value(forHTTPHeaderField: "X-Requested-With"), "XMLHttpRequest")
        let enterprise = try WorkBuddyGlobalAPI.makeRequest(.models("fixture-enterprise"), accessToken: "fixture-access")
        XCTAssertEqual(enterprise.url?.absoluteString,
                       "https://www.workbuddy.ai/console/enterprises/fixture-enterprise/models")
        for bad in [".", "..", "personal", "../personal", "bad/id", "bad?x", "bad#x", "bad\\nid"] {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.models(bad)), bad)
        }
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

    func testGlobalLoginAccountCarriesStateAndFreshBearerWithoutAccountContext() throws {
        let state = "fixture-state-A.123"
        let request = try WorkBuddyGlobalAPI.makeRequest(.loginAccount(state), accessToken: "fixture-access")
        XCTAssertEqual(request.url?.absoluteString, "https://www.workbuddy.ai/v2/plugin/login/account?state=" + state)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Domain"), "www.workbuddy.ai")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-No-Authorization"))
        for header in ["X-No-User-Id", "X-No-Enterprise-Id", "X-No-Department-Info", "X-No-Tenant-Id"] {
            XCTAssertEqual(request.value(forHTTPHeaderField: header), "true", header)
        }
        XCTAssertNil(request.value(forHTTPHeaderField: "X-User-Id"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Enterprise-Id"))
        for route in [WorkBuddyGlobalAPI.Route.begin, .token(state), .loginAccount(state)] {
            for header in ["X-User-Id", "x-user-id", "X-Enterprise-Id", "X-ENTERPRISE-ID"] {
                XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(route,
                    extraHeaders: [header: "fixture-previous-account"]), header)
            }
        }
        for bad in ["", "../other", "a&state=other", "bad\nstate"] {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.token(bad)))
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.loginAccount(bad)))
        }
        let token = try WorkBuddyGlobalAPI.makeRequest(.token(state))
        XCTAssertEqual(token.value(forHTTPHeaderField: "X-No-Authorization"), "true")
        XCTAssertNil(token.value(forHTTPHeaderField: "Authorization"))
        let models = try WorkBuddyGlobalAPI.makeRequest(.models(nil), accessToken: "fixture-access",
            extraHeaders: ["X-User-Id": "fixture-user"])
        XCTAssertEqual(models.value(forHTTPHeaderField: "X-User-Id"), "fixture-user")
        XCTAssertNil(models.value(forHTTPHeaderField: "X-No-User-Id"))
    }

    func testGlobalPollRejectsRedirectsMalformedCodesAndWrongStage() throws {
        for code in [11217, 12151] {
            for status in [200, 201, 400] {
                XCTAssertTrue(WorkBuddyGlobalAPI.Reply(status: status, json: ["code": code]).pending(code))
            }
            for status in [199, 300, 307, 399, 429, 500] {
                XCTAssertFalse(WorkBuddyGlobalAPI.Reply(status: status, json: ["code": code]).pending(code))
            }
            XCTAssertFalse(WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": code]).pending(code == 11217 ? 12151 : 11217))
            for bad in [true, false, "\(code)", NSNull(), Double(code) + 0.5] as [Any] {
                let reply = WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": bad])
                XCTAssertNil(reply.code)
                XCTAssertFalse(reply.pending(code))
                XCTAssertThrowsError(try reply.payload())
            }
        }
        XCTAssertNil(WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": 0.5]).code)
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": 0.5, "data": [:]]).payload())
    }

    func testGlobalLoginStagesIdentifyParserFailureWithoutResponseContents() throws {
        func expectInvalid<T>(_ reply: WorkBuddyGlobalAPI.Reply, stage: WorkBuddyGlobalAPI.LoginStage,
                              parse: ([String: Any]) throws -> T) {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.parseLoginReply(reply, stage: stage, parse: parse)) { error in
                guard case WorkBuddyGlobalError.invalidLoginResponse(let value) = error else {
                    return XCTFail("Expected only a local login-stage error")
                }
                XCTAssertEqual(value.rawValue, stage.rawValue)
                XCTAssertTrue(error.localizedDescription.contains(stage.rawValue))
                for secret in ["fixture-sensitive-body", "fixture-access", "fixture-user", "fixture-state"] {
                    XCTAssertFalse(error.localizedDescription.contains(secret))
                }
            }
        }
        expectInvalid(.init(status: 200, json: ["code": 0, "data": "fixture-sensitive-body"]),
                      stage: .begin, parse: WorkBuddyGlobalAPI.handoff)
        expectInvalid(.init(status: 200, json: ["code": 0, "data": ["accessToken": false, "state": "fixture-state"]]),
                      stage: .token) { try WorkBuddyGlobalGrant.parse($0) }
        expectInvalid(.init(status: 200, json: ["code": 0, "data": ["uid": true, "type": "personal", "accessToken": "fixture-access"]]),
                      stage: .account) { try WorkBuddyGlobalAccount.parse($0) }
        let account = try WorkBuddyGlobalAPI.parseLoginReply(.init(status: 200,
            json: ["code": 0, "data": ["uid": "fixture-user", "type": "personal"]]), stage: .account) {
                try WorkBuddyGlobalAccount.parse($0)
        }
        XCTAssertEqual(account.uid, "fixture-user")
    }

    func testGlobalLoginStagePreservesRejectionCancellationAndTrustFailures() throws {
        for status in [401, 403, 429, 500] {
            let reply = WorkBuddyGlobalAPI.Reply(status: status, json: ["code": 1001, "msg": "fixture-sensitive-body"])
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.parseLoginReply(reply, stage: .account) {
                try WorkBuddyGlobalAccount.parse($0)
            }) { error in
                guard case WorkBuddyGlobalError.response(let actualStatus, let code) = error else {
                    return XCTFail("HTTP rejection must not become a parser error")
                }
                XCTAssertEqual(actualStatus, status)
                XCTAssertEqual(code, 1001)
                XCTAssertFalse(error.localizedDescription.contains("fixture-sensitive-body"))
            }
        }
        let success = WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": 0, "data": [:]])
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.parseLoginReply(success, stage: .account) { _ -> String in
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.parseLoginReply(success, stage: .begin) {
            try WorkBuddyGlobalAPI.handoff($0)
        }) { error in
            guard case WorkBuddyGlobalError.untrustedEndpoint = error else {
                return XCTFail("Untrusted handoff must remain rejected")
            }
        }
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.parseLoginReply(.init(status: 200,
            json: ["code": 0, "data": ["uid": "fixture-user", "type": "personal", "pluginEnabled": false]]),
            stage: .account) { try WorkBuddyGlobalAccount.parse($0) }) { error in
                guard case WorkBuddyGlobalError.pluginDisabled = error else {
                    return XCTFail("Plugin eligibility failure must not become a parser error")
                }
        }
    }

    func testCheckInRejectsMissingAndNonBooleanFlagsWithoutInventingEligibility() throws {
        let invalid: [[String: Any]] = [[:], ["code": 0], ["code": 0, "data": [:]],
            ["code": 1, "data": ["active": true, "today_checked_in": false]],
            ["code": false, "data": ["active": true, "today_checked_in": false]],
            ["code": 0, "data": ["active": NSNull()]],
            ["code": 0, "data": ["active": "false"]],
            ["code": 0, "data": ["active": 0]],
            ["code": 0, "data": ["active": true]],
            ["code": 0, "data": ["active": true, "today_checked_in": NSNull()]],
            ["code": 0, "data": ["active": true, "today_checked_in": "false"]],
            ["code": 0, "data": ["active": true, "today_checked_in": 0]]]
        for value in invalid { XCTAssertThrowsError(try WorkBuddyCheckInStatus.parse(value)) }
        let inactive = try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": false]])
        for enabled in [false, true] {
            let presentation = WorkBuddyCheckInPresentation(status: inactive, isBusy: false,
                isEnabled: enabled, error: nil)
            XCTAssertEqual(presentation.state, .inactive)
            XCTAssertFalse(presentation.canClaim)
            XCTAssertTrue(presentation.canRefresh)
            XCTAssertNotEqual(presentation.message, WorkBuddyCheckInPresentation(status: nil,
                isBusy: false, isEnabled: enabled, error: nil).message)
        }
    }

    func testCheckInActiveFlagRemainsAuthoritativeForClaimEligibility() throws {
        let balance = try WorkBuddyCredits.parse(["code": 0, "data": [
            "SubscriptionPackageCode": "fixture-plan",
            "Packages": [["PackageCode": "fixture-plan", "CycleTotalCapacity": 100,
                          "CycleUsedCapacity": 10, "CycleRemainCapacity": 90]],
        ]])
        XCTAssertEqual(balance.total.remaining, Decimal(90))
        for active in [false, true] {
            let response: [String: Any] = ["code": 0, "data": ["active": active, "today_checked_in": false]]
            let status = try WorkBuddyCheckInStatus.parse(response)
            let view = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: true, error: nil)
            XCTAssertEqual(view.canClaim, active)
            XCTAssertTrue(view.canRefresh)
            let failedClaim = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: true,
                error: WorkBuddyDataError.checkInFailed.localizedDescription)
            XCTAssertFalse(failedClaim.canClaim)
        }
        let unavailable = try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": false]])
        XCTAssertFalse(WorkBuddyCheckInPresentation(status: unavailable, isBusy: false,
            isEnabled: true, error: nil).canClaim)
        XCTAssertThrowsError(try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": 1]]))
    }

    func testDomesticRouteUnsupportedDetectionRejectsBusinessAndMalformedReplies() throws {
        for status in [404, 405] {
            let empty = try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data())
            XCTAssertTrue(empty.bodyIsEmpty)
            XCTAssertFalse(empty.bodyIsJSONObject)
            XCTAssertTrue(empty.isUnsupportedRoute)

            let zeroCode = try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data("{\"code\":0}".utf8))
            XCTAssertFalse(zeroCode.bodyIsEmpty)
            XCTAssertTrue(zeroCode.bodyIsJSONObject)
            XCTAssertTrue(zeroCode.isUnsupportedRoute)
            for raw in ["<html>missing</html>", "[]", "123", "{truncated", "{}", "null",
                        "{\"code\":1001}", "{\"code\":true}",
                        "{\"code\":0,\"data\":{\"active\":false}}"] {
                let reply = try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data(raw.utf8))
                XCTAssertFalse(reply.bodyIsEmpty)
                XCTAssertFalse(reply.isUnsupportedRoute, raw)
            }
        }
        for status in [200, 401, 403, 429, 500] {
            let response = try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data("{\"code\":0}".utf8))
            XCTAssertFalse(response.isUnsupportedRoute)
        }
        for raw in ["", "<html>bad</html>", "[]", "123", "{truncated", "{}", "null"] {
            XCTAssertThrowsError(try WorkBuddyAPI.Reply.decodeReply(http: 200, body: Data(raw.utf8)))
        }
        let success = try WorkBuddyAPI.Reply.decodeReply(http: 200,
            body: Data("{\"code\":0,\"data\":{\"active\":true,\"today_checked_in\":false}}".utf8))
        XCTAssertTrue(try WorkBuddyCheckInStatus.parse(success.success()).active)
    }

    @MainActor
    func testCheckInReaderFallsBackOnlyOnUnsupportedStatusRoutes() async throws {
        for unsupportedStatus in [404, 405] {
            var paths: [String] = []
            let reading = try await WorkBuddyCheckInReader.read { route in
                paths.append(route.path)
                if route.path == "/v2/billing/meter/checkin-activity-status" {
                    return .init(http: unsupportedStatus, json: [:], bodyIsEmpty: true, bodyIsJSONObject: false)
                }
                return .init(http: 200, json: ["code": 0, "data": ["active": false]])
            }
            XCTAssertEqual(paths, ["/v2/billing/meter/checkin-activity-status", "/v2/billing/meter/checkin-status"])
            XCTAssertEqual(reading.source, .legacy)
            XCTAssertFalse(reading.status.active)
            XCTAssertFalse(WorkBuddyCheckInPresentation(status: reading.status, isBusy: false,
                isEnabled: true, error: nil).canClaim)
        }

        // Cover both permitted raw unsupported bodies through the real decoder,
        // then retain legacy after it reports eligibility. No claim is executed.
        for unsupportedStatus in [404, 405] {
            for raw in ["", "{\"code\":0}"] {
                var legacyChainPaths: [String] = []
                let eligible = try await WorkBuddyCheckInReader.read { route in
                    legacyChainPaths.append(route.path)
                    if legacyChainPaths.count == 1 {
                        return try WorkBuddyAPI.Reply.decodeReply(http: unsupportedStatus, body: Data(raw.utf8))
                    }
                    return .init(http: 200, json: ["code": 0, "data": [
                        "active": true, "today_checked_in": false]])
                }
                XCTAssertEqual(eligible.source, .legacy)
                XCTAssertTrue(eligible.status.active)
                XCTAssertFalse(eligible.status.checkedIn)
                XCTAssertTrue(WorkBuddyCheckInPresentation(status: eligible.status, isBusy: false,
                    isEnabled: true, error: nil).canClaim)
                let confirmed = try await WorkBuddyCheckInReader.read(source: eligible.source) { route in
                    legacyChainPaths.append(route.path)
                    return .init(http: 200, json: ["code": 0, "data": [
                        "active": true, "today_checked_in": true, "today_credit": 25]])
                }
                XCTAssertEqual(confirmed.source, .legacy)
                XCTAssertTrue(confirmed.status.checkedIn)
                XCTAssertFalse(WorkBuddyCheckInPresentation(status: confirmed.status, isBusy: false,
                    isEnabled: true, error: nil).canClaim)
                XCTAssertEqual(legacyChainPaths, ["/v2/billing/meter/checkin-activity-status",
                    "/v2/billing/meter/checkin-status", "/v2/billing/meter/checkin-status"])
            }
        }

        let terminalReplies: [(WorkBuddyAPI.Reply, Bool?)] = [
            (.init(http: 200, json: ["code": 0, "data": ["active": false]]), false),
            (.init(http: 200, json: ["code": 0, "data": ["active": true, "today_checked_in": false]]), true),
            (.init(http: 403, json: ["code": 1001]), nil),
            (.init(http: 429, json: ["code": 0]), nil),
            (.init(http: 200, json: ["code": 0, "data": ["active": "false"]]), nil),
            (.init(http: 200, json: ["code": 7, "data": ["active": true, "today_checked_in": false]]), nil),
        ]
        for (reply, expectedActive) in terminalReplies {
            var paths: [String] = []
            var didThrow = false
            do {
                let reading = try await WorkBuddyCheckInReader.read { route in
                    paths.append(route.path)
                    return reply
                }
                XCTAssertEqual(reading.source, .activity)
                if let expectedActive {
                    XCTAssertEqual(reading.status.active, expectedActive)
                } else {
                    XCTFail("Expected an HTTP, business, or status-format rejection")
                }
            } catch {
                didThrow = true
                if expectedActive != nil { XCTFail("Valid status unexpectedly threw: \(error)") }
                XCTAssertFalse(error is CancellationError)
            }
            XCTAssertEqual(didThrow, expectedActive == nil)
            XCTAssertEqual(paths, ["/v2/billing/meter/checkin-activity-status"],
                           "Never retry another endpoint after a valid inactive status or denial")
        }

        // Exercise the same decoder used by the real transport, then the reader.
        // A permissive alternate is a trap: malformed/rejected primary replies
        // must throw without ever reaching it.
        for status in [404, 405] {
            for raw in ["<html>missing</html>", "[]", "{truncated", "{}",
                        "{\"code\":1001}", "{\"code\":0,\"data\":{\"active\":false}}"] {
                var paths: [String] = []
                do {
                    _ = try await WorkBuddyCheckInReader.read { route in
                        paths.append(route.path)
                        if paths.count == 1 {
                            return try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data(raw.utf8))
                        }
                        return .init(http: 200, json: ["code": 0,
                            "data": ["active": true, "today_checked_in": false]])
                    }
                    XCTFail("Malformed or rejected primary body must not cause a fallback: \(raw)")
                } catch {
                    guard case WorkBuddyError.http(let actualStatus) = error else {
                        XCTFail("Expected the original HTTP failure")
                        continue
                    }
                    XCTAssertEqual(actualStatus, status)
                }
                XCTAssertEqual(paths, ["/v2/billing/meter/checkin-activity-status"])
            }
        }

        var networkPaths: [String] = []
        do {
            _ = try await WorkBuddyCheckInReader.read { route in
                networkPaths.append(route.path)
                throw URLError(.notConnectedToInternet)
            }
            XCTFail("Network failure must not select a second check-in endpoint")
        } catch is URLError {}
        XCTAssertEqual(networkPaths, ["/v2/billing/meter/checkin-activity-status"])

        var pinnedPaths: [String] = []
        let pinned = try await WorkBuddyCheckInReader.read(source: .legacy) { route in
            pinnedPaths.append(route.path)
            return .init(http: 200, json: ["code": 0, "data": ["active": false]])
        }
        XCTAssertEqual(pinnedPaths, ["/v2/billing/meter/checkin-status"])
        XCTAssertEqual(pinned.source, .legacy)

        // A post-claim verification is pinned to its initial source: even an
        // unsupported response must not change routes and invent confirmation.
        for source in [WorkBuddyCheckInReader.Source.legacy, .activity] {
            for status in [404, 405] {
                var paths: [String] = []
                do {
                    _ = try await WorkBuddyCheckInReader.read(source: source) { route in
                        paths.append(route.path)
                        return try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data())
                    }
                    XCTFail("Pinned verification must fail instead of switching sources")
                } catch {
                    guard case WorkBuddyError.http(let actualStatus) = error else {
                        XCTFail("Expected pinned HTTP failure")
                        continue
                    }
                    XCTAssertEqual(actualStatus, status)
                }
                XCTAssertEqual(paths, [source.route.path])
            }
        }

        var cancelledPaths: [String] = []
        let cancelledRead = Task { @MainActor in
            try await WorkBuddyCheckInReader.read { route in
                cancelledPaths.append(route.path)
                withUnsafeCurrentTask { $0?.cancel() }
                return try WorkBuddyAPI.Reply.decodeReply(http: 404, body: Data())
            }
        }
        do {
            _ = try await cancelledRead.value
            XCTFail("Cancellation between primary and fallback must stop the read")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(cancelledPaths, ["/v2/billing/meter/checkin-activity-status"])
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

    func testGlobalCatalogParsesOfficialEnvelopeAndExplicitCLIAllowlist() throws {
        let response = WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": 0, "data": [
            "agents": [["name": "cli", "models": ["craft-b", "chat-a", "craft-b", "missing"]]],
            "models": [
                ["id": "chat-a", "name": "Chat A", "tags": ["chat"], "supportsImages": true],
                ["id": "craft-a", "name": "Craft A", "tags": ["craft"]],
                ["id": "craft-b", "name": "Craft B", "tags": ["craft"], "supportsReasoning": true],
                ["id": "disabled", "tags": ["chat"], "disabled": true],
                ["id": "unlisted", "tags": ["chat"]],
            ] as [[String: Any]],
        ]])
        let models = try WorkBuddyModelsAPI.parseGlobalCatalog(response)
        XCTAssertEqual(models.map(\.id), ["craft-b", "chat-a"])
        XCTAssertEqual(models.map(\.displayName), ["Craft B", "Chat A"])
        XCTAssertTrue(models[0].supportsReasoning == true)
        XCTAssertTrue(models[1].modalityOverride?.contains(.imageInput) == true)
        for value in [
            ["code": 0, "data": ["models": [["id": "x"]]]],
            ["code": 0, "data": ["agents": [["name": "cli", "models": ["x"]]], "models": [["id": "x"]]]],
        ] as [[String: Any]] {
            let parsed = try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 200, json: value))
            XCTAssertEqual(parsed.map(\.id), ["x"])
        }
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 200,
            json: ["code": 0, "data": [["id": "x"]]]))) { error in
                XCTAssertEqual(error as? WorkBuddyModelsAPI.GlobalCatalogError, .malformed)
        }
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 200,
            json: ["code": 0, "data": ["agents": "bad", "models": [["id": "x"]]]])))
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 200,
            json: ["code": 0, "data": ["agents": [["name": "cli", "models": "bad"]], "models": [["id": "x"]]]])))
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 200,
            json: ["code": 0, "data": ["agents": [["name": "cli", "models": ["absent"]]], "models": [["id": "x"]]]]))) { error in
                XCTAssertEqual(error as? WorkBuddyModelsAPI.GlobalCatalogError, .noUsableModels)
        }
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 503, json: ["code": 0])))
    }

    func testGlobalPersonalCLIConfigUsesExactRouteAndDedicatedIdentity() throws {
        let account = try WorkBuddyGlobalAccount.parse(["uid": "fixture-user", "type": "personal"])
        let route = try WorkBuddyModelsAPI.globalCatalogRoute(for: account)
        let request = try WorkBuddyGlobalAPI.makeRequest(route, accessToken: "fixture-access",
            extraHeaders: ["X-User-Id": "fixture-user", "X-Request-ID": "fixture-request"])
        XCTAssertEqual(request.url?.absoluteString, "https://www.workbuddy.ai/v3/config")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.url?.query)
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"),
                       "WorkBuddy/5.11.3 WorkBuddy AI/5.11.3 CLI/2.63.2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Product"), "SaaS")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Domain"), "www.workbuddy.ai")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User-Id"), "fixture-user")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Request-ID"), "fixture-request")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Refresh-Token"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Enterprise-Id"))
    }

    func testGlobalCLIIdentityCannotLeakIntoOtherRoutesOrBeOverridden() throws {
        let routes: [WorkBuddyGlobalAPI.Route] = [.begin, .token("fixture-state"),
            .loginAccount("fixture-state"), .accounts, .refresh, .models(nil), .models("fixture-team")]
        for route in routes {
            let request = try WorkBuddyGlobalAPI.makeRequest(route)
            XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Product"))
        }
        for name in ["User-Agent", "user-agent", "X-Product", "X-PRODUCT", "Authorization", "X-Domain"] {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.cliConfig,
                accessToken: "fixture-access", extraHeaders: [name: "fixture-override"]), name)
        }
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.cliConfig, refreshToken: "fixture-refresh"))
        XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.cliConfig,
            extraHeaders: ["X-Request-ID": "bad\r\nheader"]))
    }

    func testGlobalEnterpriseCatalogRemainsSeparateFromPersonalCLI() throws {
        for type in ["exclusive", "ultimate"] {
            let account = try WorkBuddyGlobalAccount.parse(["uid": "fixture-user", "type": type,
                "enterpriseId": "fixture-team"])
            let route = try WorkBuddyModelsAPI.globalCatalogRoute(for: account)
            let request = try WorkBuddyGlobalAPI.makeRequest(route, accessToken: "fixture-access")
            XCTAssertEqual(request.url?.absoluteString,
                           "https://www.workbuddy.ai/console/enterprises/fixture-team/models")
            XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Product"))
        }
        let badAccounts: [WorkBuddyGlobalAccount] = [
            .init(uid: "fixture-user", nickname: nil, type: "personal", enterpriseID: "fixture-team"),
            .init(uid: "fixture-user", nickname: nil, type: "exclusive", enterpriseID: nil),
            .init(uid: "fixture-user", nickname: nil, type: "unknown", enterpriseID: nil),
        ]
        for account in badAccounts {
            XCTAssertThrowsError(try WorkBuddyModelsAPI.globalCatalogRoute(for: account))
        }
        for bad in ["%2e%2e", "a%2fb", "../personal", "a\\b", String(repeating: "a", count: 257)] {
            XCTAssertThrowsError(try WorkBuddyGlobalAPI.makeRequest(.models(bad)))
        }
    }

    func testGlobalCLIConfigRequiresExplicitNonemptyAllowlist() throws {
        let row: [[String: Any]] = [["id": "unlisted", "tags": ["chat"]]]
        let malformed: [[String: Any]] = [
            ["models": row], ["models": row, "agents": NSNull()],
            ["models": row, "agents": "bad"], ["models": row, "agents": []],
            ["models": row, "agents": [["name": "default", "models": ["unlisted"]]]],
            ["models": row, "agents": [["name": "cli"]]],
            ["models": row, "agents": [["name": "cli", "models": NSNull()]]],
            ["models": row, "agents": [["name": "cli", "models": "unlisted"]]],
            ["models": row, "agents": [["name": "cli", "models": ["unlisted", 7]]]],
            ["models": row, "agents": [["name": "cli", "models": ["../escape"]]]],
            ["models": row, "agents": [["name": "cli", "models": ["unlisted"]],
                                       ["name": "cli", "models": ["unlisted"]]]],
        ]
        for data in malformed {
            XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(
                .init(status: 200, json: ["code": 0, "data": data]))) {
                XCTAssertEqual($0 as? WorkBuddyModelsAPI.GlobalCatalogError, .malformed)
            }
        }
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(.init(status: 200,
            json: ["code": 0, "data": ["models": row, "agents": [["name": "cli", "models": []]]]]))) {
            XCTAssertEqual($0 as? WorkBuddyModelsAPI.GlobalCatalogError, .noUsableModels)
        }
        // Preserve the enterprise web parser's existing missing-agents compatibility.
        XCTAssertEqual(try WorkBuddyModelsAPI.parseGlobalCatalog(.init(status: 200,
            json: ["code": 0, "data": ["models": row]])).map(\.id), ["unlisted"])
    }

    func testGlobalCLIConfigPreservesOrderFirstOwnershipAndCapabilities() throws {
        let response = WorkBuddyGlobalAPI.Reply(status: 200, json: ["code": 0, "data": [
            "agents": [["name": "cli", "models": ["craft-b", "chat-a", "craft-b", "disabled", "missing"]]],
            "models": [
                ["id": "chat-a", "name": "First", "tags": ["chat"], "supportsImages": true,
                 "disabledMultimodal": true],
                ["id": "chat-a", "name": "Duplicate", "supportsImages": true],
                ["id": "craft-b", "tags": ["craft"], "supportsReasoning": true],
                ["id": "disabled", "disabled": true],
                ["id": "disabled", "disabled": false],
                ["id": "unlisted", "tags": ["chat"]],
            ] as [[String: Any]],
        ]])
        let models = try WorkBuddyModelsAPI.parseGlobalCLIConfig(response)
        XCTAssertEqual(models.map(\.id), ["craft-b", "chat-a"])
        XCTAssertEqual(models[1].displayName, "First")
        XCTAssertTrue(models[0].supportsReasoning == true)
        XCTAssertEqual(models[1].modalityOverride, .textOnly)
        XCTAssertNil(models[1].supportsReasoning)
        XCTAssertNil(models[0].contextWindow)
        XCTAssertNil(models[0].maxOutputTokens)
    }

    func testGlobalCLIConfigRejectsHTTPBusinessAndMalformedFailures() throws {
        for status in [301, 401, 403, 404, 405, 429, 500, 503] {
            let reply = WorkBuddyGlobalAPI.Reply(status: status, json: ["code": 0,
                "msg": "fixture-sensitive-body", "data": ["models": [["id": "x"]],
                "agents": [["name": "cli", "models": ["x"]]]]])
            XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(reply)) { error in
                guard case WorkBuddyGlobalError.response(let actual, let code) = error else {
                    return XCTFail("HTTP failure must not return static or alternate catalog models")
                }
                XCTAssertEqual(actual, status)
                XCTAssertEqual(code, 0)
            }
        }
        for code in [true, "0", 0.5, 1001] as [Any] {
            XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(.init(status: 200,
                json: ["code": code, "data": ["models": [["id": "x"]],
                    "agents": [["name": "cli", "models": ["x"]]]]])))
        }
        for data in [NSNull(), [], "<html>fixture-body</html>", ["models": "bad", "agents": []]] as [Any] {
            XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(
                .init(status: 200, json: ["code": 0, "data": data])))
        }
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(.init(status: 200, json: [:])))
        XCTAssertThrowsError(try WorkBuddyModelsAPI.parseGlobalCLIConfig(.init(status: 200,
            json: ["code": 0, "data": ["models": [["id": "outside"]],
                "agents": [["name": "cli", "models": ["missing"]]]]]))) {
            XCTAssertEqual($0 as? WorkBuddyModelsAPI.GlobalCatalogError, .noUsableModels)
        }
    }

    func testGlobalRequestStagesKeepOnlySafeStatusAndCode() throws {
        for stage in WorkBuddyGlobalAPI.RequestStage.allCases {
            for status in [401, 403, 429, 500, 503] {
                let reply = WorkBuddyGlobalAPI.Reply(status: status,
                    json: ["code": 1001, "msg": "fixture-sensitive-body", "token": "fixture-access",
                           "state": "fixture-state", "uid": "fixture-user"])
                do {
                    _ = try reply.dataValue()
                    XCTFail("Fixture must reject before mapping")
                } catch {
                    let mapped = WorkBuddyGlobalAPI.requestError(error, stage: stage)
                    guard case WorkBuddyGlobalError.requestFailed(let actualStage, let actualStatus, let code) = mapped else {
                        return XCTFail("Expected safe request-stage error")
                    }
                    XCTAssertEqual(actualStage, stage)
                    XCTAssertEqual(actualStatus, status)
                    XCTAssertEqual(code, 1001)
                    XCTAssertTrue(mapped.localizedDescription.contains(stage.rawValue))
                    XCTAssertTrue(mapped.localizedDescription.contains(String(status)))
                    for secret in ["fixture-sensitive-body", "fixture-access", "fixture-state", "fixture-user"] {
                        XCTAssertFalse(mapped.localizedDescription.contains(secret))
                        XCTAssertFalse(String(reflecting: mapped).contains(secret))
                    }
                }
            }
            let network = WorkBuddyGlobalAPI.requestError(WorkBuddyGlobalError.network, stage: stage)
            guard case WorkBuddyGlobalError.requestFailed(let actualStage, nil, nil) = network else {
                return XCTFail("Network failure needs a stage but no invented HTTP status")
            }
            XCTAssertEqual(actualStage, stage)
            let invalid = WorkBuddyGlobalAPI.requestError(WorkBuddyGlobalError.invalidResponse, stage: stage)
            guard case WorkBuddyGlobalError.requestInvalid(let invalidStage) = invalid else {
                return XCTFail("Malformed replies must retain their request stage")
            }
            XCTAssertEqual(invalidStage, stage)
        }
    }

    func testGlobalRequestStageMappingPreservesCancellationAndSecurityErrors() {
        let cancellation = WorkBuddyGlobalAPI.requestError(CancellationError(), stage: .modelCatalog)
        XCTAssertTrue(cancellation is CancellationError)
        let urlCancellation = WorkBuddyGlobalAPI.requestError(URLError(.cancelled), stage: .modelCatalog)
        XCTAssertEqual((urlCancellation as? URLError)?.code, .cancelled)
        let controls: [WorkBuddyGlobalError] = [.signInRequired, .untrustedEndpoint, .accountChanged,
            .storage, .pluginDisabled, .timedOut, .invalidLoginResponse(.account)]
        for error in controls {
            XCTAssertEqual(String(reflecting: WorkBuddyGlobalAPI.requestError(error, stage: .modelCatalog)),
                           String(reflecting: error))
        }
        for error in [WorkBuddyModelsAPI.GlobalCatalogError.malformed, .noUsableModels] {
            XCTAssertEqual(WorkBuddyGlobalAPI.requestError(error, stage: .modelCatalog)
                as? WorkBuddyModelsAPI.GlobalCatalogError, error)
        }
    }

    func testGlobalRefreshAndAccountFailuresCannotBecomeCatalogFailures() {
        for stage in [WorkBuddyGlobalAPI.RequestStage.tokenRefresh, .accountsSnapshot] {
            for original in [WorkBuddyGlobalError.requestFailed(stage: stage, status: 500, code: nil),
                             .requestInvalid(stage)] {
                let result = WorkBuddyGlobalAPI.requestError(original, stage: .modelCatalog)
                XCTAssertEqual(String(reflecting: result), String(reflecting: original))
                XCTAssertTrue(result.localizedDescription.contains(stage.rawValue))
                XCTAssertFalse(result.localizedDescription.contains("model_catalog"))
            }
        }
    }

    func testGlobalChatWireDefaultsAndPrefixExceptions() throws {
        func json(_ body: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        }
        // This is the CLI fallback only: the catalog does not retain caps.maxTokensField.
        let rows: [(String, Bool)] = [
            ("deepseek-v4.1-flash", false), ("glm-5.4", false), ("glm-5.4-other", false),
            ("kimi-k3", false), ("claude-sonnet-4.5", false), ("gpt-4o", false),
            ("o2", false), ("o5", false), ("gpt-4.0", false),
            ("O1", false), ("O3", false), ("O4", false), ("GPT-4.1", false), ("GPT-5", false),
            ("fixture-o1", false), ("fixture-gpt-5", false),
            ("o1", true), ("o1-mini", true), ("o3", true), ("o3-pro", true),
            ("o4", true), ("o4-mini", true), ("gpt-4.1", true), ("gpt-4.1-mini", true),
            ("gpt-5", true), ("gpt-5.1-codex", true),
        ]
        let tools: [[String: Any]] = [["type": "function", "function": ["name": "fixture_tool"]]]
        for (model, completion) in rows {
            let source = completion ? "max_tokens" : "max_completion_tokens"
            let target = completion ? "max_completion_tokens" : "max_tokens"
            let body: [String: Any] = ["model": model, source: 128, "stream": true,
                "messages": [["role": "user", "content": "fixture-prompt"]], "tools": tools,
                "stream_options": ["include_usage": true], "temperature": 0.25, "top_p": 0.8,
                "reasoning_effort": "high", "response_format": ["type": "json_object"],
                "metadata": ["max_tokens": "nested-unchanged"], "stop": ["fixture-stop"]]
            let initial = try json(body)
            var expected = body
            expected.removeValue(forKey: source)
            expected[target] = 128
            let wire = WorkBuddyGlobalAPI.chatCompletionBody(body)
            XCTAssertEqual(try json(wire), try json(expected), model)
            XCTAssertEqual(try json(body), initial, "input must remain unchanged")
            XCTAssertEqual(try json(WorkBuddyGlobalAPI.chatCompletionBody(wire)), try json(expected),
                           "normalization must be idempotent for " + model)
        }
    }

    func testGlobalChatWirePreservesExplicitLimitAndMissingLimit() throws {
        func json(_ body: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        }
        let rows: [(String, Bool)] = [("glm-5.4", false), ("unlisted-model", false),
            ("o1", true), ("o3", true), ("o4", true), ("gpt-4.1", true), ("gpt-5", true)]
        for (model, completion) in rows {
            let source = completion ? "max_tokens" : "max_completion_tokens"
            let target = completion ? "max_completion_tokens" : "max_tokens"
            for explicit in [256, 0, NSNull()] as [Any] {
                let both: [String: Any] = ["model": model, source: 128, target: explicit,
                    "temperature": 0.25, "metadata": ["fixture": "unchanged"]]
                var expected = both
                expected.removeValue(forKey: source)
                XCTAssertEqual(try json(WorkBuddyGlobalAPI.chatCompletionBody(both)), try json(expected),
                               "an explicit target, including zero or JSON null, wins for " + model)
            }
            for body in [["model": model], ["model": model, target: 256]] as [[String: Any]] {
                XCTAssertEqual(try json(WorkBuddyGlobalAPI.chatCompletionBody(body)), try json(body),
                               "no non-target field means no change for " + model)
            }
        }
        for model in [nil, "", 42, NSNull()] as [Any?] {
            var body: [String: Any] = ["max_completion_tokens": 128, "max_tokens": 256,
                "messages": [["role": "user", "content": "fixture-prompt"]]]
            if let model { body["model"] = model }
            XCTAssertEqual(try json(WorkBuddyGlobalAPI.chatCompletionBody(body)), try json(body),
                           "missing, empty or non-string model must pass through")
        }
    }

    func testGlobalConversationHeaderAcceptsVisibleASCIIBoundaries() {
        let fallback = "fixture-provider-fallback"
        let visibleASCII = String(bytes: Array(UInt8(0x21)...UInt8(0x7E)), encoding: .utf8)!
        for candidate in ["!", "~", visibleASCII, "fixture-session_123:/+.-=",
                          String(repeating: "a", count: 128)] {
            XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(candidate, fallback: fallback), candidate)
        }
    }

    func testGlobalConversationHeaderRejectsUnsafeCandidates() {
        let fallback = "fixture-provider-fallback"
        let invalid: [String?] = [nil, "", " ", " leading", "trailing ", "two words", "\t", "\n", "\r",
            "session\r\nX-Fixture: injected", "session\0", "session\u{001F}", "session\u{007F}",
            "caf\u{00E9}", "\u{4F1A}\u{8BDD}", "\u{1F680}", String(repeating: "a", count: 129),
            String(repeating: "\u{00E9}", count: 65)]
        for candidate in invalid {
            XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(candidate, fallback: fallback), fallback)
        }
        // Exercise every excluded ASCII control, not only CR/LF injection.
        for byte in Array(UInt8(0)...UInt8(0x20)) + [UInt8(0x7F)] {
            let candidate = "prefix" + String(bytes: [byte], encoding: .utf8)! + "suffix"
            XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(candidate, fallback: fallback), fallback)
        }
    }

    func testGlobalConversationHeaderKeepsFallbackAndObservesSessionPromotion() {
        let fallback = "fixture-provider-one"
        var candidate: String?
        let resolve = { candidate }
        for _ in 0..<3 {
            XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(resolve(), fallback: fallback), fallback)
        }
        XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(nil, fallback: "fixture-provider-two"),
                       "fixture-provider-two", "the helper must not share or regenerate a provider's fallback")
        candidate = "fixture-persisted-session"
        XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(resolve(), fallback: fallback), candidate)
        candidate = "fixture-switched-session"
        XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(resolve(), fallback: fallback), candidate)
        candidate = ""
        XCTAssertEqual(WorkBuddyGlobalAPI.conversationHeaderValue(resolve(), fallback: fallback), fallback)
    }

    func testGlobalChatBadRequestProjectsOnlyBoundedNumericCode() {
        let text = #"{"code":11101,"msg":"fixture-body","token":"fixture-token","uid":"fixture-user","url":"fixture-url"}"#
        let failure = WorkBuddyGlobalAPI.chatBadRequest(Data(text.utf8))
        guard case .requestFailed(let stage, let status, let code) = failure else {
            return XCTFail("Expected a chat-stage error")
        }
        XCTAssertEqual(stage, .chatCompletion)
        XCTAssertEqual(status, 400)
        XCTAssertEqual(code, 11101)
        let shown = failure.localizedDescription
        for field in ["chat_completion", "400", "11101"] { XCTAssertTrue(shown.contains(field)) }
        XCTAssertFalse(shown.contains("fixture-"))
        XCTAssertFalse(String(reflecting: failure).contains("fixture-"))
        for bad in ["", "<html>", "[]", #"{"code":true}"#, #"{"code":11101.5}"#,
                    #"{"code":"11101"}"#, #"{"code":0}"#, #"{"code":-1}"#, #"{"code":100000}"#,
                    #"{"code":1234567890123456789}"#, #"{"error":{"code":11101}}"#, #"{"code":11101"#] {
            guard case .requestFailed(let badStage, let badStatus, let badCode) =
                WorkBuddyGlobalAPI.chatBadRequest(Data(bad.utf8)) else {
                return XCTFail("Malformed input must still report a chat-stage HTTP error")
            }
            XCTAssertEqual(badStage, .chatCompletion)
            XCTAssertEqual(badStatus, 400)
            XCTAssertNil(badCode, bad)
        }
    }

    func testGlobalChatBadRequestRejectsOverflowAndInterruptedStreams() async throws {
        func stream(_ body: Data, ending: Error? = nil) -> AsyncThrowingStream<UInt8, Error> {
            AsyncThrowingStream { continuation in
                for byte in body { continuation.yield(byte) }
                continuation.finish(throwing: ending)
            }
        }
        var exact = Data(#"{"code":11101}"#.utf8)
        let limit = WorkBuddyGlobalAPI.chatErrorBodyLimit
        XCTAssertEqual(limit, 8192)
        exact.append(Data(repeating: 32, count: limit - exact.count))
        var oversized = exact
        oversized.append(32)
        let cases: [(Data, Error?, Int?)] = [(exact, nil, 11101), (oversized, nil, nil),
            (exact, URLError(.networkConnectionLost), nil)]
        for (body, ending, expected) in cases {
            let failure = try await WorkBuddyGlobalAPI.chatBadRequest(reading: stream(body, ending: ending))
            guard case .requestFailed(let stage, let status, let code) = failure else {
                return XCTFail("Expected known HTTP status to survive")
            }
            XCTAssertEqual(stage, .chatCompletion)
            XCTAssertEqual(status, 400)
            XCTAssertEqual(code, expected)
        }
    }

    func testGlobalChatBadRequestPreservesCancellation() async throws {
        for ending in [CancellationError() as Error, URLError(.cancelled) as Error] {
            let stream = AsyncThrowingStream<UInt8, Error> { $0.finish(throwing: ending) }
            do {
                _ = try await WorkBuddyGlobalAPI.chatBadRequest(reading: stream)
                XCTFail("Cancellation cannot become a provider failure")
            } catch {
                if ending is CancellationError {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    XCTAssertEqual((error as? URLError)?.code, .cancelled)
                }
            }
        }
    }

    func testInactiveCheckInNeverBecomesClaimableFromBalanceOrRefresh() throws {
        let status = try WorkBuddyCheckInStatus.parse(["code": 0, "data": ["active": false]])
        let values: [(String?, Bool)] = [(nil, true), ("fixture-credit", true), ("fixture-credit", false), (nil, false)]
        for (error, enabled) in values {
            let view = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: enabled, error: error)
            XCTAssertEqual(view.state, .inactive)
            XCTAssertFalse(view.canClaim)
            XCTAssertTrue(view.canRefresh)
            let refreshed = WorkBuddyCheckInPresentation(status: status, isBusy: false, isEnabled: enabled, error: nil)
            XCTAssertEqual(refreshed.state, .inactive)
            XCTAssertFalse(refreshed.canClaim)
        }
    }

    func testGlobalChatInitialSystemIsAddedOnlyWhenMissing() {
        let originalMessages: [[String: String]] = [
            ["role": "user", "content": "fixture-user"],
            ["role": "assistant", "content": "fixture-assistant"],
        ]
        let body: [String: Any] = ["model": "fixture-model", "messages": originalMessages]
        let prepared = WorkBuddyGlobalAPI.chatCompletionBodyAddingInitialSystem(body)
        let messages = prepared["messages"] as? [[String: Any]]
        XCTAssertEqual(messages?.count, 3)
        XCTAssertEqual(messages?.first?["role"] as? String, "system")
        XCTAssertEqual(messages?.first?["content"] as? String, "You are an AI assistant.")
        XCTAssertEqual(messages?[1]["role"] as? String, "user")
        XCTAssertEqual(messages?[1]["content"] as? String, "fixture-user")
        XCTAssertEqual(messages?[2]["role"] as? String, "assistant")
        XCTAssertEqual(messages?[2]["content"] as? String, "fixture-assistant")

        let existingSystem: [[String: String]] = [
            ["role": "system", "content": "fixture-existing-system"],
            ["role": "user", "content": "fixture-user"],
        ]
        let preserved = WorkBuddyGlobalAPI.chatCompletionBodyAddingInitialSystem(["messages": existingSystem])
        let preservedMessages = preserved["messages"] as? [[String: String]]
        XCTAssertEqual(preservedMessages, existingSystem)
    }

    func testGlobalChatRequestContextSeparatesConversationTurnAndCallIDs() {
        let context = WorkBuddyGlobalChatRequestContext()
        context.beginUserTurn()
        let first = context.headers(conversationID: nil)
        let continuation = context.headers(conversationID: nil)
        XCTAssertEqual(first["X-Conversation-ID"], continuation["X-Conversation-ID"])
        XCTAssertEqual(first["X-Conversation-Request-ID"], continuation["X-Conversation-Request-ID"])
        XCTAssertNotEqual(first["X-Conversation-Message-ID"], continuation["X-Conversation-Message-ID"])

        let promoted = context.headers(conversationID: "persisted-session")
        XCTAssertEqual(promoted["X-Conversation-ID"], "persisted-session")
        XCTAssertEqual(promoted["X-Conversation-Request-ID"], first["X-Conversation-Request-ID"])
        XCTAssertNotEqual(promoted["X-Conversation-Message-ID"], continuation["X-Conversation-Message-ID"])

        context.beginUserTurn()
        let nextTurn = context.headers(conversationID: "persisted-session")
        XCTAssertEqual(nextTurn["X-Conversation-ID"], "persisted-session")
        XCTAssertNotEqual(nextTurn["X-Conversation-Request-ID"], first["X-Conversation-Request-ID"])
        XCTAssertNotEqual(nextTurn["X-Conversation-Message-ID"], promoted["X-Conversation-Message-ID"])
    }
}
