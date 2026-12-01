#!/usr/bin/env python3
"""SHA-pinned, backed-up REA7 Ghidra JVM compatibility on ARM64 iSH.
No ownership/admission checks are bypassed. --apply changes installed REA;
--plan and --verify are read-only. Original files stay in .minis-ish-originals-v1.
"""
import argparse, hashlib, json, os, platform, tempfile, zipfile
from pathlib import Path
VERSION='7.0.0'
DEFAULT_ROOT=Path('/usr/local/lib/node_modules/rea-agents')
JDK=Path('/opt/ios-re-tools/liberica-25.0.5.1+5/jdk-25.0.5.1')
OVERLAY=Path('/opt/ios-re-tools/jdk25-module-overlay')
MODULES=('java.compiler','jdk.compiler','jdk.internal.opt')
HELPER_PATH='dist/ghidra/MinisIshJavaCompatibility.js'
PROTECTED=('process','providers','resources','domain')
PROTECTED_SHA='e4a8e25da72ec6555ad9e20003a4b5f0c0a351a08dea13cabb2aa3424b513ed1'
HASHES={
'dist/ghidra/GhidraJavaSelection.js':'b95cef88a4576d8981f1820147294504d204c5ed903e3db3a6f77b51a6fb6870',
'dist/ghidra/GhidraJavaProbe.js':'6e814fe02af1f45434fbcdbc0011e104f2ebe335114b1a2ac1d429ecfaa4cf4c',
'dist/ghidra/GhidraLauncher.js':'e246781183bf4926c481f4af7b5c5824727224dc3e3eebccdd6d2922794ee062',
'dist/ghidra/GhidraJavaLaunch.js':'30cbe13d5d6263fc052edcb971af3ace817c76d191bbb482b37dfb9ff29c8015',
'dist/cli-runtime/KunaAdmission-x0_pke9d.js':'6d74d7ad0056b8960819935c6e3bd5ae65a393b85610b5317832cf17203ad7ad',
'dist/cli-runtime/binary-Bz7oTVIk.js':'ea6f033abcffa97a9fe94b4ab8f09681b31def446a67eb526aa4e15779f2fc48'}
HELPER='''// Minis iSH compatibility v1; JVM flags only, never an ownership shim.
import { release } from "node:os";
import { lstatSync, realpathSync } from "node:fs";
const jdk = "/opt/ios-re-tools/liberica-25.0.5.1+5/jdk-25.0.5.1";
const overlay = "/opt/ios-re-tools/jdk25-module-overlay";
const modules = ["java.compiler", "jdk.compiler", "jdk.internal.opt"];
const isIsh = () => process.platform === "linux" && process.arch === "arm64" && /-ish(?:$|[-.])/.test(release());
export const minisIshJavaProbeTimeout = () => isIsh() ? 60000 : 5000;
const selected = (platform, javaHome) => platform === "linux" && isIsh() && javaHome !== undefined && realpathSync(javaHome) === jdk;
export const minisIshJavaOptions = (platform, javaHome) => selected(platform, javaHome) ? "-XX:-UseBlockZeroing -XX:TieredStopAtLevel=1" : "";
export const minisIshJavaModuleArguments = (platform, javaHome) => {
    if (!selected(platform, javaHome)) return [];
    for (const name of modules) {
        const path = `${overlay}/${name}`;
        if (lstatSync(path).isSymbolicLink() || !lstatSync(path).isDirectory() || realpathSync(path) !== path)
            throw new Error("Minis iSH compiler overlay is missing or not canonical");
    }
    // argv only: JDK_JAVA_OPTIONS can be expanded twice by the native launcher.
    return modules.map(name => `--patch-module=${name}=${overlay}/${name}`);
};
'''
def sha(data):return hashlib.sha256(data).hexdigest()
def one(s,old,new):
    if s.count(old)!=1:raise ValueError('missing/ambiguous anchor: '+repr(old[:100]))
    return s.replace(old,new,1)
