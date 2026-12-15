import json,re
from pathlib import Path
r=Path(__file__).resolve().parents[2]; pin='8a61cd5d3a6e226d6a56cfd556123b8658225f69'; abi='bd14aa62'; run=49454638755
l=json.loads((r/'deps/aot/images.lock.json').read_text())
c=(r/'src/ios/Agent/ISH/AOJITCatalog.swift').read_text(); v=(r/'src/ios/Views/Rootfs/AOJITSettingsView.swift').read_text()
k=(r/'src/ios/iSH/ISHKernel.m').read_text(); p=(r/'src/ios/Minis.xcodeproj/project.pbxproj').read_text(); b=(r/'deps/build_ish.sh').read_text(); d=(r/'deps/aot/README.md').read_text(); w=(r/'.github/workflows/ios15.yml').read_text()
f=re.findall(r'AOJITBuild\(file: "([^"]+)"',c)
assert len(f)==25 and len(set(f))==25 and set(f)=={x['file'] for x in l['images']}
assert l['ish_commit']==pin and f'ISH_PIN="{pin}"' in b and l['abi']==abi and l['recorder_bundle']['run_id']==run and all(len(x['sha256'])==64 for x in l['images'])
assert 'TBD' not in l['provenance'] and len(l['recorder_bundle']['manifest_images'])==28
assert set(l['recorder_bundle']['excluded_modules'])=={'/usr/bin/gh','/usr/bin/rg','/usr/lib/python3.12/lib-dynload/_ssl.cpython-312-aarch64-linux-musl.so'}
assert 'Current recorder run28 inputs' in d and '8a61cd5d3a6e226d6a56cfd556123b8658225f69' in d
assert all(x in c for x in ('struct AOJITImage','enum AOJITModuleProbe','struct AOJITRuntimeStatus')) and 'AOJITCatalog.swift in Sources' in p and 'AOJITRuntimeStatus.swift in Sources' not in p
assert 'struct AOJITImage' not in v and 'enum AOJITModuleProbe' not in v and 'AOJITRuntimeStatus.swift' not in p
assert 'if ([defaults objectForKey:AOJITEnabledDefaultsKey] == nil) return YES;' in k and 'AOJIT is enabled by default' in d and '-Djit_emit=false' in b and '-Djit_emit=true' in b and 'build_aot.sh' in b
assert f"ISH_COMMIT: ${{{{ github.event_name == 'push' && '{pin}' || inputs.ish_commit }}}}" in w
assert 'runtime-JIT overlay only changes region allocation' in d and '75da01ca' not in d and 'import_recorder.py' in d and 'does not record new images' in d
bundle = l['recorder_bundle']
assert bundle['image_artifact_id'] == 16841875442
assert bundle['image_zip_sha256'] == '89e91f3a8101633ffa6337abb5be67aa3beae4d621140f33085d9d81e39bf525'
assert len(bundle['archive_members']) == 56 and len(l['images']) == 25
assert all(m['abi'] == abi for m in bundle['manifest_images'])
assert 'fetch-aojit-recorder.py --output' in w and 'import_recorder.py "$zip"' in w
assert 'import_recovery.py' not in w and 'fetch-aojit-recorder.py --recovery' not in w
assert 'secrets.AOJIT_ARTIFACT_TOKEN' in w and f"default: '{pin}'" in w
assert 'aojit-images-ish-8a61cd5-run28' in (r/'scripts/ios15/fetch-aojit-recorder.py').read_text()
for x in l['images']:
    assert re.fullmatch('[a-f0-9]{64}', x['sha256'])
    assert f'AOJITBuild(file: "{x["file"]}", buildId: "{x["build_id"]}", package: "{x["package"]}"' in c
    assert x['module'] == (x['recorded_path'] or x['catalog_module'])
    assert f'module: "{x["catalog_module"]}"' in c and f'family: "{x["family"]}"' in c
    assert not x['apk_spec'] or f'apkSpec: "{x["apk_spec"]}"' in c
print('PASS: 1.16 AOJIT layout, 25 locked builds, run28 provenance, exact iSH pin/ABI, defaults and JIT coexistence.')
