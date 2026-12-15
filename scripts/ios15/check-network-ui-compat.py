#!/usr/bin/env python3
"""Source contracts for the iOS 15 Network and AlwaysOn build fixes."""
from pathlib import Path
import argparse
import re
import shutil
import subprocess
import sys
import tempfile
ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()
def src(path): return (ROOT / path).read_text()
def require(ok, label):
    assert ok, label
    print('PASS:', label)
config = src('src/ios/Agent/Network/NetworkConfigFields.swift')
for name in ('normalize', 'validate', 'proxyId', 'status', 'normalizeExitNode', 'validateExitNode'):
    require(re.search(r'@MainActor\s+(?:private\s+)?(?:static\s+)?func\s+' + name + r'\b', config) is not None,
            name + ' reads main-actor network settings')
require('NetworkSettings.load()' not in config and 'NetworkHub.shared.settings.proxies' in config,
        'route/config readers use the protected-data-gated hub state')
node = src('src/ios/Agent/Network/TailscaleNode.swift')
hub = src('src/ios/Agent/Network/NetworkHub.swift')
debug = src('src/ios/Agent/Network/DebugRPCTailscale.swift')
require('func start(authKey: String?, hostname: String, controlURL: String)' in node
        and 'NetworkSettings.load()' not in node and 'acceptRoutesSetting' not in node,
        'node start consumes one hub settings snapshot')
require('controlURL: s.controlURL' in hub and 'try node.setAcceptRoutes(s.acceptRoutes)' in hub,
        'hub passes control server and applies subnet routes')
require('controlURL: controlURL' in debug and 'try NetworkKeychain.setPassword' in debug
        and 'try TailscaleNode.shared.setAcceptRoutes(acceptRoutes)' in debug,
        'debug RPC follows start contract and preserves subnet-route settings')
require('settingsAvailable, ProtectedDataGate.isAvailable' in hub
        and 'restoreProxyPassword' in hub and 'settings.proxies.contains(proxy)' in hub
        and 'try NetworkKeychain.setPassword' in hub and 'try NetworkKeychain.remove' in hub,
        'proxy writes guard protected settings and roll back credentials on failure')
config_fields = src('src/ios/Agent/Network/NetworkConfigFields.swift')
require('guard NetworkHub.shared.deleteProxy(id) else' in config_fields
        and 'guard NetworkHub.shared.saveProxy(candidate, password: nil) else' in config_fields,
        'config collection propagates proxy persistence failures')
view = src('src/ios/Agent/Network/NetworkSettingsView.swift')
require('import UIKit' in view and view.count('UIPasteboard.general.string =') == 2
        and 'Pasteboard.string' not in view, 'UI copy actions use UIKit pasteboard')
require('private struct NetworkIcon: View' in view and 'NetworkIcon(symbol:' in view
        and '.fontWeight(' not in view, 'network icon exists and fonts are iOS 15 compatible')
require('try NetworkKeychain.password(for: proxy.id) ?? ""' in view
        and 'passwordLoadError != nil' in view
        and 'if hub.saveProxy(edited(), password: password) { dismiss() }' in view,
        'Keychain read failures block empty-password saves')
badges = src('src/ios/Agent/Network/NetworkStatusBadges.swift')
require('try NetworkKeychain.password(for: proxyID)' in badges and '}.value ?? ""' in badges,
        'proxy probe unwraps optional password and catches Keychain errors')
body = badges.split('var body: some View {', 1)[1].split('private func row', 1)[0]
require('if #available(iOS 16.0, *)' in body and body.index('if #available') < body.index('ViewThatFits')
        and 'ScrollView(.horizontal' in body, 'ViewThatFits is guarded with iOS 15 scroll fallback')
always = src('src/ios/Views/Chat/AlwaysOnOverlay.swift')
keep = src('src/ios/Agent/Chat/ChatLifecycleSupport.swift')
require('@MainActor\nstruct AlwaysOnOverlayView' in always and 'SoulStore.cachedMetadata' in always
        and 'SoulDiag' not in always, 'AlwaysOn reads production SoulStore metadata cache')
require('private func refresh(reason: String)' not in keep and 'func refresh(reason: String)' in keep,
        'screen-awake arbiter exposes its intended refresh operation')
print('PASS: Network/AlwaysOn iOS 15 compile-regression source contracts')

# Compile the real proxy persistence methods, unchanged, against deterministic
# Foundation mocks. This is not an iOS Keychain, disk, network, or UI test.
start = '    // MARK: - Proxies\n'
end = '    /// [FIX-261019-30] Keeps'
assert hub.count(start) == hub.count(end) == 1
methods = hub.split(start, 1)[1].split(end, 1)[0]
names = re.findall(r'(?m)^\s*(?:(?:private|fileprivate|internal|public)\s+)?func\s+(\w+)\s*\(', methods)
assert names == ['saveProxy', 'deleteProxy', 'restoreProxyPassword'], names
fixture = src('scripts/ios15/tests/NetworkProxyPersistenceTests.swift')
slot = '    // __PRODUCTION_PROXY_METHODS__'
assert fixture.count(slot) == 1
expanded = fixture.replace(slot, methods, 1)
print('PASS: real proxy persistence methods injected verbatim')
if sys.platform != 'darwin' or shutil.which('xcrun') is None:
    message = 'UNAVAILABLE: macOS Swift fixture; no production-method execution or iOS test claimed'
    if args.require_swift:
        raise SystemExit(message)
    print(message)
else:
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    compiler = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--find', 'swiftc'], text=True).strip()
    with tempfile.TemporaryDirectory(prefix='network-proxy-fixture-') as directory:
        work = Path(directory)
        swift = work / 'NetworkProxyPersistenceTests.swift'
        binary = work / 'network-proxy-tests'
        swift.write_text(expanded)
        subprocess.run([compiler, '-swift-version', '5', '-parse-as-library', '-Onone',
                        '-sdk', sdk, '-module-cache-path', str(work / 'cache'),
                        str(swift), '-o', str(binary)], check=True, timeout=120)
        result = subprocess.run([str(binary)], capture_output=True, text=True, check=True, timeout=30)
        lines = result.stdout.splitlines()
        assert not result.stderr and len(lines) == 39 and len(set(lines)) == len(lines)
        assert lines[-1] == 'PASS network_proxy_persistence_complete'
        assert all(re.fullmatch(r'PASS [A-Za-z0-9_.-]+', line) for line in lines)
        print(result.stdout, end='')
        print('PASS: 38 real proxy-method assertions (mocked persistence, not an iOS runtime test)')
