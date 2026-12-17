#!/usr/bin/env python3
"""Portable WorkBuddy source contracts, not Swift compilation or live login."""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
def src(path):
    return (IOS / path).read_text()

def section(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]

def before(text, first, second):
    return first in text and second in text and text.index(first) < text.index(second)

count = 0
def require(condition, label):
    global count
    if not condition:
        raise SystemExit('FAIL: ' + label)
    count += 1
    print('PASS:', label)

wb = {p.stem: p.read_text() for p in (IOS / 'Providers/WorkBuddy').glob('*.swift')}
auth = wb['WorkBuddyOAuthManager']
credits = wb['WorkBuddyCreditStore']
models = wb['WorkBuddyModelsAPI']
pbx = src('Minis.xcodeproj/project.pbxproj')
pbx_sources = section(pbx, 'E51000041 /* Sources */ = {', 'runOnlyForDeploymentPostprocessing')
registrations = re.findall(r'path = "((?:Providers/WorkBuddy/|Views/Providers/WorkBuddy)[^"\n]+\.swift)"; sourceTree = SOURCE_ROOT;', pbx)
require(len(registrations) == 7 and len(set(registrations)) == 7, 'seven distinct WorkBuddy source references')
for path in registrations:
    name = Path(path).name
    require((IOS / path).is_file() and pbx_sources.count(f'{name} in Sources') == 1, f'{name} appears in the Minis compile phase')
strings = json.loads(src('Localizable.xcstrings'))['strings']
for key in ['WorkBuddy Login', 'Daily check-in', 'Automatic check-in', 'WorkBuddy credits', 'Plan credits', 'Extra credits']:
    require(bool(strings[key]['localizations']['zh-Hans']['stringUnit']['value']), f'Chinese translation for {key}')

factory = src('Providers/LLMProviderFactory.swift')
chat = src('Providers/OpenAI/OpenAIProvider.swift')
store = src('Providers/ProviderConfigStore.swift')
backup = src('Agent/Backup/BackupSecrets.swift')
require('case workBuddy' in src('Providers/ProviderTypes.swift') and 'case workBuddyGlobal' in src('Providers/ProviderTypes.swift'), 'workBuddy and workBuddyGlobal types registered')
quota = src('Providers/Quota/QuotaAdapters.swift')
def quota_errors(text):
    errors = []
    kind = section(text, 'enum ProviderKind:', '\n    }')
    cases = re.findall(r'^\s*case ([^\n]+)', kind, re.M)
    names = {name.strip() for line in cases for name in line.split(',')}
    if 'workBuddy' not in names or 'workBuddyGlobal' not in names:
        errors.append('missing WorkBuddy descriptor case')
    detector = section(text, 'static func vendor(for d:', 'static func vendor(forHost')
    guard_line = ('if d.providerKind == .unsupported || d.providerKind == .workBuddy '
                  '|| d.providerKind == .workBuddyGlobal { return .unknown }')
    if guard_line not in detector or not before(detector, guard_line, 'if d.isOpenCodeChannel'):
        errors.append('both WorkBuddy kinds must exit before channel or relay detection')
    return errors
require(not quota_errors(quota), 'real quota descriptor recognizes WorkBuddy before generic host detection')
require(bool(quota_errors(quota.replace('githubCopilot, workBuddy, workBuddyGlobal, customAdapter, unsupported', 'githubCopilot, workBuddyGlobal, customAdapter, unsupported', 1))), 'negative quota fixture rejects the exact #436 missing-enum defect')
require(bool(quota_errors(quota.replace(' || d.providerKind == .workBuddyGlobal {', ' {', 1))), 'negative quota fixture rejects WorkBuddy global relay fallthrough')
require(bool(quota_errors(quota.replace('d.providerKind == .workBuddy || ', '', 1))), 'negative quota fixture rejects WorkBuddy relay fallthrough')
swift_checks = (ROOT/'scripts/ios15/check-workbuddy-swift.py').read_text()
require("['QuotaModels','QuotaRules','QuotaAdapters']" in swift_checks, 'Swift fixture compiles real quota sources, not a duplicate descriptor stub')
require("'WorkBuddyGlobalOAuthManager'" in swift_checks and "WorkBuddyGlobalOAuthManager" in swift_checks, 'Swift runner compiles the real global auth source')
global_auth = wb['WorkBuddyGlobalOAuthManager']
require('kSecAttrAccount as String: "workbuddy-global-session"' in global_auth
        and 'kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly' in global_auth
        and 'kSecAttrSynchronizable as String: false' in global_auth,
        'global Keychain session is separate, device-only and non-synchronizing')
require('completionHandler(nil)' in global_auth and 'httpCookieStorage = nil' in global_auth
        and 'urlCredentialStorage = nil' in global_auth, 'global transport rejects redirects and cookies')
require('origin = "https://www.workbuddy.ai"' in global_auth and 'platform = "workbuddy-ai"' in global_auth
        and 'prefix = "/v2/plugin"' in global_auth, 'global API origin and plugin prefix are fixed')
require('11217' in global_auth and '12151' in global_auth and 'Task.checkCancellation()' in global_auth,
        'global login has bounded cancellable polling with only documented pending codes')
require('let matches = accounts.compactMap { try? WorkBuddyGlobalAccount.parse($0) }' in global_auth
        and '.filter { $0.identityKey == previous.account.identityKey }' in global_auth
        and 'matches.count == 1' in global_auth,
        'global refresh confirms the same account before replacing its session')
require('status == 401 || status == 403' in global_auth,
        'global refresh marks rejected 401/403 credentials for sign-in')
require('instance.providerType == .workBuddyGlobal' in global_auth
        and 'instance.customBaseURL == nil' in global_auth,
        'global chat revalidates provider type, enabled state and absence of custom host')
require('WorkBuddyGlobalTokenStorage' not in backup and 'WorkBuddyGlobalSessionStore' not in backup,
        'backup excludes global WorkBuddy sessions')
require('workbuddy-global-session' not in auth, 'China auth source does not read the global Keychain namespace')
require('KimiDeviceLoginSheet' in src('Views/Providers/AddProviderView.swift') and 'WorkBuddyLoginSheet(instanceId: pendingInstanceId, providerType: .workBuddy)' in src('Views/Providers/AddProviderView.swift') and 'WorkBuddyLoginSheet(instanceId: pendingInstanceId, providerType: .workBuddyGlobal)' in src('Views/Providers/AddProviderView.swift'), 'separate settings entry, existing China login retained, global login separate')
require('kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly' in auth and 'kSecAttrSynchronizable as String: false' in auth, 'local-only Keychain storage')
require('SecItemUpdate' in auth and 'updateOAuthToken' not in auth and 'loadOAuthToken' not in auth, 'atomic and separate credential update')
require('WorkBuddyTokenStorage' not in backup and 'WorkBuddySessionStore' not in backup, 'backup excludes WorkBuddy tokens')
require('completionHandler(nil)' in auth and 'httpCookieStorage = nil' in auth and 'urlCredentialStorage = nil' in auth, 'the shared WorkBuddy transport rejects redirects and cookies')
require('let binding = WorkBuddyOAuthManager.shared.binding' in factory and 'chatHeaders(for: binding)' in factory and 'WorkBuddyAPI.isChatURL(url)' in factory, 'chat uses the bound account and fixed URL')
require(chat.count('try await applyAuthorizedRequestHeaders(to: &request)') == 2 and chat.count('let session = makeChatStreamSession()') == 2, 'only the two real chat builders attach WorkBuddy credentials')
require('request.allHTTPHeaderFields = ["Content-Type": "application/json", "Accept": "text/event-stream"]' in chat and 'WorkBuddyAPI.makeSession(timeout: 600, tag: networkTag)' in chat, 'chat isolates custom headers and redirect behavior')
require(chat.count('in perRequestHeaders?(') == 3, 'existing Copilot per-request hooks remain')
require('instance.providerType == .workBuddy' in store and 'let models = try await WorkBuddyModelsAPI.fetchModels' in store, 'account catalog does not fall back to stale guesses')
require('manager.isCurrent(binding)' in models and 'beforeSend:' in models, 'model response checked against the originating account')
require('11217' in auth and '12151' in auth and 'isPending(pending)' in auth and 'Task.checkCancellation()' in auth, 'only documented pending codes and bounded cancellable polling')
require('WorkBuddyAccount.confirm(bound.uid' in auth and 'latest != expected' in auth and 'refreshes[instanceId]?.id == flightID' in auth, 'same-account compare-before-save and refresh ownership')
require(before(auth, 'expected.pendingGrant = grant', 'let accounts = try await WorkBuddyAPI.reply(.accounts') and 'if let pending = previous.pendingGrant' in auth, 'rotated grant survives failed account confirmation without consuming the stale refresh token')

def claim_errors(text, api):
    errors = []
    if not all(s in text for s in ['instanceEnabled(binding)', 'automaticEnabled(instanceId: binding.instanceID)', 'UIApplication.shared.applicationState == .active', '!SessionLockStore.shared.appIsLocked', 'auth.isCurrent(binding)']):
        errors.append('missing current claim permission condition')
    claim = re.search(r'WorkBuddyAPI\.reply\(\.claim, headers: fresh, beforeSend: \{\s*try requirePermission\(\)', text)
    if not claim or not before(text, 'let fresh = try await auth.authorizedHeaders(for: bound)', claim.group()):
        errors.append('the final permission check must follow async auth')
    if not before(api, 'try beforeSend?()', 'await (routedSession ?? metadataSession).data(for: request)'):
        errors.append('permission check must precede HTTP dispatch')
    if not before(text, 'while let prior = flights[binding.uid]', 'await prior.task.value') or re.search(r'if intent == \.refresh && prior\.binding == binding \{ return \}', text) is None:
        errors.append('claims must wait for a read instead of being dropped')
    if not all(s in text for s in ['willResignActiveNotification', 'cancelClaims(instanceId: instanceId, automaticOnly: true)', 'current.active && !current.checkedIn']):
        errors.append('claim cancellation or status predicate missing')
    return errors
