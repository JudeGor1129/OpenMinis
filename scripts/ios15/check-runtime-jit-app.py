#!/usr/bin/env python3
"""Source gates + real permission C fixture; Swift execution is explicitly separate."""
import argparse, hashlib, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
BASE='9bbbaf2f7776582200bba7fe580b8bcfed348020'
STATUS=ROOT/'src/ios/iSH/RuntimeJITStatus.swift'
VIEW=ROOT/'src/ios/Views/Rootfs/RuntimeJITSettingsView.swift'
TEST=ROOT/'scripts/ios15/tests/RuntimeJITStatusTests.swift'

def base(rel): return subprocess.check_output(['git','show',BASE+':'+rel],cwd=ROOT)
def between(text,start,end): return text.split(start,1)[1].split(end,1)[0]

# Exact reviewed 8a61cd5 source-overlay upgrade; not an inherited-file whitelist.
# Every other inherited fixture/privilege byte still compares against BASE below.
ISH_UPGRADE_PIN='8a61cd5d3a6e226d6a56cfd556123b8658225f69'
ISH_UPGRADE_SHA={
    # Recorder run28, ABI bd14aa62 (independently checked in check-aojit-116-compat.py).
    'deps/aot/images.lock.json': '76410bb20e28d00359989a32d10b1f734ab1d2ee8a1d22e4327eef5ac940e99b',
    'deps/ish-patches/apply-getcpu.py': 'd8f42a88f8ea35003adc278b004745f8b6e2175efda5fd2d7f1ab5b494a31cdc',
    'deps/ish-patches/apply-procfs.py': '69ca28da17c18b8f8e95619bcd6d29cc78007b0a4b144558208815e8d945c697',
    'deps/ish-patches/apply-runtime-jit.py': 'fa9419f1651c3ab5c47fa28ef2678ff1ef48565790a9bed040b7dd5f4569b8bd',
    'deps/ish-patches/runtime-jit/minis_runtime_jit.inc': '3c2a1371a13e2ae68e4b507eb39844257002111cb465e175954cb461d0bd30f0',
    'deps/ish-patches/runtime-jit/minis_jit_dispatch.inc': '52f2449ef860887c91ea29b0f38576675baaad721cb8f1f81b8ebe03da243171',
    'deps/ish-patches/runtime-jit/minis_jit_recycle.inc': '37358562849eb4ad53c90cecbb6da4529eb970f605bf99411daaabcce937773e',
    'deps/ish-patches/runtime-jit/minis_runtime_jit.h': 'd0743965f665a0339a4f8c34d76dce00d27f50fe1c9dc5385ebad06afea422e6',
    'scripts/ios15/check-ish-procfs.py': '80c2866a15fdb4337fdab8873e6db3ba0105671ff48995d5c0d1ea5995875796',
}

def upgrade_checks(source=None):
    import importlib.util
    for relative,digest in ISH_UPGRADE_SHA.items():
        assert hashlib.sha256((ROOT/relative).read_bytes()).hexdigest()==digest, 'unreviewed iSH upgrade drift: '+relative
    spec=importlib.util.spec_from_file_location('reviewed_runtime_upgrade',ROOT/'deps/ish-patches/apply-runtime-jit.py')
    overlay=importlib.util.module_from_spec(spec); spec.loader.exec_module(overlay)
    assert overlay.PIN==overlay.GET.PIN==overlay.PROC.PIN==ISH_UPGRADE_PIN
    assert overlay.JIT_SHA=='be2c737e4ecdc9e1e1548af30a93a63296d88972c930bacad50e0430c6fea4e5'
    assert len(overlay.PROC.BASE_SHA)==15 and len(overlay.GET.CHANGES)==3
    assert 'region_full' in overlay.ALLOCATOR and 'MINIS_JIT' not in overlay.OLD_INIT
    if source is not None:
        # Real exact-pin source locks, staged/dirty checks and deterministic output
        # hashes; read-only. No PIN override or skipped upstream guards.
        result=overlay.apply(source,check=True)
        assert result['pin']==ISH_UPGRADE_PIN and result['changed_files']==0
        assert len(result['verified_files'])==25
        print('PASS: 25 exact upstream/support source locks verified read-only')
    else:
        print('NOT RUN: real iSH upgrade source locks (pass --ish-source); reviewed recipe hashes verified')

