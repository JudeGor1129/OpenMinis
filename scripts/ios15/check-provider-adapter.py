#!/usr/bin/env python3
"""Source checks + real production Swift/XCTest, never a mirrored implementation.

Local source checks do not execute Swift, exercise SwiftUI or verify networking.
Pass --require-swift in CI: an absent toolchain is exit 2, not test success.
"""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
p = argparse.ArgumentParser()
p.add_argument('--require-swift', action='store_true')
args = p.parse_args()

factory = (IOS/'Agent/Chat/AIChatViewModel+ProviderFactory.swift').read_text()
editor = (IOS/'Views/Providers/ProviderInstanceDetailView.swift').read_text()
provider = (IOS/'Providers/AgentProvider.swift').read_text()
compiler = (IOS/'Providers/ProviderAdapterCompiler.swift').read_text()
plain = (IOS/'Providers/LLMProviderFactory.swift').read_text()
project = (IOS/'Minis.xcodeproj/project.pbxproj').read_text()
checks = 0

def check(value, label):
    global checks
    if not value:
        raise AssertionError(label)
    checks += 1
    print('SOURCE PASS:', label)

check('AnthropicProvider(apiKey: "", model: entry.model' not in factory, 'no empty-key fallback in Agent factory')
check('UnavailableAgentProvider(model: entry.model, reason: .missingInstance)' in factory, 'missing instance fails locally')
check('UnavailableAgentProvider(model: entry.model, reason: .unsupportedType)' in factory, 'unsupported instance fails locally')
check('case .unsupported:\n            throw ProviderUnavailableError.unsupportedType' in plain, 'plain LLM rejects same unsupported case')
check('var newOverrides = entry.overrides\n        newOverrides.displayName = nil' in editor, 'editor preserves non-form request overrides, allows name reset')
check('var newOverrides = ModelOverrides()' not in editor, 'no empty rebuild on ordinary model save')
local = provider.split('struct UnavailableAgentProvider: AgentProvider {', 1)[1]
check('throw reason' in local and all(s not in local for s in ('URLSession','URLRequest','Keychain','AnthropicProvider','Task {')), 'unavailable provider has no transport or credential dependency')
check(all(s not in compiler for s in ('URLSession(', 'URLRequest(', 'KeychainHelper.', 'ProcessInfo.')), 'compiler is not wired to I/O')
for file in ('ProviderAdapterProfile.swift', 'ProviderAdapterCompiler.swift', 'ProviderAdapterBinding.swift', 'ProviderAdapterBindingStorage.swift', 'ProviderSnapshotPersistence.swift', 'ProviderAdapterRuntime.swift', 'ProviderAdapterDraft.swift', 'ProviderAdapterEditor.swift'):
    check(project.count(f'/* {file} in Sources */') == 2 and project.count(f'/* {file} */') == 3, file+' registered once in main target')

# Persistence policy source checks complement, but never replace, Swift tests.
storage = (IOS/'Providers/ProviderAdapterBindingStorage.swift').read_text()
db = (IOS/'Providers/ProviderConfigDB.swift').read_text()
binding = (IOS/'Providers/ProviderAdapterBinding.swift').read_text()
check('FOREIGN KEY' not in storage.split('static let createSQL', 1)[1].split('static let loadSQL', 1)[0], 'sidecar has no REPLACE-cascading FK')
check('guard current == expected' in storage and 'try oldBinding.resolve()' in storage and 'throw Failure.uneditableRecord' in storage, 'ordinary save rejects future or damaged current records')
check('sqlite3_column_type(s, 2) != SQLITE_NULL' in storage and 'sqlite3_column_bytes(s, 1) == 36' in storage, 'missing join and malformed token are distinguished')
check('try execute(db, rollbackDeleteSQL)' in storage and 'try? execute(db, rollbackDeleteSQL)' not in storage, 'rollback failure is not followed by blind RELEASE')
check('ProviderAdapterBindingStorage.ensureSchema(db: handle)' in db and 'adapterStorageReady' in db, 'actor initializes local storage even for current schema')
check('try requireSnapshotWrite(deleteInstanceRow(id: id))' in db and 'ProviderAdapterBindingStorage.deleteInstance(db: db, instanceID: id)' in db, 'explicit deletion uses atomic cleanup and bulkReplace honors failure')
check('snapshotSHA256 == Self.digest(snapshot)' in binding and 'unsupportedFields' in binding, 'snapshot integrity and unknown fields fail closed')
check(all(x not in binding + storage for x in ('URLSession(', 'URLRequest(', 'KeychainHelper.', 'ProcessInfo.')), 'snapshot storage has no network or credential lookup')
for name in ('ProviderAdapterCompilerTests.swift', 'ProviderAdapterBindingTests.swift', 'ProviderAdapterStorageTests.swift', 'ProviderAdapterDBIntegrationTests.swift', 'ProviderAdapterRuntimeTests.swift', 'ProviderAdapterRequestTests.swift'):
    check((IOS/'MinisTests'/name).is_file(), name + ' authored (execution reported separately)')