require(not claim_errors(credits, auth), 'claims wait for reads and recheck eligibility just before POST')
for old, new in [('try requirePermission()\n                        self.lastClaim', 'self.lastClaim'),
                 ('await prior.task.value', 'return'), ('&& !SessionLockStore.shared.appIsLocked', ''),
                 ('current.active && !current.checkedIn', 'current.active'),
                 ('UIApplication.willResignActiveNotification', 'UIApplication.didBecomeActiveNotification')]:
    require(old in credits and bool(claim_errors(credits.replace(old, new, 1), auth)), f'negative source fixture rejected: {old.splitlines()[0]}')
require(bool(claim_errors(credits, auth.replace('try beforeSend?()', ''))), 'negative source fixture rejects lost last-hop gate')
require('forgetOptIn: true' in store and 'cancelClaims(instanceId: updated.id)' in store, 'delete/disable immediately invalidate device check-in operations')

login = src('Views/Providers/WorkBuddyLoginSheet.swift')
def cancellation_errors(text):
    errors = []
    cancel = section(text, 'func cancelClaims(', 'func clear(')
    enqueue = section(text, 'private func enqueue(', 'private func run(')
    run = text.split('private func run(', 1)[1]
    if not all(x in cancel for x in ['autoGeneration[instanceId, default: 0] &+= 1', 'claimGeneration[instanceId, default: 0] &+= 1']):
        errors.append('claim waiter cancellation must invalidate its epoch')
    if not all(x in enqueue for x in ['let claimEpoch =', 'let autoEpoch =', 'let foregroundEpoch =',
                                     'claimEpoch == self.claimGeneration[instanceId, default: 0]',
                                     'autoEpoch == self.autoGeneration[instanceId, default: 0]',
                                     'foregroundEpoch == self.foregroundGeneration',
                                     'guard stillPermitted() else { return }']):
        errors.append('queued claims must carry all three cancellation epochs')
    if 'guard stillPermitted() else { throw CancellationError() }' not in run:
        errors.append('beforeSend must check waiter cancellation epochs')
    return errors
require(not cancellation_errors(credits), 'pending claim waiters are invalidated by explicit cancellation and foreground loss')
for old in ['claimGeneration[instanceId, default: 0] &+= 1', 'autoGeneration[instanceId, default: 0] &+= 1',
            'foregroundEpoch == self.foregroundGeneration', 'guard stillPermitted() else { throw CancellationError() }']:
    require(bool(cancellation_errors(credits.replace(old, '', 1))), f'negative cancellation fixture rejects loss of {old}')
require('.onDisappear { store.cancelClaims(instanceId: instance.id) }' in src('Views/Providers/WorkBuddyCreditsSection.swift'), 'leaving credits view cancels pending claims')
def attempt_errors(text):
    errors = []
    start = section(text, 'private func start()', 'private func browserDidClose()')
    close = section(text, 'private func browserDidClose()', 'private func finish(')
    finish = text.split('private func finish(', 1)[1]
    if not before(start, 'let attempt = UUID()', 'loginTask = Task'):
        errors.append('each login gets a distinct attempt')
    if 'guard attemptID == attempt, !finished else { return }\n                running = false' not in start:
        errors.append('old cancellation cannot modify the new login state')
    if not before(close, 'attemptID = nil', 'loginTask?.cancel()') or not before(finish, 'attemptID = nil', 'loginTask?.cancel()'):
        errors.append('close must invalidate the attempt before cancellation')
    return errors
require(not attempt_errors(login), 'late login cancellation cannot overwrite retry state')
for old in ['let attempt = UUID()', 'guard attemptID == attempt, !finished else { return }\n                running = false', 'attemptID = nil']:
    require(bool(attempt_errors(login.replace(old, '', 1))), f'negative login fixture rejects loss of {old.splitlines()[0]}')

# cli-external-link is not account-scoped-external-link. These mutation guards
# bind the real manager call site as well as its route builder; they do not run Swift.
def global_login_errors(text):
    errors = []
    required = [
        ('case loginAccount(String)', 'state-bearing route'),
        ('case .loginAccount: return prefix + "/login/account"', 'official CLI account path'),
        ('case .token(let state), .loginAccount(let state): return [.init(name: "state", value: state)]', 'state query'),
        ('guard identifier(state) != nil else', 'validated state'),
        ('case .begin, .token, .loginAccount: return true', 'account context exclusion'),
        ('extraHeaders.keys.allSatisfy', 'rejected old account headers'),
        ('!["x-user-id", "x-enterprise-id"].contains($0.lowercased())', 'case-independent header rejection'),
        ('Int(exactly: value.doubleValue)', 'integer-only business codes'),
        ('value.doubleValue.isFinite', 'finite business codes'),
        ('((200..<300).contains(status) || (400..<500).contains(status) && status != 429)', 'no redirect or rate-limit polling'),
    ]
    for value, label in required:
        if value not in text: errors.append(label)
    manager = section(text, 'func login(instanceId:', 'private func poll<T>')
    if not all(x in manager for x in ['poll(.token(handoff.state)', 'poll(.loginAccount(handoff.state)',
        'pending: 12151, accessToken: grant.accessToken', 'stage: .token', 'stage: .account',
        'guard stored(instanceId) == previous', 'stage: .begin']):
        errors.append('real login uses fresh grant plus original handoff state and stage')
    poll = section(text, 'private func poll<T>', 'func authorizedHeaders(')
    if not before(poll, 'if response.pending(pending) { continue }', 'parseLoginReply(response, stage: stage, parse: parse)'):
        errors.append('only explicit pending continues before stage-aware parsing')
    request = section(text, 'static func makeRequest(', 'static func reply(')
    if 'if route.excludesAccountContext {' not in request or not all(x in request for x in
        ['"X-No-User-Id"', '"X-No-Enterprise-Id"', '"X-No-Department-Info"', '"X-No-Tenant-Id"']):
        errors.append('login account must not inherit previous account context')
    diagnostic = section(text, 'static func parseLoginReply<T>', 'struct Reply {')
    if not all(x in diagnostic for x in ['catch WorkBuddyGlobalError.invalidResponse',
                                        'throw WorkBuddyGlobalError.invalidLoginResponse(stage)']):
        errors.append('parser errors use safe fixed stage codes')
    if not all(x in text for x in ['case begin = "WBAI-01", token = "WBAI-02", account = "WBAI-03"',
                                  'sign-in response (%@)."), stage.rawValue']):
        errors.append('stage display is fixed local metadata')
    return errors
require(not global_login_errors(global_auth), 'real global login uses the documented state-bound CLI account flow')
for old, new in [
    ('case loginAccount(String)', 'case account'),
    ('case .loginAccount: return prefix + "/login/account"', 'case .loginAccount: return prefix + "/account"'),
    ('case .token(let state), .loginAccount(let state): return', 'case .token(let state): return'),
    ('guard identifier(state) != nil else', 'guard true else'),
    ('case .begin, .token, .loginAccount: return true', 'case .begin, .token: return true'),
    ('!["x-user-id", "x-enterprise-id"].contains($0.lowercased())', 'true'),
    ('poll(.loginAccount(handoff.state)', 'poll(.loginAccount("stale-state")'),
    ('pending: 12151, accessToken: grant.accessToken', 'pending: 12151, accessToken: nil'),
    ('Int(exactly: value.doubleValue)', 'Int(exactly: value.intValue)'),
    ('((200..<300).contains(status) || (400..<500).contains(status) && status != 429)', '(200..<500).contains(status) && status != 429'),
    ('parseLoginReply(response, stage: stage, parse: parse)', 'parse(response.payload())'),
    ('throw WorkBuddyGlobalError.invalidLoginResponse(stage)', 'throw WorkBuddyGlobalError.invalidResponse'),
]:
    require(old in global_auth and bool(global_login_errors(global_auth.replace(old, new, 1))),
            'negative CLI login fixture rejects: ' + old)
regression_methods = ['GlobalLoginAccountCarriesStateAndFreshBearerWithoutAccountContext',
    'GlobalPollRejectsRedirectsMalformedCodesAndWrongStage',
    'GlobalLoginStagesIdentifyParserFailureWithoutResponseContents',
    'GlobalLoginStagePreservesRejectionCancellationAndTrustFailures',
    'CheckInRejectsMissingAndNonBooleanFlagsWithoutInventingEligibility',
    'GlobalModelCatalogRoutesUseOfficialAccountModelsEndpoint',
    'GlobalCatalogParsesOfficialEnvelopeAndExplicitCLIAllowlist',
    'CheckInActiveFlagRemainsAuthoritativeForClaimEligibility',
    'CheckInReaderFallsBackOnlyOnUnsupportedStatusRoutes',
    'DomesticRouteUnsupportedDetectionRejectsBusinessAndMalformedReplies']
fixture_source = src('MinisTests/WorkBuddyTests.swift')
require(all('func test' + name + '(' in fixture_source for name in regression_methods),
        'Swift runner retains login, catalog and check-in regression fixtures')
key = 'WorkBuddy AI returned an invalid sign-in response (%@).'
require(all('%@' in strings[key]['localizations'][locale]['stringUnit']['value'] for locale in ['en', 'zh-Hans']),
        'stage-aware sign-in error has bilingual format placeholders')
zh_inactive = strings['The provider reports that check-in is inactive. No claim will be sent while it is inactive. Refresh later to check again.']['localizations']['zh-Hans']['stringUnit']['value']
require('当前不可签到' in zh_inactive and '暂无法据此确认原因' in zh_inactive and '未启用' not in zh_inactive,
        'inactive translation does not invent a disabled-feature cause')

