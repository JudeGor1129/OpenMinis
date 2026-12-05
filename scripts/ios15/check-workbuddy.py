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
require(len(registrations) == 6 and len(set(registrations)) == 6, 'six distinct WorkBuddy source references')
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
require('case workBuddy' in src('Providers/ProviderTypes.swift'), 'workBuddy type registered')
quota = src('Providers/Quota/QuotaAdapters.swift')
def quota_errors(text):
    errors = []
    kind = section(text, 'enum ProviderKind:', '\n    }')
    cases = re.findall(r'^\s*case ([^\n]+)', kind, re.M)
    names = {name.strip() for line in cases for name in line.split(',')}
    if 'workBuddy' not in names:
        errors.append('missing WorkBuddy descriptor case')
    detector = section(text, 'static func vendor(for d:', 'static func vendor(forHost')
    if not before(detector, 'd.providerKind == .workBuddy', 'if d.isOpenCodeChannel') or not before(detector, 'd.providerKind == .workBuddy', 'if let host = d.customHost'):
        errors.append('WorkBuddy must not fall through to channel or relay detection')
    return errors
require(not quota_errors(quota), 'real quota descriptor recognizes WorkBuddy before generic host detection')
require(bool(quota_errors(quota.replace('githubCopilot, workBuddy, unsupported', 'githubCopilot, unsupported', 1))), 'negative quota fixture rejects the exact #436 missing-enum defect')
require(bool(quota_errors(quota.replace(' || d.providerKind == .workBuddy', '', 1))), 'negative quota fixture rejects WorkBuddy relay fallthrough')
swift_checks = (ROOT/'scripts/ios15/check-workbuddy-swift.py').read_text()
require("['QuotaModels','QuotaRules','QuotaAdapters']" in swift_checks, 'Swift fixture compiles real quota sources, not a duplicate descriptor stub')
require('KimiDeviceLoginSheet' in src('Views/Providers/AddProviderView.swift') and 'WorkBuddyLoginSheet(instanceId: pendingInstanceId)' in src('Views/Providers/AddProviderView.swift'), 'separate settings entry, existing login retained')
require('kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly' in auth and 'kSecAttrSynchronizable as String: false' in auth, 'local-only Keychain storage')
require('SecItemUpdate' in auth and 'updateOAuthToken' not in auth and 'loadOAuthToken' not in auth, 'atomic and separate credential update')
require('WorkBuddyTokenStorage' not in backup and 'WorkBuddySessionStore' not in backup, 'backup excludes WorkBuddy tokens')
require('completionHandler(nil)' in auth and 'httpCookieStorage = nil' in auth and 'urlCredentialStorage = nil' in auth, 'the shared WorkBuddy transport rejects redirects and cookies')
require('let binding = WorkBuddyOAuthManager.shared.binding' in factory and 'chatHeaders(for: binding)' in factory and 'WorkBuddyAPI.isChatURL(url)' in factory, 'chat uses the bound account and fixed URL')
require(chat.count('try await applyAuthorizedRequestHeaders(to: &request)') == 2 and chat.count('let session = makeChatStreamSession()') == 2, 'only the two real chat builders attach WorkBuddy credentials')
require('request.allHTTPHeaderFields = ["Content-Type": "application/json", "Accept": "text/event-stream"]' in chat and 'WorkBuddyAPI.makeSession(timeout: 600)' in chat, 'chat isolates custom headers and redirect behavior')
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
    if not before(api, 'try beforeSend?()', 'await metadataSession.data(for: request)'):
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

print(f'WorkBuddy: {count} source/negative checks passed. Swift compiler, XCTest, and live endpoints not exercised here.')