def patched(relative,original):
    s=original.decode(); h='./' if '/ghidra/' in relative else '../ghidra/'
    header='import { minisIshJavaOptions, minisIshJavaProbeTimeout, minisIshJavaModuleArguments } from "'+h+'MinisIshJavaCompatibility.js";\n'
    if relative.endswith(('GhidraJavaSelection.js','KunaAdmission-x0_pke9d.js')):
        s=one(s,'JAVA_TOOL_OPTIONS: "",','JAVA_TOOL_OPTIONS: minisIshJavaOptions(platform, javaHome),')
    if relative.endswith('GhidraJavaProbe.js'):
        s=one(s,'timeoutMs: options.timeoutMs ?? 5000,','timeoutMs: options.timeoutMs ?? minisIshJavaProbeTimeout(),')
    if relative.endswith('KunaAdmission-x0_pke9d.js'):
        old='timeoutMs: options.timeoutMs ?? 5e3,\n\t\t\t\t\tdiagnosticBytes: JAVA_PROBE_MAX_OUTPUT_BYTES,'
        s=one(s,old,old.replace('5e3','minisIshJavaProbeTimeout()'))
    if relative.endswith(('GhidraLauncher.js','binary-Bz7oTVIk.js')):
        s=one(s,'ghidraHeadlessJavaOptions(paths.homeRoot, paths.tempRoot, platform)','ghidraHeadlessJavaOptions(paths.homeRoot, paths.tempRoot, platform, javaHome)')
        s=one(s,'ghidraHeadlessJavaOptions = (homeRoot, tempRoot, platform) =>','ghidraHeadlessJavaOptions = (homeRoot, tempRoot, platform, javaHome) =>')
        if relative.endswith('GhidraLauncher.js'):
            old='return { JDK_JAVA_OPTIONS: "", GHIDRA_HEADLESS_JAVA_OPTIONS: "" };'
        else:old='return {\n\t\t\t\tJDK_JAVA_OPTIONS: "",\n\t\t\t\tGHIDRA_HEADLESS_JAVA_OPTIONS: ""\n\t\t\t};'
        s=one(s,old,old.replace('JDK_JAVA_OPTIONS: ""','JAVA_TOOL_OPTIONS: minisIshJavaOptions(platform, javaHome), JDK_JAVA_OPTIONS: ""'))
    if relative.endswith(('GhidraJavaLaunch.js','binary-Bz7oTVIk.js')):
        s=one(s,'...vmArguments,','...minisIshJavaModuleArguments(options.platform, selectedJavaHome), ...vmArguments,')
    return (header+s).encode()
def safe_file(root,relative):
    p=root/relative
    if p.is_symlink() or not p.is_file() or not p.resolve().is_relative_to(root):raise ValueError('unsafe/missing file: '+relative)
    return p
def protected_digest(root):
    h=hashlib.sha256();files=sorted(p for d in PROTECTED for p in (root/'dist'/d).rglob('*.js'))
    for p in files:
        if p.is_symlink():raise ValueError('symlink protected module')
        h.update(p.relative_to(root/'dist').as_posix().encode()+b'\0'+p.read_bytes()+b'\0')
    return len(files),h.hexdigest()
def plan(root,hashes=None):
    root=Path(root).resolve(strict=True); pkg=json.loads(safe_file(root,'package.json').read_text())
    if pkg.get('name')!='rea-agents' or pkg.get('version')!=VERSION:raise ValueError('requires exact rea-agents@7.0.0')
    rows=[]
    for rel,digest in (HASHES if hashes is None else hashes).items():
        p=safe_file(root,rel);backup=root/'.minis-ish-originals-v1'/rel
        if backup.is_symlink() or not backup.resolve().is_relative_to(root):raise ValueError('unsafe backup')
        before=backup.read_bytes() if backup.exists() else p.read_bytes()
        if sha(before)!=digest:raise ValueError('original SHA-256 mismatch: '+rel)
        after=patched(rel,before);current=p.read_bytes()
        if current not in (before,after):raise ValueError('unrecognized REA changes: '+rel)
        rows.append((rel,before,after,current==after))
    h=root/HELPER_PATH
    if h.exists() and (h.is_symlink() or h.read_text()!=HELPER):raise ValueError('unrecognized helper')
    return root,rows
