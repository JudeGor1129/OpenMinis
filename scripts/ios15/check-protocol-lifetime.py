#!/usr/bin/env python3
"""Static guards + production Swift lifecycle/adapter fixtures. No live HTTP."""
import argparse, hashlib, json, re, shutil, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
FILE = ROOT/'src/ios/Providers/Anthropic/OAuthHTTPClient.swift'
parser=argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
parser.add_argument('--static-only', action='store_true')
parser.add_argument('--thread-sanitizer', action='store_true')
parser.add_argument('--require-tracked', action='store_true', help='CI checkout must contain the script and all fixture inputs')
args=parser.parse_args()
text=FILE.read_text()

def extract(t):
    helper=t.split('// MARK: - Protocol load lifetime',1)[1].split('// MARK: - Anthropic transport',1)[0]
    # Discard only the first marker's descriptive remainder, not Swift code.
    helper=helper[helper.index('/// Per-request'):]
    a=t.split('private final class OAuthURLProtocol:',1)[1].split('// MARK: - Request Body Patcher',1)[0]
    b=t.split('private final class EagerStreamingURLProtocol:',1)[1].split('// MARK: - Eager Streaming HTTP Client',1)[0]
    c=t.split('private final class DualAuthURLProtocol:',1)[1]
    return helper, [('OAuthURLProtocol','private final class OAuthURLProtocol:'+a),
                    ('EagerStreamingURLProtocol','private final class EagerStreamingURLProtocol:'+b),
                    ('DualAuthURLProtocol','private final class DualAuthURLProtocol:'+c)]

def state_blocks(helper):
    # Bounded lexical check, not a Swift parser. This production helper has no
    # string literals containing braces; strip its line comments before walking.
    code = re.sub(r'//[^\n]*', '', helper)
    for match in re.finditer(r'\bwithState\s*\{', code):
        start = match.end(); depth = 1; end = start
        while end < len(code) and depth:
            depth += (code[end] == '{') - (code[end] == '}')
            end += 1
        if depth: raise ValueError('unbalanced withState body')
        yield code[start:end-1]

def problems(t):
    errors=[]
    try: helper, protocols=extract(t)
    except (IndexError,ValueError): return ['missing production blocks']
    required_guards = [
        'private let lock = NSLock()', 'defer { lock.unlock() }',
        'guard phase == .open, !started else { return false }',
        'resources = created\n            guard phase == .open else { return false }',
        'resumeAdmitted = true', 'if shouldResume { created.resume() }',
        'guard phase == .open else { return false }\n            inFlight += 1',
        'guard admitted else { return false }\n        defer { endOperation() }\n        event()',
        'guard phase == .open else { return nil }\n            phase = .finishing',
        'pendingTerminal = terminalEvent',
        'guard phase == .open || phase == .finishing else { return (nil, nil) }',
        'phase = .cancelled', 'let discarded = pendingTerminal',
        'return (takeActionLocked(), discarded)',
        'withExtendedLifetime(detached.1) { detached.0?() }',
        'precondition(inFlight > 0)', 'inFlight -= 1',
        'guard inFlight == 0 else { return nil }', 'case .open, .finished:',
        'phase = .finished\n            let terminal = pendingTerminal',
        'let owned = resources', 'pendingTerminal = nil', 'resources = nil',
        'return {\n                terminal?()',
        'if didAdmitResume { owned?.finish() } else { owned?.cancel() }',
        'return { owned?.cancel() }',
        'session.finishTasksAndInvalidate()', 'session.invalidateAndCancel()']
    for required in required_guards:
        if required not in helper: errors.append('helper missing '+required)
    if helper.count('inFlight += 1') != 2 or helper.count('defer { endOperation() }') != 2:
        errors.append('start/deliver must each balance an in-flight admission')
    if helper.count('lock.lock()') != 1 or helper.count('lock.unlock()') != 1:
        errors.append('state lock must be confined to withState')
    try:
        blocks = list(state_blocks(helper))
        if len(blocks) != 7: errors.append('unexpected state-lock scope count')
        forbidden = r'\b(event|make|terminalEvent|action|effect|beforeResume)\s*\??\s*\(|\bterminal\s*\?\s*\(|\.(resume|cancel|finish)\s*\??\s*\(|urlProtocol|\.wait\('
        if any(re.search(forbidden, block) for block in blocks):
            errors.append('external work must not execute inside a state lock')
    except ValueError as error: errors.append(str(error))
    for name, block in protocols:
        for required in ['private let lifetime = ProtocolLoadLifetime()',
            'override func stopLoading() { lifetime.stop() }',
            'if !lifetime.deliver({', 'completionHandler(lifetime.isOpen ? .allow : .cancel)',
            '}) { completionHandler(.cancel) }', 'lifetime.deliver {', 'lifetime.complete {', 'lifetime.upload(with:']:
            if required not in block: errors.append(name+' missing '+required)
        if any(x in block for x in ['innerSession','innerTask','stateLock','deinit {']): errors.append(name+' retains old unsafe path')
    if 'self.lifetime.complete { self.client?.urlProtocol(self, didFailWithError: error) }' not in t:
        errors.append('late token failure is not gated')
    return errors

