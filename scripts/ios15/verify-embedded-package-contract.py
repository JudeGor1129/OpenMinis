#!/usr/bin/env python3
"""Independent standard-library/ar/lipo-readable validation of Swift fixtures.
Synthetic slices are explicitly not native compilation or plugin-use evidence.
"""
import hashlib, io, json, pathlib, plistlib, struct, sys, tarfile
root = pathlib.Path(sys.argv[1])
meta = json.loads((root/'contract-metadata.json').read_text())
evidence = json.loads((root/'contract-evidence.json').read_text())
deb = (root/'contract.deb').read_bytes()
# BSD ar may treat the GNU trailing slash as part of the member name.
# Use one strict independent byte reader for both archives.
def read_members(deb):
    assert deb[:8] == b'!<arch>\n'
    cursor = 8
    members = {}
    while cursor < len(deb):
        head = deb[cursor:cursor+60]
        assert len(head) == 60 and head[58:] == b'`\n'
        name = head[:16].decode('ascii').strip().removesuffix('/')
        size = int(head[48:58].decode('ascii').strip())
        cursor += 60
        assert 0 <= size <= len(deb)-cursor and name not in members
        members[name] = deb[cursor:cursor+size]
        cursor += size
        if size % 2:
            assert deb[cursor:cursor+1] == b'\n'
            cursor += 1
    assert cursor == len(deb)
    assert list(members) == ['debian-binary', 'control.tar', 'data.tar']
    assert members['debian-binary'] == b'2.0\n'
    return members

members = read_members(deb)
with tarfile.open(fileobj=io.BytesIO(members['control.tar']), mode='r:') as tar:
    assert tar.getnames() == ['control']
    item = tar.getmember('control')
    assert item.isfile() and item.mode == 0o644 and item.uid == item.gid == 0
    control = dict(line.split(': ', 1) for line in tar.extractfile(item).read().decode().splitlines())
assert control['Package'] == meta['packageID'] and control['Version'] == meta['version']
assert control['Architecture'] == 'iphoneos-arm64' and control['Depends'] == 'firmware (>= 15.0), mobilesubstrate'
prefix = 'var/jb/Library/MobileSubstrate/DynamicLibraries'
paths = ['var', 'var/jb', 'var/jb/Library', 'var/jb/Library/MobileSubstrate', prefix,
         prefix+'/'+meta['tweakName']+'.dylib', prefix+'/'+meta['tweakName']+'.plist']
with tarfile.open(fileobj=io.BytesIO(members['data.tar']), mode='r:') as tar:
    assert tar.getnames() == paths
    for i, item in enumerate(tar):
        assert item.uid == item.gid == 0
        assert (item.isdir() if i < 5 else item.isfile())
        assert item.mode == (0o644 if i == 6 else 0o755)
    fat = tar.extractfile(paths[5]).read()
    filt = plistlib.loads(tar.extractfile(paths[6]).read())
assert filt == {'Filter': {'Bundles': meta['bundleIDs']}}
assert fat == (root/'contract-fat.dylib').read_bytes()
magic, count = struct.unpack_from('>II', fat)
assert magic == 0xcafebabe and count == 2
for i, subtype in enumerate([0, 0x80000002]):
    cpu, sub, off, size, align = struct.unpack_from('>IIIII', fat, 8+i*20)
    assert cpu == 0x100000c and sub == subtype and align == 14 and off % (1 << align) == 0
    thin = fat[off:off+size]
    assert len(thin) == size
    header = struct.unpack_from('<IIIIIIII', thin)
    assert header[0:4] == (0xfeedfacf, cpu, sub, 6)
    item = evidence['universal']['slices'][i]
    assert item['offset'] == off and item['bytes'] == size and item['cpuSubtype'] == sub
    assert hashlib.sha256(thin).hexdigest() == item['sha256']
assert hashlib.sha256(fat).hexdigest() == evidence['universal']['sha256']
assert hashlib.sha256(deb).hexdigest() == evidence['sha256']
assert evidence['bytes'] == len(deb)
print('PASS: independent Python ar/ustar/plist/FAT payload, permissions and per-slice hashes')
# Cross-check Swift's alternative scheme without trusting Swift's reader.
rh_members = read_members((root / 'contract-roothide.deb').read_bytes())
def member(name):
    return tarfile.open(fileobj=io.BytesIO(rh_members[name]), mode='r:')
with member('control.tar') as tar:
    fields = tar.extractfile('control').read().decode().splitlines()
    assert [s for s in fields if s.lower().startswith('architecture:')] == ['Architecture: iphoneos-arm64e']
with member('data.tar') as tar:
    path = 'Library/MobileSubstrate/DynamicLibraries/ContractTweak.dylib'
    assert tar.getnames() == ['Library', 'Library/MobileSubstrate', path.rsplit('/', 1)[0], path]
    assert tar.getmember(path).isfile() and tar.getmember(path).mode == 0o755
    thin = tar.extractfile(path).read()
magic, cpu, subtype, kind, count, size = struct.unpack_from('<6I', thin)
assert (magic, cpu, subtype, kind) == (0xfeedfacf, 0x100000c, 0, 6)
off, ids, rpaths = 32, [], []
for _ in range(count):
    cmd, length = struct.unpack_from('<II', thin, off)
    assert length >= 8 and off + length <= 32 + size <= len(thin)
    if cmd in (0xd, 0x8000001c):
        start = struct.unpack_from('<I', thin, off + 8)[0]
        assert (24 if cmd == 0xd else 12) <= start < length
        value, terminator, _ = thin[off+start:off+length].partition(b'\0')
        assert terminator
        (ids if cmd == 0xd else rpaths).append(value.decode())
    off += length
assert off == 32 + size and ids == ['@loader_path/.jbroot/' + path]
assert rpaths == ['@loader_path/.jbroot/Library/Frameworks', '@loader_path/.jbroot/usr/lib']
print('PASS: independent RootHide control, relative layout, arm64 thin slice, loader ID and RPATHs')
print('NOTE: synthetic container evidence only; no native compiler or plugin runtime claim')