# The model-picker endpoint and CLI-agent allowlist come from the public
# WorkBuddy web client snapshot; this checks only local source, never the user's
# account response or credentials.
def global_catalog_errors(text, auth_text):
    errors = []
    fetch = section(text, '@MainActor\n    static func fetchGlobalModels', '    enum GlobalCatalogError')
    if not all(x in fetch for x in [
        'manager.binding(instanceId: instanceId)',
        'manager.authorizedAccessToken(for: binding)',
        'globalCatalogRoute(for: account)',
        '"X-User-Id": userID', '"X-Requested-With": "XMLHttpRequest"',
        '"X-Request-ID": UUID().uuidString',
        'manager.isCurrent(binding)', 'parseGlobalCatalog(response)']):
        errors.append('fetch must retain bound identity/token, official scope and strict response parser')
    route = section(auth_text, 'case .models(let enterprise):', '        var method: String')
    if 'return "/console/enterprises/\\(enterprise ?? "personal")/models"' not in route:
        errors.append('personal and enterprise account catalog route')
    request = section(auth_text, 'static func makeRequest(', 'static func reply(')
    if not all(x in request for x in ['case .models(let enterprise)', 'identifier(enterprise) == nil',
                                      '"."', '".."', '"personal"']):
        errors.append('scope components validated and personal alias rejected')
    cli_parser = section(text, '    static func parseGlobalCLIConfig', '    enum GlobalCatalogError')
    if not all(x in cli_parser for x in ['response.dataValue()', '$0["name"] as? String == "cli"']):
        errors.append('CLI config must validate HTTP/business code and use the explicit CLI agent')
    parser = section(text, '    static func parseGlobalCatalog', '    static func parse(_ response:')
    if not all(x in parser for x in ['response.dataValue()', 'catalog["models"] as? [[String: Any]]',
        'catalog["agents"]', '$0["name"] as? String == "cli"',
        'rawIDs as? [String]', 'return try parseGlobalRows(rows, cliIDs: cliIDs)',
        'GlobalCatalogError.malformed']):
        errors.append('one response unwrap, model array and strict optional CLI agent list')
    if 'scopedRows = cliIDs.compactMap { byID.removeValue(forKey: $0) }' not in parser:
        errors.append('explicit CLI allowlist preserves order, drops missing IDs and deduplicates')
    if 'item["tags"]' in parser and 'if cliIDs.isEmpty, let tags' not in parser:
        errors.append('chat-tag fallback must not override an explicit CLI allowlist')
    if 'GlobalCatalogError.noUsableModels' not in parser:
        errors.append('empty usable catalog has a separate diagnostic')
    if 'WorkBuddyGlobalAPI.reply(' not in fetch or 'URLSession.shared' in fetch:
        errors.append('no unbound or generic URL session model request')
    return errors

models_source = wb['WorkBuddyModelsAPI']
require(not global_catalog_errors(models_source, global_auth),
        'global model refresh uses official account catalog and explicit CLI model allowlist')
for old, new in [
    ( 'globalCatalogRoute(for: account)', 'WorkBuddyGlobalAPI.Route.cliConfig'),
    ('manager.authorizedAccessToken(for: binding)', '"fixture-token"'),
    ('response.dataValue()', 'response.payload()'),
    ('catalog["models"] as? [[String: Any]]', 'catalog["agents"] as? [[String: Any]]'),
    ('$0["name"] as? String == "cli"', '$0["name"] as? String == "default"'),
    ('scopedRows = cliIDs.compactMap { byID.removeValue(forKey: $0) }', 'scopedRows = rows'),
    ('if cliIDs.isEmpty, let tags', 'if let tags'),
    ('WorkBuddyGlobalAPI.reply(', 'WorkBuddyAPI.reply('),
]:
    require(old in models_source and bool(global_catalog_errors(models_source.replace(old, new, 1), global_auth)),
            'negative global catalog fixture rejects: ' + old)

catalog_route_tests = fixture_source.split('func testGlobalModelCatalogRoutesUseOfficialAccountModelsEndpoint()', 1)[1].split('func testGlobalChatRequiresExactInternationalHTTPSPath()', 1)[0]
require('https://www.workbuddy.ai/console/enterprises/personal/models' in catalog_route_tests
        and 'https://www.workbuddy.ai/console/enterprises/fixture-enterprise/models' in catalog_route_tests
        and '"../personal"' in catalog_route_tests,
        'global personal and enterprise catalog routes plus scope traversal negatives are tested')
catalog_tests = fixture_source.split('func testGlobalCatalogParsesOfficialEnvelopeAndExplicitCLIAllowlist()', 1)[1].split('func testInactiveCheckInNeverBecomesClaimableFromBalanceOrRefresh()', 1)[0]
require(all(x in catalog_tests for x in ['"craft-b", "chat-a", "craft-b", "missing"',
        'XCTAssertEqual(models.map(\\.id), ["craft-b", "chat-a"])',
        'WorkBuddyModelsAPI.GlobalCatalogError, .malformed',
        'WorkBuddyModelsAPI.GlobalCatalogError, .noUsableModels', 'status: 503']),
        'catalog response shape, CLI order, malformed envelope and failures are covered')

# CN plugin-session billing uses full /v2 paths. Keep the existing trusted
# origin, auth flow and working balance endpoint; inactive never permits a claim.
require('case .checkInStatus: return "/v2/billing/meter/checkin-status"' in auth
        and 'case .checkInActivityStatus: return "/v2/billing/meter/checkin-activity-status"' in auth
        and 'case .claim: return "/v2/billing/meter/daily-checkin"' in auth
        and 'var isUnsupportedRoute: Bool' in auth
        and 'case .begin, .refresh, .credits, .checkInStatus, .checkInActivityStatus, .claim: return true' in auth,
        'domestic status/claim routes and POST verbs remain explicitly bounded')
require('current.active && !current.checkedIn' in credits
        and 'guard active else { return .init(active: false, checkedIn: false, credit: nil) }' in wb['WorkBuddyCredits']
        and 'check-in is inactive. No claim will be sent while it is inactive.' in wb['WorkBuddyCredits'],
        'domestic inactive status is never upgraded into a claim')
require('领取请求' in zh_inactive and '暂无法据此确认原因' in zh_inactive and '未启用' not in zh_inactive,
        'inactive translation states uncertainty without unlocking a claim')
inactive_test = fixture_source.split('func testCheckInActiveFlagRemainsAuthoritativeForClaimEligibility()', 1)[1].split('func testGlobalCatalogPreservesAccountScopedRows()', 1)[0]
require('XCTAssertEqual(view.canClaim, active)' in inactive_test
        and 'WorkBuddyCheckInPresentation(status: unavailable' in inactive_test
        and 'testInactiveCheckInNeverBecomesClaimableFromBalanceOrRefresh' in fixture_source,
        'domestic balance and inactive-state claim gates have regression coverage')
require('.models' not in auth or 'personal/models' in auth,
        'international model route does not fall back to the China provider')

def checkin_reader_errors(model, store, auth_text):
    errors = []
    reader = section(model, 'enum WorkBuddyCheckInReader {', 'struct WorkBuddyCheckInPresentation {')
    reply = section(auth_text, 'struct Reply {', 'private final class NoRedirect')
    reply_guards = [
        'var isUnsupportedRoute: Bool', '(404...405).contains(http)',
        'let bodyIsEmpty: Bool', 'let bodyIsJSONObject: Bool',
        'guard (404...405).contains(http), json["data"] == nil else { return false }',
        'if bodyIsEmpty { return json.isEmpty }',
        'return bodyIsJSONObject && json["code"] != nil && code == 0',
        'static func decodeReply(http: Int, body: Data)',
        'let decoded = try? JSONSerialization.jsonObject(with: body)',
        'let bodyIsJSONObject = decoded is [String: Any]',
        'let bodyIsEmpty = body.isEmpty',
        '(bodyIsEmpty || !bodyIsJSONObject || json.isEmpty)',
        'Reply(http: http, json: json, bodyIsEmpty: bodyIsEmpty,',
        'bodyIsJSONObject: bodyIsJSONObject)',
    ]
    if not all(value in reply for value in reply_guards):
        errors.append('only empty or zero-code/no-data 404/405 responses identify an unsupported route')
    transport = section(auth_text, 'static func reply(_ route:', 'static func authorization(from json:')
    if 'WorkBuddyAPI.Reply.decodeReply(http: http.statusCode, body: data)' not in transport:
        errors.append('network transport must use the tested raw-body decoder')
    reader_guards = [
        'let selected = source ?? .activity',
        'if source == nil && response.isUnsupportedRoute',
        'fetch(Source.legacy.route)',
        'WorkBuddyCheckInStatus.parse(alternate.success())',
        'Reading(status: try WorkBuddyCheckInStatus.parse(response.success()), source: selected)',
        'source: .legacy',
    ]
    if not all(value in reader for value in reader_guards):
        errors.append('v2 activity status is primary; only unsupported routes may use v2 legacy status')
    # This bounded reader has exactly one if branch. Check its COMPLETE condition,
    # not a prefix that would accept an appended `|| response.http == 403`.
    # This is a fail-closed source shape check, not a Swift parser or XCTest.
    reader_code = re.sub(r'//[^\n]*|/\*[\s\S]*?\*/', '', reader)
    conditions = re.findall(r'\bif\s+([^{}]+)\{', reader_code)
    if [re.sub(r'\s+', '', condition) for condition in conditions] != [
            'source==nil&&response.isUnsupportedRoute']:
        errors.append('the sole fallback condition must require unpinned source AND unsupported route')
    store_guards = [
        'WorkBuddyCheckInReader.read(source: source)',
        'let statusSource = reading.source',
        'status(fresh, source: statusSource)',
        'current.active && !current.checkedIn',
        'WorkBuddyAPI.reply(.claim',
    ]
    if not all(value in store for value in store_guards):
        errors.append('refresh/claim remains bound to the selected route and explicit server eligibility')
    if 'case .checkInActivityStatus: return "/v2/billing/meter/checkin-activity-status"' not in auth_text:
        errors.append('verified v2 activity route is missing')
    return errors

require(not checkin_reader_errors(wb['WorkBuddyCredits'], credits, auth),
        'v2 activity status is primary; bounded legacy fallback preserves claim gate')