assert not problems(text), problems(text)
print('PASS: production lifecycle and all three adapter source guards')
mutations=[
    ('private let lock = NSLock()', 'private let lock = NSRecursiveLock()'),
    ('guard phase == .open, !started else { return false }', 'guard !started else { return false }'),
    ('        event()\n', '        withState { event() }\n'),
    ('guard inFlight == 0 else { return nil }', '// drain guard removed'),
    ('return { owned?.cancel() }', 'owned?.cancel(); return nil'),
    ('if didAdmitResume { owned?.finish() } else { owned?.cancel() }', 'owned?.finish()'),
    ('session.finishTasksAndInvalidate()', '_ = session'),
    ('override func stopLoading() { lifetime.stop() }', 'override func stopLoading() {}'),
    ('if !lifetime.deliver({', 'if !unprotected({'),
    ('completionHandler(lifetime.isOpen ? .allow : .cancel)', 'completionHandler(.allow)'),
    ('self.lifetime.complete { self.client?.urlProtocol(self, didFailWithError: error) }', 'self.client?.urlProtocol(self, didFailWithError: error)'),
    ('let created = make()', 'let created = withState { make() }'),
    ('if shouldResume { created.resume() }', 'if shouldResume { withState { created.resume() } }'),
    ('pendingTerminal = terminalEvent', 'terminalEvent(); pendingTerminal = terminalEvent'),
    ('guard phase == .open || phase == .finishing else { return (nil, nil) }', 'guard phase == .open else { return (nil, nil) }'),
    ('withExtendedLifetime(detached.1) { detached.0?() }', 'detached.0?()'),
    ('inFlight -= 1', 'inFlight = 0'),
    ('defer { endOperation() }', '// missing balanced release'),
    ('phase = .finished\n            let terminal', 'let terminal'),
    ('resources = created\n            guard phase == .open else { return false }', 'resources = created'),
]
for old,new in mutations:
    assert old in text
    assert problems(text.replace(old,new,1)), 'negative fixture failed: '+old
print(f'PASS: {len(mutations)} negative source fixtures')
helper, protocols=extract(text)
tests=ROOT/'scripts/ios15/tests/ProtocolLoadLifetimeTests.swift'
fixture_inputs = [FILE, Path(__file__).resolve(), tests,
    ROOT/'scripts/ios15/tests/ProtocolAdapterDependencies.swift',
    ROOT/'scripts/ios15/tests/ProtocolAdapterProbes.swift',
    ROOT/'scripts/ios15/fixtures/NetworkRoutingDependencies.swift']
for path in fixture_inputs:
    assert path.is_file() and path.stat().st_size, 'missing fixture input: '+str(path)
if args.require_tracked:
    for path in fixture_inputs:
        tracked = subprocess.run(['git', 'ls-files', '--error-unmatch', str(path.relative_to(ROOT))],
                                 cwd=ROOT, capture_output=True)
        if tracked.returncode:
            print('FAIL: CI fixture input is not tracked:', path.relative_to(ROOT))
            raise SystemExit(1)
    print('PASS: all production/fixture inputs are tracked in the checkout')
