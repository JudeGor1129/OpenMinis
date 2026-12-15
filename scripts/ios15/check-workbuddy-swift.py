#!/usr/bin/env python3
"""Run production WorkBuddy parsers/presenter and type-check the seven iOS sources.

Uses only synthetic fixtures and build-time stubs for unrelated application
services. No Keychain methods, network requests, or account operations execute.
The portable source gate runs even without Swift; it is NOT a compiler/test substitute.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
args = parser.parse_args()
# Routed helpers still read actor-owned OAuth/config state after the network
# scope wrapper is entered. They must not lose the entry point's isolation.
models_source = (IOS/'Providers/WorkBuddy/WorkBuddyModelsAPI.swift').read_text()
for helper in ('fetchModelsRouted', 'fetchGlobalModelsRouted'):
    assert re.search(r'@MainActor\s+private static func ' + helper + r'\(', models_source), helper + ' lost MainActor isolation'
print('PASS: both routed WorkBuddy catalog helpers retain MainActor isolation')
subprocess.run([sys.executable, str(ROOT/'scripts/ios15/check-workbuddy-checkin-ui.py')], check=True)
# The normal CI entry must execute the complete OpenAI/Global wire fixture, not
# only the parser/presenter package below. Preserve optional-host skip semantics
# and propagate strict missing-toolchain / compile / test failures unchanged.
wire_command = [sys.executable, str(ROOT/'scripts/ios15/check-workbuddy-wire.py')]
if args.require_swift:
    wire_command.append('--require-swift')
wire_result = subprocess.run(wire_command, cwd=ROOT)
if wire_result.returncode:
    raise SystemExit(wire_result.returncode if wire_result.returncode > 0 else 1)
if not shutil.which('swiftc') or not shutil.which('xcrun'):
    print('UNAVAILABLE: macOS Swift/Xcode is needed for production WorkBuddy XCTest execution (including the check-in presenter) and iOS 15 type-checking. Portable source checks do not execute Swift.')
    raise SystemExit(2 if args.require_swift else 0)

# Stubs describe dependencies only, never copy the logic being tested.
stubs = '''import Foundation
import Combine
func AppLocalized(_ text: String) -> String { text }
enum ProviderType { case workBuddy, workBuddyGlobal }
struct ProviderInstance {
    let id: String
    var isEnabled: Bool = true
    var credentialType: ProviderCredential = .oauth
    var customBaseURL: String? = nil
    let providerType: ProviderType = .workBuddyGlobal
}
enum ProviderCredential { case apiKey, oauth }
enum ProviderKeychainHelper { static func notifyAuthChanged(instanceId: String) {} }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances: [ProviderInstance] = []
    func instance(for id: String) -> ProviderInstance? { instances.first { $0.id == id } }
}
struct ModelModality: OptionSet, Equatable {
    let rawValue: Int
    static let textInput = Self(rawValue: 1)
    static let textOutput = Self(rawValue: 2)
    static let imageInput = Self(rawValue: 4)
    static let textOnly: Self = [.textInput, .textOutput]
}
struct LLMModel {
    let id: String; let displayName: String; let provider: String
    let modalityOverride: ModelModality?; let contextWindow: Int?; let maxOutputTokens: Int?
    let supportsReasoning: Bool?; let interleavedReasoningField: String?
}
'''
ui_stubs = '''import SwiftUI
import UIKit
import Combine
@MainActor final class SessionLockStore: ObservableObject {
    static let shared = SessionLockStore()
    @Published var appIsLocked = false
    var showPrivacyScreen = false
}
@MainActor struct MinisNavigationContainer<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View { NavigationView { content } }
}
'''
stubs += (ROOT/'scripts/ios15/fixtures/NetworkRoutingDependencies.swift').read_text()

# The real XCTest runner auto-discovers every test, including presenter tests.
methods = re.findall(r'^\s+func (test\w+)\(', (IOS/'MinisTests/WorkBuddyTests.swift').read_text(), re.M)
core = [str(IOS/'Providers/WorkBuddy'/(x+'.swift')) for x in
        ['WorkBuddyOAuthManager','WorkBuddyGlobalOAuthManager','WorkBuddyCredits','WorkBuddyModelsAPI']]
# Compile the real global transport too.
# Compile the actual descriptor and adapters too: they use a distinct
# ProviderKind enum and cannot be substituted by the app ProviderType stub.
core += [str(IOS/'Providers/Quota'/(x+'.swift')) for x in ['QuotaModels','QuotaRules','QuotaAdapters']]
ui = [str(IOS/'Providers/WorkBuddy/WorkBuddyCreditStore.swift')]
ui += [str(IOS/'Views/Providers'/(x+'.swift')) for x in ['WorkBuddyLoginSheet','WorkBuddyCreditsSection']]
def run(command, **kwargs):
    print('+', ' '.join(str(x) for x in command), flush=True)
    subprocess.run(command, check=True, cwd=ROOT, **kwargs)
with tempfile.TemporaryDirectory(prefix='minis-workbuddy-fixtures-') as directory:
    temp = Path(directory)
    dependencies = temp/'Dependencies.swift'
    dependencies.write_text(stubs)
    ui_dependencies = temp/'UIDependencies.swift'
    ui_dependencies.write_text(ui_stubs)
    # SwiftPM supplies the real XCTest runner and automatic discovery. There
    # are no package dependencies to download and no production code is rewritten.
    package = temp/'fixture-package'
    source = package/'Sources/Minis'
    tests = package/'Tests/MinisTests'
    source.mkdir(parents=True)
    tests.mkdir(parents=True)
    (package/'Package.swift').write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "WorkBuddyFixtures", platforms: [.macOS(.v12)],
    targets: [.target(name: "Minis"), .testTarget(name: "MinisTests", dependencies: ["Minis"])])
''')
    (source/'Dependencies.swift').write_text(stubs)
    for path in core:
        shutil.copyfile(path, source/Path(path).name)
    shutil.copyfile(IOS/'MinisTests/WorkBuddyTests.swift', tests/'WorkBuddyTests.swift')
    run(['xcrun','swift','test','--package-path',str(package),'-j','2'])
    # Existing standalone provider guards must continue to pass as well.
    for name in ['CatalogRefreshTriggerTests','VoiceCapabilityProbeTests','SupportsReasoningDefaultsTests']:
        run(['xcrun','swift',str(IOS/'MinisTests/Standalone'/(name+'.swift'))])
    sdk = subprocess.check_output(['xcrun','--sdk','iphoneos','--show-sdk-path'],text=True).strip()
    run(['xcrun','--sdk','iphoneos','swiftc','-swift-version','5','-typecheck',
         '-target','arm64-apple-ios15.0','-sdk',sdk,'-module-name','WorkBuddyCompileFixture',
         str(dependencies),str(ui_dependencies),*core,*ui])
print(f'PASS: {len(methods)} production XCTest fixtures (including the check-in presenter), all seven WorkBuddy sources and the three quota production files type-check for iOS 15. Full app linking and device behavior remain separate.')