reader_mutations = [
    ('auth', '(404...405).contains(http)', '(400...500).contains(http)'),
    ('auth', 'json["data"] == nil', 'true'),
    ('auth', 'if bodyIsEmpty { return json.isEmpty }', 'if bodyIsEmpty { return true }'),
    ('auth', 'return bodyIsJSONObject && json["code"] != nil && code == 0', 'return true'),
    ('auth', 'let bodyIsEmpty = body.isEmpty', 'let bodyIsEmpty = json.isEmpty'),
    ('auth', 'let bodyIsJSONObject = decoded is [String: Any]', 'let bodyIsJSONObject = true'),
    ('auth', 'bodyIsJSONObject: bodyIsJSONObject)', 'bodyIsJSONObject: true)'),
    ('auth', 'WorkBuddyAPI.Reply.decodeReply(http: http.statusCode, body: data)',
             'Reply(http: http.statusCode, json: [:])'),
    ('reader', 'let selected = source ?? .activity', 'let selected = source ?? .legacy'),
    ('reader', 'if source == nil && response.isUnsupportedRoute', 'if response.isUnsupportedRoute'),
    ('reader', 'fetch(Source.legacy.route)', 'fetch(Source.activity.route)'),
    ('reader', 'WorkBuddyCheckInStatus.parse(alternate.success())', 'WorkBuddyCheckInStatus.parse([:])'),
    ('store', 'status(fresh, source: statusSource)', 'status(fresh, source: nil)'),
    ('store', 'current.active && !current.checkedIn', 'current.active'),
]
fallback_condition = 'if source == nil && response.isUnsupportedRoute'
for suffix in [' || response.http == 401', ' || response.http == 403',
               ' || response.http == 429', ' || response.http == 500',
               ' || true', '\n            || response.http == 403']:
    reader_mutations.append(('reader', fallback_condition, fallback_condition + suffix))
reader_mutations.extend([
    ('reader', fallback_condition,
     'if response.http == 403 || source == nil && response.isUnsupportedRoute'),
    ('reader', fallback_condition, 'if source == nil || response.isUnsupportedRoute'),
    ('reader', fallback_condition,
     'if response.http == 403 { _ = try await fetch(Source.legacy.route) }\n        ' + fallback_condition),
])
reader_sources = {'auth': auth, 'reader': wb['WorkBuddyCredits'], 'store': credits}
for target_name, old, new in reader_mutations:
    target_text = reader_sources[target_name]
    assert target_text.count(old) == 1, 'Missing or ambiguous reader mutation anchor: ' + old
    mutated = dict(reader_sources)
    mutated[target_name] = target_text.replace(old, new, 1)
    errors = checkin_reader_errors(mutated['reader'], mutated['store'], mutated['auth'])
    require(bool(errors), 'negative status reader fixture rejects: ' + new)
require('func testCheckInReaderFallsBackOnlyOnUnsupportedStatusRoutes()' in fixture_source
        and 'func testCheckInActiveFlagRemainsAuthoritativeForClaimEligibility()' in fixture_source
        and 'func testDomesticRouteUnsupportedDetectionRejectsBusinessAndMalformedReplies()' in fixture_source,
        'domestic fallback, endpoint gating and claim safety XCTest fixtures are present')

# Static fixture guards are supplementary: they do NOT execute XCTest. In
# particular, reject the previously found normal-response source assertion bug.
def reader_fixture_errors(text):
    errors = []
    test = section(text, 'func testCheckInReaderFallsBackOnlyOnUnsupportedStatusRoutes()',
                   'func testGlobalCatalogPreservesAccountScopedRows()')
    fallback = section(test, 'for unsupportedStatus in [404, 405]', 'let terminalReplies:')
    normal = section(test, 'for (reply, expectedActive) in terminalReplies {',
                     '// Exercise the same decoder')
    if 'XCTAssertEqual(reading.source, .legacy)' not in fallback:
        errors.append('unsupported activity route selects the v2 legacy source')
    if 'XCTAssertEqual(reading.source, .activity)' not in normal:
        errors.append('successful primary status retains the v2 activity source')
    if 'WorkBuddyAPI.Reply.decodeReply(http: status, body: Data(raw.utf8))' not in test:
        errors.append('raw malformed responses must be tested through decoder and reader')
    if 'CancellationError' not in test or 'cancelledRead.value' not in test:
        errors.append('cancellation must prevent fallback')
    if 'read(source: source)' not in test or '[source.route.path]' not in test:
        errors.append('both pinned sources must fail without route switching')
    decode_test = section(text, 'func testDomesticRouteUnsupportedDetectionRejectsBusinessAndMalformedReplies()',
                          '@MainActor\n    func testCheckInReaderFallsBackOnlyOnUnsupportedStatusRoutes()')
    if not all(value in decode_test for value in ['throws {', 'decodeReply(http: status, body: Data()',
        '<html>missing</html>', '"[]"', '"{truncated"', 'reply.isUnsupportedRoute']):
        errors.append('raw-body decoder fixtures remain present and throwing')
    return errors

require(not reader_fixture_errors(fixture_source), 'reader fixtures distinguish primary/fallback sources and raw transport failures')
for old, new in [
    ('XCTAssertEqual(reading.source, .activity)\n                if let expectedActive',
     'XCTAssertEqual(reading.source, .legacy)\n                if let expectedActive'),
    ('return try WorkBuddyAPI.Reply.decodeReply(http: status, body: Data(raw.utf8))',
     'return WorkBuddyAPI.Reply(http: status, json: [:])'),
]:
    assert fixture_source.count(old) == 1, 'Missing or ambiguous fixture mutation anchor: ' + old
    require(bool(reader_fixture_errors(fixture_source.replace(old, new, 1))),
            'negative reader XCTest fixture rejects: ' + new)

def cn_v2_request_errors(text):
    errors = []
    expected = {
        'checkInActivityStatus': '/v2/billing/meter/checkin-activity-status',
        'checkInStatus': '/v2/billing/meter/checkin-status',
        'claim': '/v2/billing/meter/daily-checkin',
        'credits': '/billing/meter/get-user-resource-summary',
        'begin': '/v2/plugin/auth/state',
    }
    for name, path in expected.items():
        match = re.search(r'case \.' + name + r': return "([^"\n]+)"', text)
        if not match or match.group(1) != path:
            errors.append('CN route must have exactly its verified full path: ' + name)
    request = section(text, 'static func makeRequest(', 'static func reply(_ route:')
    if 'static let host = "www.workbuddy.cn"' not in text or not all(x in request for x in
        ['url.scheme = "https"', 'url.host = host', 'url.path = route.path',
         'request.httpShouldHandleCookies = false', 'request.httpBody = Data("{}".utf8)']):
        errors.append('CN v2 change must preserve fixed origin, JSON body and cookie isolation')
    if 'case .begin, .refresh, .credits, .checkInStatus, .checkInActivityStatus, .claim: return true' not in text:
        errors.append('status and claim must remain POST')
    return errors

require(not cn_v2_request_errors(auth), 'CN check-in final URLs have one v2 prefix; origin/auth/balance remain unchanged')
for old, new in [
    ('"/v2/billing/meter/checkin-activity-status"', '"/billing/meter/checkin-activity-status"'),
    ('"/v2/billing/meter/checkin-status"', '"/billing/meter/checkin-status"'),
    ('"/v2/billing/meter/daily-checkin"', '"/billing/meter/daily-checkin"'),
    ('"/v2/billing/meter/daily-checkin"', '"/v2/v2/billing/meter/daily-checkin"'),
    ('static let host = "www.workbuddy.cn"', 'static let host = "untrusted.example"'),
    ('"/billing/meter/get-user-resource-summary"', '"/v2/billing/meter/get-user-resource-summary"'),
]:
    assert auth.count(old) == 1, 'Missing or ambiguous v2 request mutation anchor: ' + old
    require(bool(cn_v2_request_errors(auth.replace(old, new, 1))),
            'negative full-URL fixture rejects: ' + new)

exact_request_test = section(fixture_source,
    'func testDomesticCheckInV2RequestsUseExactURLsWithoutChangingIdentity()',
    '@MainActor\n    func testCheckInV2ActivityStatusCannotProbeLegacyForMorePermissiveEligibility()')
require(all(x in exact_request_test for x in [
    '"/v2/billing/meter/checkin-activity-status"', '"/v2/billing/meter/checkin-status"',
    '"/v2/billing/meter/daily-checkin"', 'url.absoluteString, "https://www.workbuddy.cn" + path',
    'request.httpBody, Data("{}".utf8)', 'request.httpMethod, "POST"',
    'request.value(forHTTPHeaderField: name), value', 'XCTAssertThrowsError',
]), 'exact full-URL XCTest checks body/headers and CRLF rejection without network')
trap_test = section(fixture_source,
    'func testCheckInV2ActivityStatusCannotProbeLegacyForMorePermissiveEligibility()',
    'func testHandoffAndChatRejectUntrustedURLs()')
require(all(x in trap_test for x in [
    'requests, ["https://www.workbuddy.cn/v2/billing/meter/checkin-activity-status"]',
    'XCTAssertEqual(reading.source, .activity)', 'XCTAssertFalse(presentation.canClaim)',
    'read(source: eligible.source)', 'XCTAssertEqual(confirmed.source, eligible.source)',
]), 'inactive v2 activity cannot select a permissive fallback and verification pins its source')

