#!/usr/bin/env python3
"""Restore the 25 admitted run28 assembly inputs. Not the upstream recorder ZIP."""
from pathlib import Path
import hashlib, json, tarfile, tempfile, shutil
root = Path(__file__).resolve().parents[1]
lock = json.loads((root / 'images.lock.json').read_text())
import io
parts = [root / ('run28-locked25.tar.gz.part%02d' % n) for n in range(3)]
if [p.stat().st_size for p in parts] != [16000000, 16000000, 13607340]:
    raise SystemExit('incorrect run28 source part lengths')
archive = b''.join(p.read_bytes() for p in parts)
if (lock['recorder_bundle']['run_id'] != 49454638755 or lock['abi'] != 'bd14aa62' or
    lock['ish_commit'] != '8a61cd5d3a6e226d6a56cfd556123b8658225f69' or
    len(archive) != 45607340 or hashlib.sha256(archive).hexdigest() !=
    'fde743c5cde18fff9257dc64ee4ca379a91808ba7055fb9fa33ab1579129d007'):
    raise SystemExit('invalid run28 mirror or lock')
expected = {row['file']:row['sha256'] for row in lock['images']}
if len(expected) != 25:
    raise SystemExit('bad image count')
with tempfile.TemporaryDirectory(dir=root) as tmp, tarfile.open(fileobj=io.BytesIO(archive), mode='r|gz') as tf:
    for member in tf:
        name=member.name
        if not member.isfile() or name not in expected or Path(name).name != name or not name.endswith('.S'):
            raise SystemExit('unexpected run28 member')
        dest=Path(tmp)/name
        digest=hashlib.sha256()
        with tf.extractfile(member) as src, dest.open('xb') as out:
            while block:=src.read(1024*1024):
                digest.update(block); out.write(block)
        if digest.hexdigest()!=expected.pop(name):
            raise SystemExit('input digest mismatch: '+name)
    if expected: raise SystemExit('missing assembly')
    for path in Path(tmp).iterdir(): path.replace(root/path.name)
print('PASS: selected run28 source mirror; all 25 original image digests match')