def verify_overlay(jdk=JDK,overlay=OVERLAY):
    records=[]
    for name in MODULES:
        directory=overlay/name
        if directory.is_symlink() or not directory.is_dir() or directory.resolve()!=directory:raise ValueError('unsafe/missing overlay: '+name)
        with zipfile.ZipFile(jdk/'jmods'/(name+'.jmod')) as z:
            expected={n[8:] for n in z.namelist() if n.startswith('classes/') and not n.endswith('/') and n!='classes/module-info.class'}
            actual={p.relative_to(directory).as_posix() for p in directory.rglob('*') if p.is_file()}
            if actual!=expected:raise ValueError('incomplete compiler overlay: '+name)
            for rel in sorted(expected):
                p=directory/rel
                if p.is_symlink() or not p.resolve().is_relative_to(directory) or p.read_bytes()!=z.read('classes/'+rel):raise ValueError('overlay/jmod mismatch: '+name)
            records.append({'module':name,'verified_files':len(expected)})
    return records
def atomic_write(path,data,mode=0o644):
    path.parent.mkdir(parents=True,exist_ok=True)
    if path.is_symlink():raise ValueError('symlink destination')
    fd,tmp=tempfile.mkstemp(prefix='.minis-rea-',dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as f:f.write(data);f.flush();os.fsync(f.fileno())
        os.chmod(tmp,mode);os.replace(tmp,path)
    finally:
        if os.path.exists(tmp):os.unlink(tmp)
def execute(root,mode):
    if mode=='apply' and not (platform.system()=='Linux' and platform.machine() in ('aarch64','arm64') and '-ish' in platform.release()):raise ValueError('apply requires Minis ARM64 iSH')
    root,rows=plan(root); count,protected=protected_digest(root)
    if (count,protected)!=(1373,PROTECTED_SHA):raise ValueError('protected REA modules differ from pinned package')
    overlays=verify_overlay();helper=root/HELPER_PATH;marker=root/'minis-ish-compat.json'
    expected={'schema':1,'base_version':VERSION,'compatibility_prepared':True,'runtime_verified':False,'scope':'Ghidra JVM flags and bounded Java probe timeout only; no ownership shim','helper_sha256':sha(HELPER.encode()),'protected_module_count':count,'protected_sha256':protected,'compiler_overlay':overlays,'changed_files':[{'path':r,'original_sha256':sha(b),'patched_sha256':sha(a)} for r,b,a,_ in rows]}
    if marker.exists() and (marker.is_symlink() or json.loads(marker.read_text())!=expected):raise ValueError('unexpected compatibility marker')
    if mode=='plan':return {'mode':mode,**expected,'pending_files':sum(not x for _,_,_,x in rows)}
    if mode=='apply':
        for r,b,a,_ in rows:
            backup=root/'.minis-ish-originals-v1'/r
            if backup.exists() and backup.read_bytes()!=b:raise ValueError('backup mismatch')
        atomic_write(helper,HELPER.encode())
        for r,b,a,applied in rows:
            backup=root/'.minis-ish-originals-v1'/r
            if not backup.exists():atomic_write(backup,b,0o444)
            if not applied:atomic_write(root/r,a,(root/r).stat().st_mode&0o777)
        atomic_write(marker,(json.dumps(expected,indent=2)+'\n').encode())
    _,verified=plan(root)
    if not all(x for _,_,_,x in verified) or not helper.is_file() or helper.read_text()!=HELPER:raise ValueError('compatibility read-back failed')
    if not marker.is_file() or json.loads(marker.read_text())!=expected or protected_digest(root)!=(count,protected):raise ValueError('protected-module read-back failed')
    return {'mode':mode,'verified':True,**expected}
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=DEFAULT_ROOT)
    g=p.add_mutually_exclusive_group(required=True)
    for m in ('plan','apply','verify'):g.add_argument('--'+m,action='store_const',const=m,dest='mode')
    a=p.parse_args()
    try:print(json.dumps(execute(a.root,a.mode),indent=2))
    except (OSError,ValueError,KeyError,zipfile.BadZipFile) as e:p.exit(1,'REA iSH compatibility refused: '+str(e)+'\n')
if __name__=='__main__':main()