# International personal CLI candidate: these are fail-closed source contracts,
# not executed Swift/XCTest or authenticated endpoint tests.
def global_v3_errors(model, api):
    errors = []
    fetch = section(model, '@MainActor\n    static func fetchGlobalModels', '    // Personal plugin OAuth')
    choice = section(model, '    static func globalCatalogRoute', '    // Unlike the legacy')
    cli = section(model, '    static func parseGlobalCLIConfig', '    enum GlobalCatalogError')
    request = section(api, 'static func makeRequest(', 'static func reply(')
    if 'case .cliConfig: return "/v3/config"' not in api or 'case cliConfig' not in api:
        errors.append('personal config has an exact fixed v3 path')
    if 'static let catalogUserAgent = "WorkBuddy/5.11.3 WorkBuddy AI/5.11.3 CLI/2.63.2"' not in api:
        errors.append('complete pinned CLI compatibility identity')
    identity = section(request, 'if case .cliConfig = route {', '        if route.method == "POST"') if 'if case .cliConfig = route {' in request else ''
    expected_identity = '''
            guard refreshToken == nil else { throw WorkBuddyGlobalError.invalidResponse }
            request.setValue(catalogUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("SaaS", forHTTPHeaderField: "X-Product")
        }
'''
    if re.sub(r'\s+', '', identity) != re.sub(r'\s+', '', expected_identity):
        errors.append('CLI headers and no-refresh-token guard are route-specific')
    if 'let allowedHeaders = Set(["x-user-id", "x-enterprise-id", "x-requested-with", "x-request-id"])' not in request:
        errors.append('callers cannot override authentication or product identity')
    if not all(x in choice for x in [
        'if account.type == "personal", account.enterpriseID == nil { return .cliConfig }',
        'guard ["exclusive", "ultimate"].contains(account.type),',
        'let enterprise = account.enterpriseID else { throw WorkBuddyGlobalError.invalidResponse }',
        'return .models(enterprise)']):
        errors.append('catalog selection must keep account type and enterprise scope')
    if not all(x in cli for x in ['response.dataValue()', 'catalog["agents"] as? [[String: Any]]',
        '$0["name"] as? String == "cli"', 'cli.count == 1', 'cli[0]["models"] as? [String]',
        'ids.allSatisfy({ WorkBuddyGlobalAPI.identifier($0) != nil })',
        'guard !ids.isEmpty else { throw GlobalCatalogError.noUsableModels }',
        'return try parseGlobalCatalog(response)']):
        errors.append('v3 must have one valid explicit nonempty CLI allowlist')
    if not all(x in fetch for x in ['let route = try globalCatalogRoute(for: account)',
        'if case .cliConfig = route { return try parseGlobalCLIConfig(response) }',
        'return try parseGlobalCatalog(response)',
        'current.providerType == .workBuddyGlobal, current.isEnabled',
        'current.credentialType == .oauth, current.customBaseURL == nil',
        'beforeSend: { try requireCurrentRequest() }',
        'throw WorkBuddyGlobalAPI.requestError(error, stage: .modelCatalog)']):
        errors.append('selected route, strict parser, lifecycle and stage stay bound')
    if fetch.count('try requireCurrentRequest()') != 3 or fetch.count('WorkBuddyGlobalAPI.reply(') != 1:
        errors.append('one dispatch with checks after auth, before send and before return')
    if not before(fetch, 'manager.authorizedAccessToken(for: binding)', '\n        do {'):
        errors.append('refresh errors cannot be caught as catalog failures')
    mapping = section(api, 'static func requestError(', '    struct Reply')
    if not all(x in mapping for x in ['error as? WorkBuddyGlobalError',
        'case .response(let status, let code):', 'requestFailed(stage: stage, status: status, code: code)',
        'case .network:', 'status: nil, code: nil', 'case .invalidResponse:',
        'return WorkBuddyGlobalError.requestInvalid(stage)', 'default:', 'return failure']):
        errors.append('only safe finite diagnostic fields are projected')
    if any(x in mapping for x in ['localizedDescription', 'String(describing:', 'json[', 'URLRequest', 'Data(']):
        errors.append('stage errors must not retain arbitrary response or Error text')
    refresh = section(api, 'private func refresh(_ binding:', '    private func markForSignIn')
    if not all(x in refresh for x in ['var stage = WorkBuddyGlobalAPI.RequestStage.tokenRefresh',
        'stage = .accountsSnapshot', 'catch is CancellationError { throw CancellationError() }',
        'if case .response(let status, _) = error, status == 401 || status == 403',
        'throw WorkBuddyGlobalAPI.requestError(error, stage: stage)']):
        errors.append('refresh/account stage tracking retains rejection and cancellation')
    if not before(refresh, 'stage = .accountsSnapshot', 'WorkBuddyGlobalAPI.reply(.accounts'):
        errors.append('accounts have their own stage before dispatch')
    # Scope the source contract to the typed catch, not the earlier expired-token
    # guard. Exact whitespace-normalized statements also reject unreachable,
    # removed or unconditional marking; this is not a Swift control-flow test.
    typed_catches = re.findall(
        r'catch let error as WorkBuddyGlobalError \{(.*?)\} catch \{', refresh, re.S)
    expected_catch = '''
            if case .response(let status, _) = error, status == 401 || status == 403 {
                markForSignIn(previous, binding: binding)
            }
            throw WorkBuddyGlobalAPI.requestError(error, stage: stage)
    '''
    if len(typed_catches) != 1 or re.sub(r'\s+', '', typed_catches[0]) != re.sub(r'\s+', '', expected_catch):
        errors.append('typed catch marks only 401/403 before error projection')
    return errors

require(not global_v3_errors(models_source, global_auth),
        'personal v3 selection, endpoint-specific identity, stage errors and lifecycle contracts')

# Keep the earlier expired-token mark untouched in both regressions: that mark
# must never satisfy the catch-local 401/403 contract.
rejection_catch = '''catch let error as WorkBuddyGlobalError {
            if case .response(let status, _) = error, status == 401 || status == 403 {
                markForSignIn(previous, binding: binding)
            }
            throw WorkBuddyGlobalAPI.requestError(error, stage: stage)
        } catch {'''
rejection_mark = '                markForSignIn(previous, binding: binding)\n'
rejection_throw = '            throw WorkBuddyGlobalAPI.requestError(error, stage: stage)\n'
def replace_typed_catch(source, replacement):
    assert source.count(rejection_catch) == 1, 'Missing or ambiguous typed catch mutation anchor'
    return source.replace(rejection_catch, replacement, 1)

without_catch_mark = rejection_catch.replace(rejection_mark, '', 1)
moved_catch_mark = '''catch let error as WorkBuddyGlobalError {
            if case .response(let status, _) = error, status == 401 || status == 403 {
            }
            throw WorkBuddyGlobalAPI.requestError(error, stage: stage)
            markForSignIn(previous, binding: binding)
        } catch {'''
require(bool(global_v3_errors(models_source, replace_typed_catch(global_auth, without_catch_mark))),
        'negative full-gate fixture rejects deleting catch-local 401/403 sign-in marking')
require(bool(global_v3_errors(models_source, replace_typed_catch(global_auth, moved_catch_mark))),
        'negative full-gate fixture rejects marking 401/403 after error projection')

v3_mutations = [
    ('api', 'case .cliConfig: return "/v3/config"', 'case .cliConfig: return "/v2/v3/config"'),
    ('api', 'CLI/2.63.2"', 'CLI/0"'),
    ('api', 'if case .cliConfig = route {', 'if route.method == "GET" {'),
    ('api', 'guard refreshToken == nil else', 'guard true else'),
    ('api', 'request.setValue("SaaS", forHTTPHeaderField: "X-Product")', ''),
    ('api', '"x-requested-with", "x-request-id"]', '"x-requested-with", "x-request-id", "user-agent"]'),
    ('model', 'if account.type == "personal", account.enterpriseID == nil', 'if account.type == "personal"'),
    ('model', 'return .models(enterprise)', 'return .cliConfig'),
    ('model', 'cli.count == 1', 'cli.count <= 1'),
    ('model', 'ids.allSatisfy({ WorkBuddyGlobalAPI.identifier($0) != nil })', 'true'),
    ('model', 'guard !ids.isEmpty else { throw GlobalCatalogError.noUsableModels }', ''),
    ('model', 'return try parseGlobalCLIConfig(response)', 'return try parseGlobalCatalog(response)'),
    ('model', 'beforeSend: { try requireCurrentRequest() }', 'beforeSend: {}'),
    ('model', 'current.providerType == .workBuddyGlobal, current.isEnabled', 'current.providerType == .workBuddyGlobal'),
    ('model', 'current.credentialType == .oauth, current.customBaseURL == nil', 'current.credentialType == .oauth'),
    ('model', 'throw WorkBuddyGlobalAPI.requestError(error, stage: .modelCatalog)', 'throw error'),
    ('api', 'var stage = WorkBuddyGlobalAPI.RequestStage.tokenRefresh', 'var stage = WorkBuddyGlobalAPI.RequestStage.modelCatalog'),
    ('api', 'stage = .accountsSnapshot', 'stage = .modelCatalog'),
    ('api', 'status == 401 || status == 403', 'status == 401'),
    ('api', 'default:\n            // Cancellation, trust, binding and already-staged failures retain\n            // their semantics instead of being relabelled as a catalog failure.\n            return failure',
            'default: return WorkBuddyGlobalError.requestFailed(stage: stage, status: nil, code: nil)'),
]
for target, old, new in v3_mutations:
    values = {'model': models_source, 'api': global_auth}
    assert values[target].count(old) == 1, 'Missing or ambiguous v3 mutation anchor: ' + old
    values[target] = values[target].replace(old, new, 1)
    require(bool(global_v3_errors(values['model'], values['api'])), 'negative v3/stage fixture rejects: ' + old.splitlines()[0])

v3_methods = ['GlobalPersonalCLIConfigUsesExactRouteAndDedicatedIdentity',
    'GlobalCLIIdentityCannotLeakIntoOtherRoutesOrBeOverridden',
    'GlobalEnterpriseCatalogRemainsSeparateFromPersonalCLI',
    'GlobalCLIConfigRequiresExplicitNonemptyAllowlist',
    'GlobalCLIConfigPreservesOrderFirstOwnershipAndCapabilities',
    'GlobalCLIConfigRejectsHTTPBusinessAndMalformedFailures',
    'GlobalRequestStagesKeepOnlySafeStatusAndCode',
    'GlobalRequestStageMappingPreservesCancellationAndSecurityErrors',
    'GlobalRefreshAndAccountFailuresCannotBecomeCatalogFailures']
require(all('func test' + name + '(' in fixture_source for name in v3_methods),
        'v3 and stage XCTest regression methods are present (not executed here)')
for key in ['WorkBuddy AI request failed at %@ (HTTP %ld, code %ld).',
            'WorkBuddy AI request failed at %@ (HTTP %ld).',
            'Could not connect to WorkBuddy AI at %@. Check your connection and try again.',
            'WorkBuddy AI returned an invalid response at %@.']:
    require(all(re.findall(r'%[@]|%ld', strings[key]['localizations'][locale]['stringUnit']['value'])
                == re.findall(r'%[@]|%ld', key) for locale in ['en', 'zh-Hans']),
            'bilingual request-stage placeholders: ' + key)