def source_checks():
    m=(ROOT/'src/ios/iSH/ISHKernel.m').read_text(); old=base('src/ios/iSH/ISHKernel.m').decode()
    assert between(m,'#pragma mark - AOJIT [T-ios-aojit]','#pragma mark - Runtime JIT')==between(old,'#pragma mark - AOJIT [T-ios-aojit]','+ (ISHKernel *)shared {')
    boot=between(m,'- (int)bootWithRootPath:', '// 3. Create device nodes')
    assert boot.index('[ISHKernel configureRuntimeJITForBoot]') < boot.index('become_first_process()')
    setter=between(m,'+ (void)setRuntimeJITRequested:', '+ (void)configureRuntimeJITForBoot')
    assert setter.index('[self prepareRuntimeJITForLaunch]') < setter.index('setBool:requested')
    assert 'minis_jit_configure(' not in setter and 'jit_control(' not in setter
    getter=between(m,'+ (NSDictionary<NSString *, NSNumber *> *)runtimeJITStatus', '+ (ISHKernel *)shared')
    assert 'minis_jit_get_status(&status)' in getter
    for forbidden in ('configureRuntimeJITForBoot]', 'dlsym(', 'getpid(', 'jit_describe(', 'bootWithRootPath:', 'executeCommand:', 'minis_jit_configure('): assert forbidden not in getter
    cfg=between(m,'+ (void)configureRuntimeJITForBoot', '+ (NSDictionary<NSString *, NSNumber *> *)runtimeJITStatus')
    assert 'BOOL permitted = NO' in cfg and 'TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST' in cfg
    assert 'MinisRuntimeJITMayMap(query, getpid())' in cfg and 'status.compiled == 1 && runtimeJITLaunchRequested' in cfg
    assert 'ptrace(' not in m and 'task_for_pid(' not in cfg
    app=(ROOT/'src/ios/MinisApp.swift').read_text()
    assert 'CrashSignalHandler.install()\n        // Freeze only the next-launch preference; no JIT initialization or mapping.\n        ISHKernel.prepareRuntimeJITForLaunch()' in app
    view=VIEW.read_text(); assert 'RuntimeJITSettingsSection()' in (ROOT/'src/ios/Views/Rootfs/RootfsManagementView.swift').read_text()
    for forbidden in ('Timer.', 'Task.detached', 'executeCommand', 'exit(', 'fatalError(', '.lineLimit(1)'): assert forbidden not in view
    assert '.disabled(!status.compiled && !requested)' in view
    assert '.onAppear { refresh() }' in view and '.onChange(of: scenePhase)' in view
    assert 'Runtime JIT on next launch' in view and 'execution is not verified' in STATUS.read_text()
    pbx=(ROOT/'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
    for name in ('RuntimeJITStatus.swift','RuntimeJITSettingsView.swift'):
        assert pbx.count('/* '+name+' in Sources */')==2
    # Freeze inherited tests and privilege/lock fixtures, normalizing only
    # the independently reviewed Claude backports below.
    paths=subprocess.check_output(['git','ls-tree','-r','--name-only',BASE],cwd=ROOT,text=True).splitlines()
    keep=[p for p in paths if p.startswith('src/ios/MinisTests/') or p.startswith('scripts/ios15/tests/') or p in ('deps/ish-patches/apply-getcpu.py','deps/ish-patches/apply-procfs.py','deps/aot/images.lock.json','src/ios/Minis.entitlements','tools/privileged-helper/TrollStoreApp.extra.entitlements','scripts/ios15/package-trollstore.sh','scripts/ios15/check-ish-getcpu.py','scripts/ios15/check-ish-procfs.py')]
    for p in keep:
        current=(ROOT/p).read_bytes()
        original=base(p)
        if p in ISH_UPGRADE_SHA:
            # Only this exact reviewed migration may differ from the old baseline.
            assert hashlib.sha256(current).hexdigest()==ISH_UPGRADE_SHA[p], 'inherited upgrade drift: '+p
            original=current
        if p=='src/ios/MinisTests/ContextPolicyTests.swift':
            # Preserve the previously reviewed context-cap/window coverage byte-for-byte.
            assert hashlib.sha256(current).hexdigest()=='4db0b6ecc9263756dc4f62088f8c709ce5bb32429cf46a9fbcd226e839181e0d', 'unreviewed ContextPolicyTests change'
            original=current
        if p=='src/ios/MinisTests/Standalone/ContextMeasureOutboundTests.swift':
            # Only the outbound prompt variable and removal of retired Skill hooks change.
            old=(b'          vm.contains("contextFixedTokens = fixedContextCache.measure(systemPrompt: userSystemPrompt, tools: tools)")\n'
                 b'          && vm.contains("var fixedContextCache = FixedContextTokenCache()")\n')
            new=(b'          vm.contains("contextFixedTokens = fixedContextCache.measure(systemPrompt: requestSystemPrompt, tools: tools)")\n'
                 b'          && vm.contains("var requestSystemPrompt = userSystemPrompt")\n'
                 b'          && vm.contains("systemPrompt: requestSystemPrompt,")\n'
                 b'          && !vm.contains("pendingContextSkill")\n'
                 b'          && !vm.contains("contextTriggeredFragment")\n'
                 b'          && vm.contains("var fixedContextCache = FixedContextTokenCache()")\n')
            expected = original.replace(old, new, 1)
            old_history = (b'          compaction.contains("let history = ContextSizeMeter.estimateTokens(effectiveAgentHistoryUncounted())")\n'
                           b'          && compaction.contains("ContextSizeMeter.calibrated(history + contextFixedTokens, ratio: ratio)")')
            new_history = (b'          compaction.contains("let history = cachedEffectiveHistoryTokenEstimate()")\n'
                           b'          && compaction.contains("let estimate = ContextSizeMeter.estimateTokens(effectiveAgentHistoryUncounted())")\n'
                           b'          && compaction.contains("ContextSizeMeter.calibrated(history + contextFixedTokens, ratio: ratio)")')
            assert expected.count(old_history) == 1, 'unexpected context history assertion baseline'
            expected = expected.replace(old_history, new_history, 1)
            old_seed = (b'    check("seeding replays one smoothed ratio per model",\n'
                        b'          compaction.contains("let seeded = ContextSizeMeter.replayCalibration(samples)"))')
            new_seed = (b'    check("seeding replays one smoothed ratio per model",\n'
                        b'          compaction.contains("let seeded = ContextSizeMeter.replayCalibration(samples + additionalSamples)")\n'
                        b'          && compaction.contains("includeVisibleMessages: Bool = true"))')
            assert expected.count(old_seed) == 1, 'unexpected calibration replay assertion baseline'
            expected = expected.replace(old_seed, new_seed, 1)
            # The revert contract remains the same; allow only its assertion to
            # avoid pinning an incidental explanatory comment between the call
            # and the measured-publication contract.
            old_revert = ('    check("…and after a revert", revertTail.contains("await loadSession()\\n        // [T-ctx-measure-outbound]")\n'
                          '          && revertTail.contains("publishMeasuredContextUsage()"))').encode()
            new_revert = ('    check("…and after a revert", revertTail.contains("await loadSession()")\n'
                          '          && revertTail.contains("publishMeasuredContextUsage()"))').encode()
            assert expected.count(old_revert) == 1
            expected = expected.replace(old_revert, new_revert, 1)
            old_window = b'.map { String(compaction[$0.upperBound...].prefix(3000)) } ?? ""'
            new_window = b'.map { String(compaction[$0.upperBound...].prefix(8_000)) } ?? ""'
            assert expected.count(old_window) == 1 and current == expected.replace(old_window, new_window, 1), 'unreviewed context measurement fixture drift'
            original=current
        elif p=='src/ios/MinisTests/SystemFileToolsTests.swift':
            # The RootHide path denial regression is part of the reviewed
            # dynamic-bootstrap safety change; keep all other inherited bytes frozen.
            old=b'        XCTAssertNil(AIChatViewModel.hostWriteDenial(for: "/var/mobile/Documents/test.txt", allowSystem: false))\n'
            new=(old
                 +b'        XCTAssertNotNil(AIChatViewModel.hostWriteDenial(for: "/var/containers/Bundle/Application/.jbroot-0123456789abcdef/usr/bin/dpkg", allowSystem: false))\n'
                 +b'        XCTAssertNotNil(AIChatViewModel.hostWriteDenial(for: "/var/mobile/Containers/Shared/AppGroup/.jbroot-0123456789abcdef/var/tmp/file", allowSystem: false))\n')
            assert original.count(old) == 1, 'unexpected SystemFileToolsTests baseline'
            expected = original.replace(old, new, 1)
            assert current == expected, 'unreviewed SystemFileToolsTests drift'
            original=current
        elif p=='src/ios/MinisTests/Standalone/ClaudeOAuthTokenRequestTests.swift':
            old=b'"claude-cli/2.1.280 (external, cli)"'
            new=b'"claude-cli/2.1.321 (external, cli)"'
            assert original.count(old)==1 and original.count(new)==0, 'unexpected base CLI fingerprint'
            original=original.replace(old,new,1)
        elif p=='src/ios/MinisTests/Standalone/ClaudeVersionParseTests.swift':
            old=b'resolver\'s off shape asks acceptsExplicitThinkingDisabled, not adaptive'
            new=b'resolver forwards per-model OFF intent'
            assert original.count(old)==1 and original.count(new)==0, 'unexpected Claude resolver assertion'
            original=original.replace(old,new,1)
            old=("// 69be65763 (no `thinking.type=disabled` for Claude 5+). One regex on the\n"
                 "// lowercased id drives three wire decisions:\n"
                 "//   * modelRejectsTemperature      — ≥ 4.6 drops `temperature`\n"
                 "//   * modelUsesAdaptiveThinking    — ≥ 4.6 sends `output_config.effort`\n"
                 "//   * modelAcceptsExplicitThinkingDisabled — 4.6 ≤ v < 5 ONLY\n"
                 "// so a parse miss silently sends the wrong body to a whole generation.\n").encode()
            new=("// 69be65763 (no literal `thinking.type=disabled` for most Claude 5+ models).\n"
                 "// The parsed version drives temperature, adaptive mode, explicit-disabled support,\n"
                 "// xhigh support, and the model-specific OFF encoding.\n").encode()
            assert original.count(old)==1, 'unexpected Claude parser-test header'
            original=original.replace(old,new,1)
            quote=bytes((92,34))
            old=b'return AnthropicProvider.modelAcceptsExplicitThinkingDisabled(modelId)\\n            ? ['+quote+b'disabled'+quote+b': true]'
            new=b'return AnthropicProvider.offThinking(for: modelId) == .omit\\n            ? [:]\\n            : ['+quote+b'disabled'+quote+b': true]'
            assert original.count(old)==1, 'unexpected Claude resolver contract in standalone test'
            original=original.replace(old,new,1)
        elif p=='src/ios/MinisTests/Standalone/ThinkingPassbackMatrixTests.swift':
            diff=subprocess.check_output(['git','diff','--unified=0',BASE,'--',p],cwd=ROOT,text=True)
            allowed=[(15,20),(184,211),(401,414),(457,458)]
            hunks=[]
            for header in (line for line in diff.splitlines() if line.startswith('@@ ')):
                old_range=header.split('@@',2)[1].strip().split()[0][1:].split(',')
                hunks.append((old_range[0],old_range[1] if len(old_range)>1 else '1'))
            assert hunks, 'expected bounded Claude thinking test hunks'
            for start,count in hunks:
                start=int(start); end=start+max(int(count or 1),1)-1
                assert any(start>=lo and end<=hi for lo,hi in allowed), f'unexpected thinking test edit lines {start}-{end}'
            assert b'wire: Sonnet 5.5 uses between_tools' in current and b'wire: Opus 5 uses adaptive + low effort' in current
            original=current
        elif p=='src/ios/MinisTests/Standalone/AOJITTests.swift':
            # The 1.16 AOJIT port moves catalog/probe/parser from the settings
            # view to Agent/ISH/AOJITCatalog.swift and updates the locked-pin
            # assertions. Permit only these reviewed test/comment hunks.
            diff=subprocess.check_output(['git','diff','--unified=0',BASE,'--',p],cwd=ROOT,text=True)
            allowed=[(2,2),(5,5),(11,15),(31,32),(36,40),(248,255),(276,280),(328,374),(463,470)]
            hunks=[]
            for header in (line for line in diff.splitlines() if line.startswith('@@ ')):
                old_range=header.split('@@',2)[1].strip().split()[0][1:].split(',')
                hunks.append((old_range[0],old_range[1] if len(old_range)>1 else '1'))
            assert hunks, 'expected bounded AOJIT 1.16 migration hunks'
            for start,count in hunks:
                start=int(start); end=start+max(int(count or 1),1)-1
                assert any(start>=lo and end<=hi for lo,hi in allowed), f'unexpected AOJIT test edit lines {start}-{end}'
            assert b'Agent/ISH/AOJITCatalog.swift' in current and b'recorder source and ABI' in current and b'default on' in current
            original=current
        elif p=='src/ios/MinisTests/Standalone/SupportsReasoningDefaultsTests.swift':
            # Pin only the exact customAdapter mirror, switch, strict-list and
            # source-guard updates; every other inherited byte remains frozen.
            deltas = [
                (b'workBuddyGlobal, unsupported }', b'workBuddyGlobal, customAdapter, unsupported }', 1),
                (b'workBuddyGlobal, .unsupported:', b'workBuddyGlobal, .customAdapter, .unsupported:', 2),
                (b'.workBuddyGlobal, .unsupported]', b'.workBuddyGlobal, .customAdapter, .unsupported]', 1),
                (b'the strict group includes Anthropic, Gemini, Antigravity, Copilot', b'the strict group includes Anthropic, Gemini, Antigravity, Copilot and customAdapter', 1),
            ]
            expected = original
            for prior, reviewed, count in deltas:
                assert expected.count(prior) == count, 'reasoning fixture baseline drift'
                expected = expected.replace(prior, reviewed)
            assert expected == current, 'unreviewed reasoning fixture change'
            original = current
        elif p=='src/ios/MinisTests/Standalone/VoiceCapabilityProbeTests.swift':
            # Pin the provider enum, non-voice switch, negatives and source guard.
            deltas = [
                (b'workBuddyGlobal, antigravity, unsupported', b'workBuddyGlobal, customAdapter, antigravity, unsupported', 1),
                (b'workBuddyGlobal, .unsupported:', b'workBuddyGlobal, .customAdapter, .unsupported:', 2),
                (b'.workBuddyGlobal, .unsupported]', b'.workBuddyGlobal, .customAdapter, .unsupported]', 1),
                (b'it rejects the five no-voice types together', b'it rejects the six no-voice types together', 1),
            ]
            expected = original
            for prior, reviewed, count in deltas:
                assert expected.count(prior) == count, 'voice fixture baseline drift'
                expected = expected.replace(prior, reviewed)
            assert expected == current, 'unreviewed voice fixture change'
            original = current
        elif p=='src/ios/MinisTests/Standalone/CatalogRefreshTriggerTests.swift':
            deltas = [
                (b'workBuddyGlobal, unsupported', b'workBuddyGlobal, customAdapter, unsupported', 1),
                (b'case .unsupported: return false', b'case .unsupported, .customAdapter: return false', 1),
                ('/// Whether `builtInModels` is non-empty — only Copilot is deliberately empty.\n    var hasBuiltInModels: Bool { self != .githubCopilot && self != .workBuddy && self != .workBuddyGlobal && self != .unsupported }'.encode(), '/// `customAdapter` discovers models from its immutable local profile, not OAuth.\n    var hasBuiltInModels: Bool { self != .githubCopilot && self != .workBuddy && self != .workBuddyGlobal && self != .customAdapter && self != .unsupported }'.encode(), 1),
                (b'exactly three types answer false (openAI, openAIResponses, unsupported)', b'exactly four types answer false (openAI, openAIResponses, customAdapter, unsupported)', 1),
                (b'["openAI", "openAIResponses", "unsupported"])// A type with NO built-in list must be able to discover, or its picker is empty.\nfor t in ProviderType.allCases where !t.hasBuiltInModels && t != .unsupported {', b'["customAdapter", "openAI", "openAIResponses", "unsupported"])\n// A network-backed type with NO built-in list must support OAuth discovery.\n// customAdapter is deliberately local-profile/API-key backed, not OAuth-backed.\nfor t in ProviderType.allCases where !t.hasBuiltInModels && t != .unsupported && t != .customAdapter {', 1),
            ]
            expected = original
            for prior, reviewed, count in deltas:
                assert expected.count(prior) == count, 'catalog fixture baseline drift'
                expected = expected.replace(prior, reviewed, count)
            assert expected == current, 'unreviewed catalog fixture change'
            original = current
        elif p=='src/ios/MinisTests/Standalone/ProviderDefaultModalityKeyTests.swift':
            deltas = [
                (b'workBuddyGlobal, unsupported', b'workBuddyGlobal, customAdapter, unsupported', 1),
                (b'        case .unsupported: return "Unsupported"', b'        case .customAdapter: return "Custom Adapter"\n        case .unsupported: return "Unsupported"', 1),
                (b'case .workBuddyGlobal: return .textOnly', b'case .workBuddyGlobal, .customAdapter: return .textOnly', 1),
                (b'case .unsupported: return nil', b'case .customAdapter, .unsupported: return nil', 1),
                (b't.defaultModality != .textOnly || t == .workBuddy || t == .workBuddyGlobal)', b't.defaultModality != .textOnly || t == .workBuddy || t == .workBuddyGlobal || t == .customAdapter)', 1),
                (b'[ProviderType.workBuddy, .workBuddyGlobal]', b'[ProviderType.workBuddy, .workBuddyGlobal, .customAdapter]', 1),
                (b'let expectsImage = t != .workBuddy && t != .workBuddyGlobal', b'let expectsImage = t != .workBuddy && t != .workBuddyGlobal && t != .customAdapter', 1),
                (b'"workBuddyGlobal", "unsupported"]\n            .filter { types.contains("case .\\($0): return .") || types.contains("case .\\($0):    return .") }', b'"workBuddyGlobal", "customAdapter", "unsupported"]\n            .filter { types.contains("case .\\($0): return .") || types.contains("case .\\($0):    return .") || ( $0 == "customAdapter" && types.contains("case .workBuddyGlobal, .customAdapter: return .textOnly")) }', 1),
                (b'it still answers all twelve cases', b'it still answers all thirteen cases', 1),
                (b'        12)\ncheck("the display names this test mirrors are unchanged"', b'        13)\ncheck("the display names this test mirrors are unchanged"', 1),
            ]
            expected = original
            for prior, reviewed, count in deltas:
                assert expected.count(prior) == count, 'modality fixture baseline drift'
                expected = expected.replace(prior, reviewed, count)
            assert expected == current, 'unreviewed modality fixture change'
            original = current
        elif p=='scripts/ios15/package-trollstore.sh':
            # Only the reviewed home-widget entitlement, packaging rule and install note may change.
            widget_deltas = [
                (b'      MinisShare.appex) ent=src/ios/ShareExtension/ShareExtension.entitlements ;;\n', b'      MinisShare.appex) ent=src/ios/ShareExtension/ShareExtension.entitlements ;;\n      AgentWidgetExtension.appex) ent=src/ios/AgentWidget/AgentWidget.entitlements ;;\n'),
                (b'The iOS 16.2 Live Activity extension is excluded. Apple Weather needs iOS 16+.', b'Home widgets require iOS 15. Live Activities require iOS 16.2+. Apple Weather needs iOS 16+.'),
                (b'find "$APP" -name embedded.mobileprovision -delete\n', b'find "$APP" -name embedded.mobileprovision -delete\nWIDGET="$APP/PlugIns/AgentWidgetExtension.appex"\n[[ -d "$WIDGET" && "$("$PLIST" -c \'Print :MinimumOSVersion\' "$WIDGET/Info.plist")" == 15.0 ]] || {\n  echo "error: missing iOS 15 home widget extension" >&2; exit 1;\n}\nfor bundle in "$APP" "$WIDGET"; do\n  executable="$bundle/$("$PLIST" -c \'Print :CFBundleExecutable\' "$bundle/Info.plist")"\n  xcrun otool -l "$executable" | awk \'\n    $1 == "cmd" { cmd = $2 }\n    $1 == "name" && $2 ~ /\\/(AppIntents|ActivityKit)\\.framework\\// && cmd != "LC_LOAD_WEAK_DYLIB" {\n      print "error: incompatible iOS 15 load command", cmd, $2; bad = 1\n    }\n    END { exit bad ? 1 : 0 }\'\ndone\n'),
            ]
            for prior, reviewed in widget_deltas:
                assert current.count(reviewed) == 1, 'widget packaging gate changed'
                current = current.replace(reviewed, prior, 1)
            head=b'cd "$(dirname "$0")/../.."\nRUNTIME_JIT="${MINIS_EXPERIMENTAL_RUNTIME_JIT:-0}"\ncase "$RUNTIME_JIT" in\n  0|1) ;;\n  *) echo \'error: MINIS_EXPERIMENTAL_RUNTIME_JIT must be 0 or 1\' >&2; exit 1 ;;\nesac\nJIT_SUFFIX=\'\'\nif [[ "$RUNTIME_JIT" == 1 ]]; then JIT_SUFFIX=\'-runtime-jit\'; fi\n'
            assert current.count(head)==1, 'unexpected JIT package mode block'
            current=current.replace(head,b'cd "$(dirname "$0")/../.."\n',1)
            new_ipa=b'IPA="$OUT/Minis-iOS15-TrollStore${JIT_SUFFIX}-test.ipa"\n'
            assert current.count(new_ipa)==1, 'unexpected JIT IPA filename'
            current=current.replace(new_ipa,b'IPA="$OUT/Minis-iOS15-TrollStore-test.ipa"\n',1)
            tail=b'''if [[ "$RUNTIME_JIT" == 1 ]]; then
  cat >> "$OUT/INSTALL-NOTES.txt" <<'JITNOTES'
This IPA was built with the experimental runtime JIT emitter enabled. This
build flag does not grant JIT permission. The App checks CS_DEBUGGED before
mapping executable memory; permission denial or initialization failure keeps
the existing AOJIT/interpreter fallback. The setting remains off by default;
JIT must be explicitly requested in Minis and is applied only on next launch.
A ready status/counters do not prove generated code was executed. No StikDebug
launch integration or automatic TrollStore permission grant is claimed here.
JITNOTES
else
  cat >> "$OUT/INSTALL-NOTES.txt" <<'NOJITNOTES'
This IPA was built without the experimental runtime JIT emitter. AOJIT and the
existing interpreter fallback remain available.
NOJITNOTES
fi
'''
            assert current.count(tail)==1, 'unexpected JIT package note block'
            current=current.replace(tail,b'',1)
        assert current==original, 'inherited drift: '+p
    catalog=json.loads((ROOT/'src/ios/Localizable.xcstrings').read_text()); orig=json.loads(base('src/ios/Localizable.xcstrings'))
    assert set(orig['strings']) <= set(catalog['strings']), 'localization catalog removed existing keys'
    for k,v in orig['strings'].items():
        now=catalog['strings'][k]
        for field,value in v.items():
            if field != 'localizations': assert now.get(field)==value, (k,field)
        for lang,loc in v.get('localizations',{}).items():
            actual=now.get('localizations',{}).get(lang)
            assert actual is not None, (k,lang,'existing localization removed')
            if (k,lang)==('%lld of them reused from another version by content','zh-Hans'):
                assert actual['stringUnit']['value']=='其中 %lld 个代码块因内容相同而复用了其他版本中的代码。', (k,lang)
            else: assert actual==loc, (k,lang,'existing localization changed')
    for key in re.findall(r'return "(Runtime JIT[^"\n]+)"',STATUS.read_text()): assert key in catalog['strings'],key
    try:
        import tree_sitter, tree_sitter_swift
    except ImportError: print('UNAVAILABLE: optional Swift grammar parser')
    else:
        parser=tree_sitter.Parser(tree_sitter.Language(tree_sitter_swift.language()))
        for p in (STATUS,VIEW,TEST): assert not parser.parse(p.read_bytes()).root_node.has_error, 'Swift grammar: '+str(p)
        print('PASS: Swift grammar only, not typecheck')
    print('PASS: App startup/getter/setter/UI contracts, localization preservation, '+str(len(keep))+' inherited test/privilege files preserved with exact reviewed deltas normalized')

def permission_test():
    with tempfile.TemporaryDirectory(prefix='minis-jit-permission-') as d:
        p=Path(d); src=p/'test.c'
        src.write_text('''#include <assert.h>
#include <string.h>
#include "MinisRuntimeJITPermission.h"
static int calls, result; static uint32_t flags;
static int query(pid_t pid, unsigned int op, void *data, size_t size) {
 assert(pid==123 && op==0 && size==sizeof(uint32_t)); calls++; memcpy(data,&flags,size); return result;
}
int main(void) {
 assert(!MinisRuntimeJITMayMap(NULL,123)); assert(!MinisRuntimeJITMayMap(query,0)); assert(!MinisRuntimeJITMayMap(query,-1)); assert(calls==0);
 for(unsigned i=0;i<32;i++) { flags=UINT32_C(1)<<i; assert(MinisRuntimeJITMayMap(query,123)==(i==28)); }
 flags=UINT32_MAX; result=-1; assert(!MinisRuntimeJITMayMap(query,123)); result=1; assert(!MinisRuntimeJITMayMap(query,123));
 result=0; flags=0; assert(!MinisRuntimeJITMayMap(query,123)); flags=0x10000000; assert(MinisRuntimeJITMayMap(query,123)); return 0;
}
''')
        for cc in ('gcc','clang'):
            assert shutil.which(cc)
            out=p/cc
            subprocess.run([cc,'-std=c11','-O2','-Wall','-Wextra','-Werror','-I'+str(ROOT/'src/ios/iSH'),str(src),'-o',str(out)],check=True,timeout=60)
            subprocess.run([out],check=True,timeout=10)
    print('PASS: actual permission helper in GCC/Clang; mocked csops, no host permission operation')

def swift_tests(required):
    if not shutil.which('swift') or not shutil.which('swiftc'):
        print('UNAVAILABLE: Swift/XCTest and iOS typecheck; not executed')
        return 2 if required else 0
    with tempfile.TemporaryDirectory(prefix='minis-runtime-jit-swift-') as d:
        p=Path(d); src=p/'Sources/RuntimeJITFixtures'; tests=p/'Tests/RuntimeJITFixturesTests'
        src.mkdir(parents=True); tests.mkdir(parents=True)
        (p/'Package.swift').write_text('// swift-tools-version: 5.9\nimport PackageDescription\nlet package = Package(name:"RuntimeJITFixtures", platforms:[.macOS(.v12)], targets:[.target(name:"RuntimeJITFixtures"), .testTarget(name:"RuntimeJITFixturesTests",dependencies:["RuntimeJITFixtures"])])\n')
        shutil.copyfile(STATUS,src/STATUS.name); shutil.copyfile(TEST,tests/TEST.name)
        for config in ('debug','release'):
            subprocess.run(['swift','test','--package-path',str(p),'-c',config,'-j','2'],check=True,timeout=300)
        if sys.platform=='darwin' and shutil.which('xcrun'):
            stub=p/'ISHKernelStub.swift'; stub.write_text('import Foundation\nenum ISHKernel { static func runtimeJITStatus()->[String:NSNumber] { [:] }; static func isRuntimeJITRequested()->Bool { false }; static func setRuntimeJITRequested(_ value:Bool) {} }\n')
            sdk=subprocess.check_output(['xcrun','--sdk','iphoneos','--show-sdk-path'],text=True).strip()
            subprocess.run(['xcrun','--sdk','iphoneos','swiftc','-swift-version','5','-typecheck','-target','arm64-apple-ios15.0','-sdk',sdk,str(STATUS),str(VIEW),str(stub)],check=True,timeout=120)
        else:
            print('UNAVAILABLE: iOS15 SwiftUI typecheck (requires Xcode)')
            if required:return 2
    return 0

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('--require-swift',action='store_true'); p.add_argument('--ish-source',type=Path); args=p.parse_args()
    upgrade_checks(args.ish_source); source_checks(); permission_test(); raise SystemExit(swift_tests(args.require_swift))
