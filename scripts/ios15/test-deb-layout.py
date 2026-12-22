import tempfile,subprocess,tarfile,io,base64,pathlib,shlex,hashlib,os,textwrap
from pathlib import Path
text=Path('src/ios/Agent/Build/BuildVerification.swift').read_text()
src=textwrap.dedent(text.split('return """\n        set +x',1)[1].split('        """',1)[0]).replace('\\\\','\\')
src=src.replace(r'\(q)','"$1"').replace(r'\(ShellEscaping.singleQuote(kind.rawValue))','deb')
assert 'mktemp -d' in src and 'DEB_LIST_COMPLETE' in src and '\\(' not in src

def tar(entries):
 buf=io.BytesIO()
 with tarfile.open(fileobj=buf,mode='w',format=tarfile.USTAR_FORMAT) as t:
  for p,kind,b in entries:
   x=tarfile.TarInfo(p); x.type=kind;x.size=len(b);x.mode=0o755 if kind==tarfile.DIRTYPE else 0o644
   if kind==tarfile.SYMTYPE:x.linkname='file'
   t.addfile(x,io.BytesIO(b))
 return buf.getvalue()

def check(d,arch,entries,dot,reader):
 prefix='./' if dot else ''
 control=('Package: minis.test\nVersion: 1.0\nArchitecture: '+arch+'\nDescription: test\nMaintainer: Local\n').encode()
 (d/'debian-binary').write_bytes(b'2.0\n'); (d/'control.tar').write_bytes(tar([(prefix+'control',tarfile.REGTYPE,control)])); (d/'data.tar').write_bytes(tar([(prefix+n,k,b) for n,k,b in entries])); out=d/'list sample.deb'
 subprocess.run(['ar','rc',out,'debian-binary','control.tar','data.tar'],cwd=d,check=True)
 cmd=src if reader=='dpkg' else src.replace('if command -v dpkg-deb','if false')
 res=subprocess.run(['/bin/sh','-c',cmd,'om-check',out],capture_output=True,text=True,check=True,timeout=20)
 fields={}
 for s in res.stdout.splitlines():
  k,v=s.split('=',1);fields.setdefault(k,[]).append(base64.b64decode(v).decode())
 expected=[prefix+n+('/' if kind==tarfile.DIRTYPE else '') for n,kind,b in entries]
 unsupported=any(k==tarfile.SYMTYPE for n,k,b in entries)
 assert 'ERROR' not in fields and fields.get('DEB_LIST_COMPLETE')==['1'],(reader,fields,res.stderr)
 assert fields['SHA256']==[hashlib.sha256(out.read_bytes()).hexdigest()]
 assert fields.get('ENTRY_COUNT')==[str(len(entries))] and fields['ENTRY'][:2]==expected[:2],(fields,expected)
 assert ('UNSUPPORTED_ENTRY' in fields)==unsupported,fields
 assert 'Architecture: '+arch in fields['CONTROL'][0]
 print('PASS:',reader,arch,repr(fields['ENTRY']), 'unsupported',unsupported)
with tempfile.TemporaryDirectory() as tmp:
 for reader in ['dpkg','ar']:
  for arch,pr,dot in [('iphoneos-arm64','var/jb/',True),('iphoneos-arm64e','',False)]:
   base=[(pr+'Library',tarfile.DIRTYPE,b''),(pr+'Library/Application Support/demo.txt',tarfile.REGTYPE,b'ok')]
   check(Path(tmp),arch,base,dot,reader)
   check(Path(tmp),arch,base+[(pr+'Library/link',tarfile.SYMTYPE,b'')],dot,reader)