# Guard both actual chat transports, including the bytes handed to serialization.
# These checks are structural; the Swift fixtures exercise the pure wire and error policies.
def global_chat_errors(factory_text, chat_text, api_text):
    errors = []

    def between(text, start, end):
        _, found_start, after = text.partition(start)
        value, found_end, _ = after.partition(end)
        return value if found_start and found_end else ''

    def flat(text):
        return re.sub(r'\s+', '', re.sub(r'(?m)^\s*//[^\n]*', '', text))

    flag = 'provider.usesWorkBuddyGlobalChat = true'
    international = between(factory_text, 'static func makeWorkBuddyGlobalProvider(', '// MARK: - OpenCode Go')
    if factory_text.count(flag) != 1 or not before(international, flag, 'provider.authorizedRequestHeaders =') or not all(
            s in international for s in ['WorkBuddyGlobalAPI.origin + "/v2"', 'guard WorkBuddyGlobalAPI.isChatURL(url)', 'chatHeaders(for: binding)']):
        errors.append('activate only the bound international provider')
    scope = between(chat_text, 'private func isWorkBuddyGlobalChat(_ request: URLRequest) -> Bool {', 'private func chatWireBody(')
    if 'var usesWorkBuddyGlobalChat = false' not in chat_text or flat(scope) != flat('''
        guard usesWorkBuddyGlobalChat, authorizedRequestHeaders != nil,
              request.httpMethod == "POST", let url = request.url else { return false }
        return WorkBuddyGlobalAPI.isChatURL(url)
    }'''):
        errors.append('scope to the fixed authenticated international POST')
    wire = between(chat_text, 'private func chatWireBody(', 'private func workBuddyGlobalBadRequest(')
    if flat(wire) != flat('''
        _ body: [String: Any], request: URLRequest) -> [String: Any] {
        guard isWorkBuddyGlobalChat(request) else { return body }
        return WorkBuddyGlobalAPI.chatCompletionBodyAddingInitialSystem(
            WorkBuddyGlobalAPI.chatCompletionBody(body))
    }'''):
        errors.append('only scoped global requests compose token normalization and initial system policy; all others pass through')
    raw = between(chat_text, '    func makeStreamRawRequest(', '    func streamRaw(')
    raw_transport = between(chat_text, '    func streamRaw(', '    private func buildRequest(')
    normal = between(chat_text, '    func buildChatCompletionsRequest(', '    func buildResponsesAPIRequest(')
    standard = between(chat_text, '    func streamMessage(', '    // MARK: - Streaming for Agent')
    for label, method in [('streamRaw', raw), ('chatCompletions', normal)]:
        prepare = 'let wireBody = chatWireBody(body, request: request)'
        if label == 'streamRaw':
            prepare = 'let wireBody = chatWireBody(effectiveBody, request: request)'
            if not before(method, 'var effectiveBody = body', prepare) or 'if let adapterRuntime {' not in method:
                errors.append('agent body must start with the original body before adapter-only edits')
        size = f'try guardRequestBodySize(wireBody, context: "{label}")'
        serialize = 'request.httpBody = try JSONSerialization.data(withJSONObject: wireBody, options: [.sortedKeys])'
        if method.count('request.httpBody =') != 1 or not all(before(method, a, b) for a, b in [
                ('try await applyAuthorizedRequestHeaders(to: &request)', prepare), (prepare, size), (size, serialize)]):
            errors.append('normalize then bound and serialize the actual ' + label + ' request')
    branch = '''if !(200..<300).contains(statusCode) {
            if statusCode == 400, isWorkBuddyGlobalChat(request) {
                let failure = try await workBuddyGlobalBadRequest(byteStream, session: session)
                throw failure
            }
            var body = ""'''
    if any(flat(branch) not in flat(block) for block in [raw_transport, standard]):
        errors.append('both streams project only the scoped 400 before the legacy error reader')
    if flat('''defer { session.invalidateAndCancel() }
        let failure = try await WorkBuddyGlobalAPI.chatBadRequest(reading: bytes)
        return .providerError(message: failure.localizedDescription)''') not in flat(chat_text):
        errors.append('400 must cancel the session and project no raw text')
    # Keep token and initial-system policies separate so neither helper can
    # accidentally hide changes in the other behind a widened source slice.
    body_policy = between(api_text, 'static func chatCompletionBody(_ body: [String: Any]) -> [String: Any] {', 'static func chatCompletionBodyAddingInitialSystem(')
    if flat(body_policy) != flat('''
        guard let model = body["model"] as? String, !model.isEmpty else { return body }
        let completion = ["o1", "o3", "o4", "gpt-4.1", "gpt-5"].contains { model.hasPrefix($0) }
        let target = completion ? "max_completion_tokens" : "max_tokens"
        let source = completion ? "max_tokens" : "max_completion_tokens"
        guard let limit = body[source] else { return body }
        var result = body
        result.removeValue(forKey: source)
        if result[target] == nil { result[target] = limit }
        return result
    }'''):
        errors.append('CLI fallback defaults to max_tokens with all five completion prefixes; explicit target wins and other fields pass through')
    system_policy = between(api_text, 'static func chatCompletionBodyAddingInitialSystem(_ body: [String: Any]) -> [String: Any] {',
                            'static func conversationHeaderValue(')
    if flat(system_policy) != flat('''
        guard let messages = body["messages"] as? [[String: Any]],
              messages.first?["role"] as? String != "system" else { return body }
        var result = body
        result["messages"] = [["role": "system", "content": "You are an AI assistant."]] + messages
        return result
    }'''):
        errors.append('prepend only a neutral missing initial system; preserve existing system, history order, malformed input and every other body field')
    projection = between(api_text, 'static func chatBadRequest(_ data: Data) -> WorkBuddyGlobalError {', 'static func chatBadRequest<')
    if flat(projection) != flat('''
        var code: Int?
        if data.count <= chatErrorBodyLimit,
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let value = Reply(status: 400, json: json).code, (1...99_999).contains(value) {
            code = value
        }
        return .requestFailed(stage: .chatCompletion, status: 400, code: code)
    }''') or 'case chatCompletion = "chat_completion"' not in api_text:
        errors.append('report only chat stage, 400 and a bounded integer code')
    read = between(api_text, 'where Bytes.Element == UInt8 {', 'enum RequestStage:')
    if 'static let chatErrorBodyLimit = 8 * 1024' not in api_text or flat(read) != flat('''
        try Task.checkCancellation()
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < chatErrorBodyLimit else {
                    data.removeAll()
                    break
                }
                data.append(byte)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            data.removeAll()
        }
        try Task.checkCancellation()
        return chatBadRequest(data)
    }'''):
        errors.append('bound the reader, discard incomplete bodies and preserve cancellation')
    return errors

chat_sources = {'factory': factory, 'transport': chat, 'api': global_auth}
chat_faults = global_chat_errors(factory, chat, global_auth)
require(not chat_faults, 'international chat wire and 400 contracts: ' + ', '.join(chat_faults or ['scoped and bounded']))
for name, part, anchor, edit in [
    ('missing factory activation', 'factory', '        provider.usesWorkBuddyGlobalChat = true\n', ''),
    ('non-POST', 'transport', 'request.httpMethod == "POST", let url = request.url else { return false }',
     'let url = request.url else { return false }'),
    ('untrusted route', 'transport', 'return WorkBuddyGlobalAPI.isChatURL(url)', 'return true'),
    ('agent drops input before normalization', 'transport', 'var effectiveBody = body', 'var effectiveBody: [String: Any] = [:]'),
    ('agent ignores normalized body', 'transport', 'guardRequestBodySize(wireBody, context: "streamRaw")',
     'guardRequestBodySize(body, context: "streamRaw")'),
    ('quick test skips wire policy', 'transport', 'let wireBody = chatWireBody(body, request: request)\n        try guardRequestBodySize(wireBody, context: "chatCompletions")',
     'let wireBody = body\n        try guardRequestBodySize(wireBody, context: "chatCompletions")'),
    ('400 branch absent in one stream', 'transport', 'if statusCode == 400, isWorkBuddyGlobalChat(request)',
     'if statusCode == 401, isWorkBuddyGlobalChat(request)'),
    ('session not cancelled', 'transport', 'defer { session.invalidateAndCancel() }\n        let failure', 'let failure'),
    ('all models forced to legacy tokens', 'api',
     'let completion = ["o1", "o3", "o4", "gpt-4.1", "gpt-5"].contains { model.hasPrefix($0) }',
     'let completion = false'),
    ('both token fields sent', 'api', '        result.removeValue(forKey: source)\n', ''),
    ('explicit target overwritten', 'api', 'if result[target] == nil { result[target] = limit }',
     'result[target] = limit'),
    ('all models forced to completion tokens', 'api',
     'let completion = ["o1", "o3", "o4", "gpt-4.1", "gpt-5"].contains { model.hasPrefix($0) }',
     'let completion = true'),
    ('exact matches lose prefix suffixes', 'api', 'model.hasPrefix($0)', 'model == $0'),
    ('empty model normalized', 'api', ', !model.isEmpty else { return body }', ' else { return body }'),
    ('missing model normalized', 'api',
     'guard let model = body["model"] as? String, !model.isEmpty else { return body }',
     'let model = body["model"] as? String ?? "fixture-model"'),
    ('missing source invents limit', 'api', 'guard let limit = body[source] else { return body }',
     'let limit = body[source] ?? 1024'),
    ('target direction reversed', 'api', 'let target = completion ? "max_completion_tokens" : "max_tokens"',
     'let target = completion ? "max_tokens" : "max_completion_tokens"'),
    ('unrelated field removed', 'api', '        result.removeValue(forKey: source)\n',
     '        result.removeValue(forKey: source)\n        result.removeValue(forKey: "tools")\n'),
    ('unbounded code value', 'api', ' (1...99_999).contains(value)', ' true'),
    ('oversized envelope retained', 'api', 'guard data.count < chatErrorBodyLimit else', 'guard true else'),
    ('interrupted prefix accepted', 'api', '} catch {\n            data.removeAll()\n        }\n        try Task.checkCancellation()',
     '} catch {}\n        try Task.checkCancellation()'),
    ('cancellation translated to HTTP error', 'api', '            throw error\n        } catch {\n            data.removeAll()',
     '            data.removeAll()\n        } catch {\n            data.removeAll()'),
]:
    mutated = chat_sources.copy()
    assert anchor in mutated[part], 'Missing chat mutant anchor: ' + name
    mutated[part] = mutated[part].replace(anchor, edit, 1)
    require(bool(global_chat_errors(mutated['factory'], mutated['transport'], mutated['api'])), 'negative international chat fixture rejects: ' + name)

