import json,re
from pathlib import Path
r=Path(__file__).resolve().parents[2]; pin='0fd17a135e78b7a0cf08a4f5831217bbb76ed22f'
l=json.loads((r/'deps/aot/images.lock.json').read_text())
c=(r/'src/ios/Agent/ISH/AOJITCatalog.swift').read_text(); v=(r/'src/ios/Views/Rootfs/AOJITSettingsView.swift').read_text()
k=(r/'src/ios/iSH/ISHKernel.m').read_text(); p=(r/'src/ios/Minis.xcodeproj/project.pbxproj').read_text(); b=(r/'deps/build_ish.sh').read_text(); d=(r/'deps/aot/README.md').read_text(); w=(r/'.github/workflows/ios15.yml').read_text()
f=re.findall(r'AOJITBuild\(file: "([^"]+)"',c)
assert len(f)==25 and len(set(f))==25 and set(f)=={x['file'] for x in l['images']}
assert l['ish_commit']==pin and f'ISH_PIN="{pin}"' in b and l['abi']=='1f3bb5a0' and all(len(x['sha256'])==64 for x in l['images'])
assert all(x in c for x in ('struct AOJITImage','enum AOJITModuleProbe','struct AOJITRuntimeStatus')) and 'AOJITCatalog.swift in Sources' in p and 'AOJITRuntimeStatus.swift in Sources' not in p
assert 'struct AOJITImage' not in v and 'enum AOJITModuleProbe' not in v and 'AOJITRuntimeStatus.swift' not in p
assert 'if ([defaults objectForKey:AOJITEnabledDefaultsKey] == nil) return YES;' in k and 'AOJIT is enabled by default' in d and '-Djit_emit=false' in b and '-Djit_emit=true' in b and 'build_aot.sh' in b
assert "ISH_COMMIT: ${{ github.event_name == 'push' && '0fd17a135e78b7a0cf08a4f5831217bbb76ed22f' || inputs.ish_commit }}" in w
assert 'runtime-JIT overlay only changes region allocation' in d and '75da01ca' not in d and 'import_recovery.py' in d and 'does not record new images' in d
print('PASS: 1.16 AOJIT layout, 25 locked inputs, exact iSH pin/ABI, defaults, recovery and JIT coexistence; no re-record required.')