store = (IOS/'Providers/ProviderConfigStore.swift').read_text()
queue = (IOS/'Providers/ProviderSnapshotPersistence.swift').read_text()
bulk = db.split('    func bulkReplace(',1)[1].split('    /// Build a `ProviderConfig`',1)[0]
check('-> Bool' in bulk and 'committed = true' in bulk and '"COMMIT") == SQLITE_OK' in bulk, 'snapshot success requires checked COMMIT')
check('"BEGIN IMMEDIATE") == SQLITE_OK' in bulk and 'snapshotWritesBlocked = true' in bulk, 'failed begin and rollback cannot silently continue')
check(all('try '+name+'Checked()' in bulk for name in ('loadAllInstanceRows','loadAllEntryRows','loadAllGroupRows')), 'destructive snapshot requires complete table reads')
check('INSERT OR REPLACE INTO provider_instances' not in db and 'ON CONFLICT(id) DO UPDATE SET' in db, 'parent upsert never cascade-deletes unchanged children')
check('return bulkReplace(from: config)' in db, 'legacy migration returns actual commit result')
helper = store.split('    private func enqueuePersistence(',1)[1].split('    /// Diff `prior`',1)[0]
check(helper.index('guard await database.bulkReplace') < helper.index('bytes.write') < helper.index('}, afterCommit:'), 'DB commit precedes downgrade mirror and success callbacks')
check('lastSavedSnapshot = snapshot' in helper.split('}, afterCommit:',1)[1] and 'await Self.emitV3MarkDirty' in helper.split('}, afterCommit:',1)[1], 'DB-mode baseline and dirty emission only advance after commit')
check('await previous?.value' in queue and 'guard await commit() else' in queue and 'await afterCommit()' in queue, 'full save lifecycle is serial and failure-gated')
check(store.count('await db.bulkReplace(')==0 and store.count('await database.bulkReplace(')==1, 'local and inbound Store snapshots share one commit entry')
for name in ('ProviderSnapshotPersistenceTests.swift','ProviderSnapshotCommitTests.swift'):
    check((IOS/'MinisTests'/name).is_file(), name+' authored (not executed locally)')

# Error localization must not remove any previous catalog entries/translations.
catalog = json.loads((IOS/'Localizable.xcstrings').read_text())
for key in ('The selected provider no longer exists. Choose another provider.', 'This provider type is not supported by this version of Minis.'):
    check(all(catalog['strings'][key]['localizations'][lang]['stringUnit']['state'] == 'translated' for lang in ('zh-Hans','zh-Hant')), key+' bilingual')
runtime = (IOS/'Providers/ProviderAdapterRuntime.swift').read_text()
wire = (IOS/'Providers/OpenAI/OpenAIProvider.swift').read_text()
models = (IOS/'Providers/OpenAI/OpenAIModelsAPI.swift').read_text().split('static func fetchAdapterModels(',1)[1].split('// MARK:',1)[0]
form = (IOS/'Views/Providers/ProviderAdapterEditor.swift').read_text()
draft = (IOS/'Providers/ProviderAdapterDraft.swift').read_text()
setup = (IOS/'Views/Providers/AddProviderView.swift').read_text()
check('case customAdapter' in (IOS/'Providers/ProviderTypes.swift').read_text(), 'separate provider type, never inferred from base URL')
check('try await makeAdapterProvider(instance: instance, entry: entry)' in plain and factory.count('try await LLMProviderFactory.makeAdapterProvider(instance: instance, entry: entry)') == 2, 'LLM, Agent and title builders use the same adapter creator')
resolver = plain.split('static func adapterRuntime(for',1)[1].split('static func makeAdapterProvider',1)[0]
check('instance.providerType == .customAdapter' in resolver and 'return nil' not in resolver and 'try await db.adapterBindingIfPresent' in resolver and 'binding.resolve()' in resolver, 'type and local snapshot required before credentials')
check('kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly' in store and 'local-adapter-v1' in store and 'ProviderKeychainHelper.adapterKey(' in plain, 'device-only key slot')
check('guard let database = db' in helper and 'newAdapter: newAdapter' in helper and 'if !succeeded { ProviderKeychainHelper.deleteAdapterKey' in store, 'initial binding participates in queued commit; failed commit compensates key')
check(bulk.index('if let newAdapter') < bulk.index('saveAdapterBinding(') < bulk.index('"COMMIT"'), 'binding written before commit')
check('readRecord(db:' in storage and 'else { return nil }' in storage.split('private static func readRecord',1)[1] and 'throw Failure.missingInstance' in storage, 'absent LEFT JOIN slot differs from missing parent')
check(wire.count('try adapterRuntime.apply(to:') == wire.count('try adapterRuntime.applyBodyDefaults(') == 3, 'both protocols and agent apply headers and defaults')
check(wire.count('try adapterRuntime?.validateOverrides(headers: extraHeaders, body: chatExtraBody)') == 2 and 'try validateContent(body)' in runtime, 'protected extras checked and final tool rules enforced')
check(wire.count('throw ProviderAdapterRuntimeError.unsupportedOperation') >= 4 and 'absoluteEndpointOverride == nil' in wire, 'passthrough, media and per-call URL overrides rejected')
check('completionHandler(nil)' in runtime and 'ProviderAdapterRedirectBlocker()' in wire and 'ProviderAdapterRedirectBlocker()' in models, 'redirect blocking installed on inference and discovery sessions')
check('config.httpCookieStorage = nil' in wire and 'config.httpCookieStorage = nil' in models and 'httpShouldHandleCookies = false' in runtime, 'cookie handling disabled')
check('OpenAIModelsCache' not in models and 'modelsRequest(credential:' in models and 'limit = 4 * 1024 * 1024' in models, 'explicit discovery endpoint, isolated cache and size bound')
check('ProviderAdapterFields(draft:' in setup and 'ProviderAdapterEditor(instance:' in editor and 'try await db.saveAdapterBinding' in form, 'add and edit UI connected')
check('origin = old.origin' in draft and 'lockedOrigin: record.binding != nil' in form and 'destination.origin == draft.origin' in form, 'existing server locked on reset and save')
exporter=draft.split('func exportTemplateData()',1)[1].split('mutating func importTemplate',1)[0]
importer=draft.split('mutating func importTemplate',1)[1].split('func makeBinding()',1)[0]
check('headers: [:]' in exporter and 'Self.portableDefaults(source.bodyDefaults)' in exporter and 'basePath: verified.destination.basePath' in exporter and 'verified.destination.origin' not in exporter, 'export omits origin, credentials, headers and free text')
check('templateVersion' in importer and 'headers.isEmpty' in importer and 'defaults.values.allSatisfy' in importer and 'ProviderAdapterDestination(origin: origin' in importer, 'import is versioned, bounded and keeps local server')
check('replacement.isEmpty' in form and 'ProviderKeychainHelper.adapterKey(instanceId: instance.id)' in form and '(try? ProviderAdapterDraft(binding: saved)) != draft' in form, 'diagnostic requires saved configuration and saved key')
check('body.removeValue(forKey: "max_completion_tokens")' in models and 'body["max_tokens"] = 1' in models and 'body["max_output_tokens"] = 1' in models, 'diagnostic caps output after applying profile defaults')
keys=set(re.findall(r'AppLocalized\("([^"\n]+)"',runtime+draft+form))
check(all(all(lang in catalog['strings'].get(key,{}).get('localizations',{}) for lang in ('zh-Hans','zh-Hant')) for key in keys), 'runtime, draft and editor translations exist')
print(f'SOURCE RESULT: {checks} checks passed. This is not Swift execution.')