for anchor, edit in [
    ('messages.first?["role"] as? String != "system"', 'true'),
    ('[["role": "system", "content": "You are an AI assistant."]] + messages', 'messages'),
    ('[["role": "system", "content": "You are an AI assistant."]] + messages', '[["role": "system", "content": "You are an AI assistant."]]'),
    ('[["role": "system", "content": "You are an AI assistant."]] + messages', 'messages + [["role": "system", "content": "You are an AI assistant."]]'),
]:
    assert anchor in global_auth
    require(bool(global_chat_errors(factory, chat, global_auth.replace(anchor, edit, 1))), 'negative initial system policy rejects: ' + edit)

prefixes = ['o1', 'o3', 'o4', 'gpt-4.1', 'gpt-5']
prefix_anchor = json.dumps(prefixes)
assert global_auth.count(prefix_anchor) == 1, 'Missing or ambiguous CLI fallback prefix array'
for prefix in prefixes:
    mutated_api = global_auth.replace(prefix_anchor, json.dumps([p for p in prefixes if p != prefix]), 1)
    require(bool(global_chat_errors(factory, chat, mutated_api)),
            'negative CLI fallback fixture rejects missing prefix: ' + prefix)

chat_methods = ['GlobalChatWireDefaultsAndPrefixExceptions', 'GlobalChatWirePreservesExplicitLimitAndMissingLimit',
    'GlobalConversationHeaderAcceptsVisibleASCIIBoundaries', 'GlobalConversationHeaderRejectsUnsafeCandidates',
    'GlobalConversationHeaderKeepsFallbackAndObservesSessionPromotion',
    'GlobalChatBadRequestProjectsOnlyBoundedNumericCode', 'GlobalChatBadRequestRejectsOverflowAndInterruptedStreams',
    'GlobalChatBadRequestPreservesCancellation']
require(all(re.search(r'^    func test' + name + r'\(', fixture_source, re.M) for name in chat_methods),
        'CLI fallback, conversation, privacy, bounds and cancellation XCTest fixtures are declared')

# International conversation contract: protected auth, live conversation and turn/call identity.
# These are source guards with negative mutations, NOT executed Swift tests.
def wire_flat(text):
    return re.sub(r'\s+', '', re.sub(r'(?m)^\s*//[^\n]*', '', text))

def wire_part(text, start, end):
    _, a, tail = text.partition(start)
    body, b, _ = tail.partition(end)
    return body if a and b else ''

CONTEXT_CONTRACT = '''
final class WorkBuddyGlobalChatRequestContext: @unchecked Sendable {
    private let lock = NSLock()
    private let fallbackConversationID = UUID().uuidString
    private let preservesRequestIDAcrossCalls: Bool
    private var activeRequestID: String?
    init(preservesRequestIDAcrossCalls: Bool = true) {
        self.preservesRequestIDAcrossCalls = preservesRequestIDAcrossCalls
    }
    func beginUserTurn() {
        lock.lock()
        activeRequestID = UUID().uuidString
        lock.unlock()
    }
    func authorizedHeaders(
        resolveConversationID: @Sendable () -> String?,
        accountHeaders: @Sendable () async throws -> [String: String]
    ) async throws -> [String: String] {
        let identifiers = headers(conversationID: nil)
        var result = try await accountHeaders()
        try Task.checkCancellation()
        result.merge(identifiers) { _, identity in identity }
        result["X-Conversation-ID"] = WorkBuddyGlobalAPI.conversationHeaderValue(
            resolveConversationID(), fallback: fallbackConversationID)
        return result
    }
    func headers(conversationID: String?) -> [String: String] {
        lock.lock()
        let requestID: String
        if preservesRequestIDAcrossCalls {
            if activeRequestID == nil { activeRequestID = UUID().uuidString }
            requestID = activeRequestID!
        } else {
            requestID = UUID().uuidString
        }
        lock.unlock()
        return [
            "X-Conversation-ID": WorkBuddyGlobalAPI.conversationHeaderValue(
                conversationID, fallback: fallbackConversationID),
            "X-Conversation-Request-ID": requestID,
            "X-Conversation-Message-ID": UUID().uuidString,
        ]
    }
}
'''
FACTORY_CONTRACT = '''
instance: ProviderInstance, model: LLMModel,
resolveConversationID: @escaping @Sendable () -> String? = { nil },
requestContext: WorkBuddyGlobalChatRequestContext? = nil
) -> OpenAIProvider {
    let id = instance.id
    let binding = WorkBuddyGlobalOAuthManager.shared.binding(instanceId: id)
    let context = requestContext ?? WorkBuddyGlobalChatRequestContext(preservesRequestIDAcrossCalls: false)
    let provider = OpenAIProvider(apiKey: "", model: model,
        customBaseURL: WorkBuddyGlobalAPI.origin + "/v2", appendV1Suffix: false)
    provider.usesWorkBuddyGlobalChat = true
    provider.authorizedRequestHeaders = { url in
        guard WorkBuddyGlobalAPI.isChatURL(url) else { throw WorkBuddyGlobalError.untrustedEndpoint }
        guard let binding else { throw WorkBuddyGlobalError.signInRequired }
        return try await context.authorizedHeaders(resolveConversationID: resolveConversationID) {
            try await WorkBuddyGlobalOAuthManager.shared.chatHeaders(for: binding)
        }
    }
    provider.providerInstanceId = instance.id
    return provider
}
'''
AUTH_CONTRACT = '''
    guard let hook = authorizedRequestHeaders else { return }
    guard let url = request.url, request.httpMethod == "POST" else { throw WorkBuddyError.untrustedEndpoint }
    let headers = try await hook(url)
    try Task.checkCancellation()
    if isWorkBuddyGlobalChat(request) {
        for key in (request.allHTTPHeaderFields ?? [:]).keys {
            request.setValue(nil, forHTTPHeaderField: key)
        }
    }
    request.allHTTPHeaderFields = ["Content-Type": "application/json", "Accept": "text/event-stream"]
    request.httpShouldHandleCookies = false
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
}
'''

def conversation_faults(sources):
    f,v,c,a,m = [sources[k] for k in ['factory','viewmodel','transport','api','vmcore']]
    faults=[]
    def exact(actual, expected, why):
        if wire_flat(actual) != wire_flat(expected): faults.append(why)
    exact(wire_part(f, 'static func makeWorkBuddyGlobalProvider(', '// MARK: - OpenCode Go'),
          FACTORY_CONTRACT, 'fixed route/binding, context capture, real auth and live session forwarding')
    exact('final class WorkBuddyGlobalChatRequestContext:' + wire_part(a,
          'final class WorkBuddyGlobalChatRequestContext:', 'struct WorkBuddyGlobalGrant:'),
          CONTEXT_CONTRACT, 'locked context, stable conversation, distinct turn/call, snapshot-before-await, live resolver after await')
    exact(wire_part(c, 'private func applyAuthorizedRequestHeaders(to request: inout URLRequest) async throws {',
          'private func makeChatStreamSession('), AUTH_CONTRACT, 'auth cancellation, full custom-header reset, no cookies, authorized values written last')
    exact(wire_part(a, 'static func conversationHeaderValue(_ candidate: String?, fallback: String) -> String {',
          'static let chatErrorBodyLimit'), '''
        guard let candidate, !candidate.isEmpty, candidate.utf8.count <= 128,
              candidate.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return fallback }
        return candidate
    }''', '1...128 visible ASCII bytes and unchanged fallback')
    exact(wire_part(f, 'case .workBuddyGlobal:', 'case .githubCopilot:'), '''
        return openCode(makeWorkBuddyGlobalProvider(
            instance: instance, model: entry.model, resolveConversationID: resolveSessionId))''', 'shared factory forwards live resolver')
    exact(wire_part(v, 'case .workBuddyGlobal:', 'case .githubCopilot:'), '''
        return OpenAIAgentProvider(provider: wrap(LLMProviderFactory.makeWorkBuddyGlobalProvider(
            instance: instance, model: entry.model, resolveConversationID: resolveSessionId,
            requestContext: requestContext)))''', 'agent factory forwards resolver and shared turn context')
    for block, expected, label in [
        (v, '''let box = openCodeSessionBox
        let provider = await Self.makeAgentProvider(for: entry, resolveSessionId: { box.value },
            requestContext: workBuddyGlobalChatRequestContext)''', 'VM live lock box and own context'),
        (v, '''resolveSessionId: @escaping @Sendable () -> String?,
        requestContext: WorkBuddyGlobalChatRequestContext? = nil''', 'static default isolated context'),
        (m, 'let workBuddyGlobalChatRequestContext = WorkBuddyGlobalChatRequestContext()', 'one context per VM'),
        (m, 'if existingMsgIdx == nil { workBuddyGlobalChatRequestContext.beginUserTurn() }', 'fresh loop only; resume keeps turn'),
        (m, '''let queueMsg = AgentMessage(role: .user, parts: qCombinedParts)
        workBuddyGlobalChatRequestContext.beginUserTurn()''', 'queued real new turn rotates at both call sites'),
        (m, '''let steerMsg = AgentMessage(role: .user, parts: [.text(note)])
        workBuddyGlobalChatRequestContext.beginUserTurn()''', 'new user steer rotates')]:
        if wire_flat(expected) not in wire_flat(block): faults.append(label)
    if m.count('workBuddyGlobalChatRequestContext.beginUserTurn()') != 3:
        faults.append('exact three user-turn boundaries; never every tool continuation')
    raw=wire_part(c,'    func makeStreamRawRequest(', '    func streamRaw(')
    normal=wire_part(c,'    func buildChatCompletionsRequest(', '    func buildResponsesAPIRequest(')
    for name,method,arg in [('raw',raw,'body'),('normal',normal,'["messages": messages]')]:
        seq='''for (key, value) in perRequestHeaders?(%s) ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }
        try await applyAuthorizedRequestHeaders(to: &request)''' % arg
        if wire_flat(seq) not in wire_flat(method): faults.append(name+' auth follows custom header preparation')
    streaming=wire_part(c,'    func streamRaw(', '    // MARK: - Request Building')
    if not before(streaming, 'let request = try await makeStreamRawRequest(body: body, isResponsesAPI: isResponsesAPI)',
                  'session.bytes(for: request)') or 'request.httpBody =' in streaming:
        faults.append('raw transport sends the exact tested request without rebuilding it')
    return faults