required_tests = {
    'testCancelBeforeStartRejectsLateAuthAndCallbacks', 'testNormalCompletionAndStartAreExactlyOnce',
    'testActiveCancellationDropsAllLateDelegateEvents', 'testEarlyFailureDoesNotCreateSession',
    'testReentrantStopDefersCleanupUntilOutermostUnlock', 'testReentrantTerminalCallbackCannotDeliverOrCancelAgain',
    'testStopDuringResourceFactoryCancelsWithoutResume', 'testConcurrentCompletionAndStopHaveOneOwner',
    'testStopReturnsWhileAdmittedCallbackDrains', 'testIndependentRequestsDoNotShareALock',
    'testResourceCapturesAreReleasedOnBothTerminalPaths', 'testReentrantStopDuringResumeCleansExactlyOnce',
    'testProductionAdaptersRejectAllCallbacksAfterStop', 'testProductionAdaptersForwardOneTerminalEvent',
    'testProductionResponseReentrantStopCancelsDisposition', 'testProductionAdaptersDoNotConvertFailureIntoSuccess',
    'testCallbackCanWaitForCrossThreadStopWithoutDeadlock', 'testTerminalCanWaitForCrossThreadStopWithoutDeadlock',
    'testFactoryCanWaitForCrossThreadStopWithoutDeadlock', 'testResumeCanWaitForCrossThreadStopWithoutDeadlock',
    'testCompletionDefersTerminalUntilAdmittedCallbackReturns', 'testStopSuppressesQueuedTerminalBeforeItIsAdmitted',
    'testCompletionDuringFactoryCancelsUnresumedResource', 'testCancelledTerminalCaptureIsDestroyedOutsideStateLock',
    'testProductionOAuthDropsDelayedFailureAfterStop', 'testProductionOAuthDropsDelayedSuccessAfterStop',
    'testProductionOAuthForwardsDelayedFailureExactlyOnce', 'testProductionOAuthMissingProviderRespectsTerminalAndCancellation',
}
actual_tests = re.findall(r'func (test\w+)\(', tests.read_text())
assert required_tests <= set(actual_tests), required_tests - set(actual_tests)
assert len(actual_tests) == len(set(actual_tests)), 'duplicate XCTest names'
print(f'PASS: {len(actual_tests)} XCTest declarations present (NOT executed by static check)')
print('Production source SHA256:',hashlib.sha256(FILE.read_bytes()).hexdigest())
if args.static_only:
    print('STATIC ONLY: Swift compiler, XCTest, TSAN and device behavior not exercised.')
    raise SystemExit(0)
if not shutil.which('xcrun') or not shutil.which('swiftc'):
    print('UNAVAILABLE: macOS Swift/Xcode required; static checks are not compilation or XCTest.')
    raise SystemExit(2 if args.require_swift else 0)

def run(command):
    print('+', ' '.join(command), flush=True)
    subprocess.run(command,cwd=ROOT,check=True)
with tempfile.TemporaryDirectory(prefix='minis-protocol-lifetime-') as directory:
    temp=Path(directory); source=temp/'Sources/ProtocolLifetimeFixture'; testdir=temp/'Tests/ProtocolLifetimeFixtureTests'
    source.mkdir(parents=True); testdir.mkdir(parents=True)
    (temp/'Package.swift').write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "ProtocolLifetimeFixture", platforms: [.macOS(.v12)],
    targets: [.target(name: "ProtocolLifetimeFixture"),
              .testTarget(name: "ProtocolLifetimeFixtureTests", dependencies: ["ProtocolLifetimeFixture"])])
''')
    (source/'ProtocolLoadLifetime.swift').write_text('import Foundation\n'+helper)
    adapters=(ROOT/'scripts/ios15/tests/ProtocolAdapterDependencies.swift').read_text()
    adapters += (ROOT/'scripts/ios15/fixtures/NetworkRoutingDependencies.swift').read_text()
    # The actual private production classes are copied verbatim. Stubs only
    # supply unrelated logging/auth/body-patching dependencies, never lifecycle.
    adapters += '\n'.join(block for name,block in protocols)
    adapters += (ROOT/'scripts/ios15/tests/ProtocolAdapterProbes.swift').read_text()
    (source/'Adapters.swift').write_text(adapters)
    shutil.copyfile(tests, testdir/tests.name)
    cmd=['xcrun','swift','test','--package-path',str(temp),'-j','2']
    run(cmd)
    if args.thread_sanitizer: run(cmd+['--sanitize=thread'])
    sdk=subprocess.check_output(['xcrun','--sdk','iphoneos','--show-sdk-path'],text=True).strip()
    for mode in [[], ['-D','DEBUG']]:
        run(['xcrun','--sdk','iphoneos','swiftc','-swift-version','5','-typecheck','-target','arm64-apple-ios15.0','-sdk',sdk,*mode,
             str(source/'ProtocolLoadLifetime.swift'),str(source/'Adapters.swift')])
print('PASS: production XCTest fixtures and all three production adapters iOS15 typecheck. Live crash causality remains unverified.')