print('RUNNING literal production SQLite regressions', flush=True)
subprocess.run([sys.executable, str(ROOT/'scripts/ios15/test-provider-adapter-storage-sql.py')], check=True, cwd=ROOT)

if not shutil.which('swift'):
    print('UNAVAILABLE: Swift/XCTest not executed; this host has no Swift toolchain.')
    raise SystemExit(2 if args.require_swift else 0)

with tempfile.TemporaryDirectory(prefix='minis-adapter-fixtures-') as directory:
    package = Path(directory)
    source = package/'Sources/Minis'
    tests = package/'Tests/MinisTests'
    source.mkdir(parents=True)
    tests.mkdir(parents=True)
    (package/'Package.swift').write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "MinisAdapterFixtures", platforms: [.macOS(.v12)],
    targets: [.target(name: "Minis", linkerSettings: [.linkedLibrary("sqlite3")]), .testTarget(name: "MinisTests", dependencies: ["Minis"])])
''')
    for file in ('ProviderAdapterProfile.swift', 'ProviderAdapterCompiler.swift', 'ProviderAdapterBinding.swift', 'ProviderAdapterBindingStorage.swift', 'ProviderSnapshotPersistence.swift', 'ProviderAdapterRuntime.swift', 'ProviderAdapterDraft.swift', 'AgentProvider.swift'):
        shutil.copyfile(IOS/'Providers'/file, source/file)
    # Dependency-only stand-ins. The production AgentProvider protocol, clamping
    # wrapper, rejection provider and adapter compiler are compiled unchanged.
    (source/'Dependencies.swift').write_text('''import Foundation
func AppLocalized(_ text: String) -> String { text }
struct LLMUsage {}
struct LLMModel {
    var catalogMaxThinkingLevel: ThinkingLevel = .max
    static let gpt4oMini = LLMModel()
}
enum ThinkingLevel: Int, Comparable {
    case off, low, medium, high, max
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
''')
    for name in ('ProviderAdapterCompilerTests.swift', 'ProviderAdapterBindingTests.swift', 'ProviderAdapterStorageTests.swift', 'ProviderSnapshotPersistenceTests.swift', 'ProviderAdapterRuntimeTests.swift'):
        shutil.copyfile(IOS/'MinisTests'/name, tests/name)
    for configuration in ('debug','release'):
        print('RUNNING production Swift/XCTest:', configuration, flush=True)
        subprocess.run(['swift','test','--package-path',str(package),'-c',configuration,'--jobs','2'],check=True,cwd=ROOT)
print('SWIFT RESULT: production fixtures passed in Debug and Release; not full App typecheck.')