conversation_sources={'factory':factory,'viewmodel':src('Agent/Chat/AIChatViewModel+ProviderFactory.swift'),
                      'transport':chat,'api':global_auth,'vmcore':src('Agent/Chat/AIChatViewModel.swift')}
faults=conversation_faults(conversation_sources)
require(not faults, 'international conversation header and live factory propagation: '+', '.join(faults or ['authorized and snapshot-safe']))

for name, part, anchor, edit in [
    ('explicit header removal omitted', 'transport', '                request.setValue(nil, forHTTPHeaderField: key)\n', ''),
    ('global cleanup leaks into domestic scope', 'transport', 'if isWorkBuddyGlobalChat(request) {\n            for key', 'if true {\n            for key'),
    ('resolver parameter lacks a default', 'factory', 'resolveConversationID: @escaping @Sendable () -> String? = { nil }', 'resolveConversationID: @escaping @Sendable () -> String?'),
    ('fallback regenerated on every send', 'api', 'resolveConversationID(), fallback: fallbackConversationID)', 'resolveConversationID(), fallback: UUID().uuidString)'),
    ('live resolver ignored', 'api', 'resolveConversationID(), fallback: fallbackConversationID)', 'nil, fallback: fallbackConversationID)'),
    ('fixed-domain guard removed', 'factory', 'guard WorkBuddyGlobalAPI.isChatURL(url) else { throw WorkBuddyGlobalError.untrustedEndpoint }', ''),
    ('account binding guard removed', 'factory', 'guard let binding else { throw WorkBuddyGlobalError.signInRequired }', ''),
    ('account auth skipped', 'factory', 'try await WorkBuddyGlobalOAuthManager.shared.chatHeaders(for: binding)', '[:]'),
    ('conversation set on erased extraHeaders', 'factory', 'return try await context.authorizedHeaders(resolveConversationID: resolveConversationID) {', 'provider.extraHeaders = try await context.authorizedHeaders(resolveConversationID: resolveConversationID) {'),
    ('conversation header returned too early', 'api', '        result["X-Conversation-ID"] =', '        return result\n        result["X-Conversation-ID"] ='),
    ('shared factory loses live session', 'factory', ', resolveConversationID: resolveSessionId)', ')'),
    ('Chat VM factory loses live session', 'viewmodel', ', resolveConversationID: resolveSessionId,', ','),
    ('shared factory hard-codes nil session', 'factory', 'resolveConversationID: resolveSessionId)', 'resolveConversationID: { nil })'),
    ('Chat VM factory hard-codes nil session', 'viewmodel', 'resolveConversationID: resolveSessionId,', 'resolveConversationID: { nil },'),
    ('Chat VM no longer reads live session box', 'viewmodel', 'resolveSessionId: { box.value }', 'resolveSessionId: { nil }'),
    ('authorized header reset removed', 'transport', '        request.allHTTPHeaderFields = ["Content-Type": "application/json", "Accept": "text/event-stream"]\n', ''),
    ('authorized hook omits header writes', 'transport', '        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }\n', ''),
    ('empty conversation accepted', 'api', ', !candidate.isEmpty, candidate.utf8.count', ', candidate.utf8.count'),
    ('conversation character count replaces UTF-8 byte count', 'api', 'candidate.utf8.count <= 128', 'candidate.count <= 128'),
    ('129-byte conversation accepted', 'api', 'candidate.utf8.count <= 128', 'candidate.utf8.count <= 129'),
    ('128-byte boundary rejected', 'api', 'candidate.utf8.count <= 128', 'candidate.utf8.count < 128'),
    ('space or control conversation accepted', 'api', '$0 >= 0x21', '$0 >= 0x20'),
    ('DEL conversation accepted', 'api', '$0 <= 0x7E', '$0 <= 0x7F'),
    ('non-ASCII conversation accepted', 'api', '$0 <= 0x7E', '$0 <= 0xFF'),
    ('mixed unsafe conversation accepted', 'api', 'candidate.utf8.allSatisfy', 'candidate.utf8.contains'),
    ('invalid conversation loses fixed fallback', 'api', 'else { return fallback }', 'else { return UUID().uuidString }'),
    ('turn snapshot moved after auth await', 'api', 'let identifiers = headers(conversationID: nil)\n        var result = try await accountHeaders()', 'var result = try await accountHeaders()\n        let identifiers = headers(conversationID: nil)'),
    ('conversation resolved before auth refresh', 'api', 'let identifiers = headers(conversationID: nil)', 'let cached = resolveConversationID()\n        let identifiers = headers(conversationID: cached)'),
    ('context regenerated in every auth call', 'factory', 'return try await context.authorizedHeaders', 'return try await WorkBuddyGlobalChatRequestContext().authorizedHeaders'),
    ('request identifier missing', 'api', '"X-Conversation-Request-ID": requestID,', ''),
    ('message identifier missing', 'api', '"X-Conversation-Message-ID": UUID().uuidString,', ''),
    ('call identifier reused across tool calls', 'api', '"X-Conversation-Message-ID": UUID().uuidString,', '"X-Conversation-Message-ID": requestID,'),
    ('turn is regenerated for every tool continuation', 'api', 'requestID = activeRequestID!', 'requestID = UUID().uuidString'),
    ('standalone calls share a turn forever', 'factory', 'preservesRequestIDAcrossCalls: false', 'preservesRequestIDAcrossCalls: true'),
    ('VM context detached from provider', 'viewmodel', 'requestContext: workBuddyGlobalChatRequestContext', 'requestContext: nil'),
    ('VM fails to rotate a new turn', 'vmcore', 'if existingMsgIdx == nil { workBuddyGlobalChatRequestContext.beginUserTurn() }', ''),
    ('VM rotates resumed continuation', 'vmcore', 'if existingMsgIdx == nil { workBuddyGlobalChatRequestContext.beginUserTurn() }', 'workBuddyGlobalChatRequestContext.beginUserTurn()'),
    ('queued new user turn not rotated', 'vmcore', 'let queueMsg = AgentMessage(role: .user, parts: qCombinedParts)\n        workBuddyGlobalChatRequestContext.beginUserTurn()', 'let queueMsg = AgentMessage(role: .user, parts: qCombinedParts)'),
    ('steered new user turn not rotated', 'vmcore', 'let steerMsg = AgentMessage(role: .user, parts: [.text(note)])\n                workBuddyGlobalChatRequestContext.beginUserTurn()', 'let steerMsg = AgentMessage(role: .user, parts: [.text(note)])'),
    ('raw transport bypasses tested builder', 'transport', 'let request = try await makeStreamRawRequest(body: body, isResponsesAPI: isResponsesAPI)', 'let request = URLRequest(url: URL(string: "https://wire.invalid")!)'),
    ('context lock removed', 'api', '        lock.lock()\n        let requestID: String', '        let requestID: String'),
    ('factory snapshots conversation instead of live resolver', 'factory', 'return try await context.authorizedHeaders(resolveConversationID: resolveConversationID) {', 'let captured = resolveConversationID()\n            return try await context.authorizedHeaders(resolveConversationID: { captured }) {'),
    ('fallback conversation regenerated inside auth hook', 'api', '        let identifiers = headers(conversationID: nil)', '        let fallbackConversationID = UUID().uuidString\n        let identifiers = headers(conversationID: nil)'),
    ('generic request hook replaces authorized identities', 'factory', '        provider.authorizedRequestHeaders = { url in\n            guard WorkBuddyGlobalAPI.isChatURL(url)', '        provider.perRequestHeaders = { _ in [:] }\n        provider.authorizedRequestHeaders = { url in\n            guard WorkBuddyGlobalAPI.isChatURL(url)'),
]:
    mutated = conversation_sources.copy()
    assert mutated[part].count(anchor) == 1, 'Missing or ambiguous conversation mutant anchor: ' + name
    mutated[part] = mutated[part].replace(anchor, edit, 1)
    require(bool(conversation_faults(mutated)), 'negative conversation fixture rejects: ' + name)
cleanup_and_write = '''        request.allHTTPHeaderFields = ["Content-Type": "application/json", "Accept": "text/event-stream"]
        request.httpShouldHandleCookies = false
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }'''
write_then_cleanup = '''        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.allHTTPHeaderFields = ["Content-Type": "application/json", "Accept": "text/event-stream"]
        request.httpShouldHandleCookies = false'''
assert chat.count(cleanup_and_write) == 1
mutated = {**conversation_sources, 'transport': chat.replace(cleanup_and_write, write_then_cleanup, 1)}
require(bool(conversation_faults(mutated)), 'negative conversation fixture rejects authorized writes before header cleanup')

for name, argument in [('agent', 'body'), ('normal', '["messages": messages]')]:
    generic_then_auth = '''        for (key, value) in perRequestHeaders?(%s) ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }''' % argument
    auth_call = '        try await applyAuthorizedRequestHeaders(to: &request)'
    separator = '\n' if name == 'agent' else '\n\n'
    anchor = generic_then_auth + separator + auth_call
    assert chat.count(anchor) == 1, 'Missing or ambiguous builder order mutant: ' + name
    mutated = {**conversation_sources, 'transport': chat.replace(anchor, auth_call + separator + generic_then_auth, 1)}
    require(bool(conversation_faults(mutated)), 'negative conversation fixture rejects generic headers after auth in ' + name)

print(f'WorkBuddy: {count} source/negative checks passed. Swift compiler, XCTest, and live endpoints not exercised here.')
