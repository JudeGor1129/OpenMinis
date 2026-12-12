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
    # Every inherited test and privilege/lock file remains byte-identical.
    paths=subprocess.check_output(['git','ls-tree','-r','--name-only',BASE],cwd=ROOT,text=True).splitlines()
    keep=[p for p in paths if p.startswith(('src/ios/MinisTests/','scripts/ios15/tests/')) or p in ('deps/ish-patches/apply-getcpu.py','deps/ish-patches/apply-procfs.py','deps/aot/images.lock.json','src/ios/Minis.entitlements','tools/privileged-helper/TrollStoreApp.extra.entitlements','scripts/ios15/package-trollstore.sh','scripts/ios15/check-ish-getcpu.py','scripts/ios15/check-ish-procfs.py')]
    for p in keep: assert (ROOT/p).read_bytes()==base(p), 'inherited drift: '+p
    catalog=json.loads((ROOT/'src/ios/Localizable.xcstrings').read_text()); orig=json.loads(base('src/ios/Localizable.xcstrings'))
    for k,v in orig['strings'].items(): assert catalog['strings'][k]==v, k
    for key in re.findall(r'return "(Runtime JIT[^"\n]+)"',STATUS.read_text()): assert key in catalog['strings'],key
    try:
        import tree_sitter, tree_sitter_swift
    except ImportError: print('UNAVAILABLE: optional Swift grammar parser')
    else:
        parser=tree_sitter.Parser(tree_sitter.Language(tree_sitter_swift.language()))
        for p in (STATUS,VIEW,TEST): assert not parser.parse(p.read_bytes()).root_node.has_error, 'Swift grammar: '+str(p)
        print('PASS: Swift grammar only, not typecheck')
    print('PASS: App startup/getter/setter/UI contracts, localization preservation, '+str(len(keep))+' inherited test/privilege files unchanged')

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
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('--require-swift',action='store_true'); args=p.parse_args()
    source_checks(); permission_test(); raise SystemExit(swift_tests(args.require_swift))
