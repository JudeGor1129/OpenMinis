#!/usr/bin/env python3
"""Offline, real-importer recovery tests; no downloads or guest execution.

Only ORIGINAL_LOCK_SHA256 is patched, to pin each tiny synthetic original lock.
All JSON, ZIP, hashes and image_info headers are validated by production code.
A one-shot Python audit hook injects an OS rename failure for real rollback;
no validation, parsing, hashing, copying or rollback function is mocked.
"""
import copy
import hashlib
import os
from pathlib import Path
import stat
import struct
import sys
import tempfile
import unittest
from collections import Counter
from contextlib import contextmanager
from unittest.mock import patch
import json
import zipfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
AOT = ROOT / 'deps/aot'
sys.path.insert(0, str(AOT / 'tools'))
try:
    import import_recovery
finally:
    sys.path.pop(0)


def sha(data):
    return hashlib.sha256(data).hexdigest()


PROTECTED = {p: sha(p.read_bytes()) for p in
             (AOT / 'images.lock.json', AOT / 'tools/import_recorder.py')}
REAL_PIN = import_recovery.ORIGINAL_LOCK_SHA256
LEGACY = ROOT / 'scripts/ios15/fixtures/aojit-run16.images.lock.json'
assert sha(LEGACY.read_bytes()) == REAL_PIN
TEMPLATE = json.loads(LEGACY.read_bytes())
COUNTS = Counter()


def snapshot(root):
    """Include missing/present names, old bytes, modes and symlink targets."""
    result = {}

    def walk(directory):
        for path in sorted(directory.iterdir()):
            mode = path.lstat().st_mode
            name = str(path.relative_to(root))
            if stat.S_ISLNK(mode):
                result[name] = ('symlink', os.readlink(path))
            elif stat.S_ISDIR(mode):
                result[name] = ('directory', stat.S_IMODE(mode))
                walk(path)
            elif stat.S_ISREG(mode):
                result[name] = ('file', stat.S_IMODE(mode), path.read_bytes())
            else:
                raise AssertionError(f'unexpected fixture file type: {path}')
    walk(root)
    return result


class Fixture:
    def __init__(self, root):
        self.root = root
        self.aot = root / 'aot'
        self.aot.mkdir()
        self.archive = root / 'recovery.zip'
        self.lock = copy.deepcopy(TEMPLATE)
        self.rows = self.lock['images']
        self.records = {r['file']: r for r in
                        self.lock['recorder_bundle']['manifest_images']}
        self.payloads = {}
        self.previous = {}
        for i, row in enumerate(self.rows):
            row['build_id'] = hashlib.sha1(f'fixture-{i}'.encode()).hexdigest()
            row['translations'] = i + 1
            build_bytes = ', '.join(str(b) for b in bytes.fromhex(row['build_id']))
            text = (f'// tiny selected source {i}\n'
                    f'Lfamily:\n  .asciz "{row["family"]}"\n'
                    f'Lpath:\n  .asciz "{row["module"]}"\n'
                    f'.globl {row["recorder_symbol"]}\n{row["recorder_symbol"]}:\n'
                    f'  .long 20, 0, 0, {int(self.lock["abi"], 16)}\n'
                    f'  .long {row["translations"]}, 0\n  .quad Ltrans\n'
                    f'  .long 20\n  .byte {build_bytes}\n  .p2align 3\n')
            payload = text.encode()
            self.payloads[row['file']] = payload
            self.previous[row['file']] = ('previous source: ' + row['file'] + '\n').encode()
            row['supersedes_sha256'] = sha(self.previous[row['file']])
            self.set_member_metadata(i, payload)
        self.save_original()
        self.recovery = dict(
            schema=1, kind='aojit-run16-selected-sources-recovery',
            original_lock_sha256=self.pin, repository='JudeGor1129/OpenMinis',
            tag='aojit-run16-recovery-20261212',
            asset='aojit-run16-selected25-recovery-20261212.zip',
            source_commit='5e4a4a04c5d43ffbddb9482ac85b907c7d72dee9',
            archive_bytes=1, archive_sha256='0' * 64, release_id=1, asset_id=2)
        self.write_zip()
        self.refresh_archive_pin()
        (root / 'outside.txt').write_bytes(b'outside sentinel; never overwrite\n')

    def set_member_metadata(self, index, payload):
        row = self.rows[index]
        row.update(sha256=sha(payload), recorder_bytes=len(payload))
        record = self.records[row['recorder_member']]
        for key in ('module', 'family', 'build_id', 'translations', 'sha256'):
            record[key] = row[key]
        record.update(size=len(payload), abi=self.lock['abi'], symbol=row['recorder_symbol'])

    def save_original(self):
        data = (json.dumps(self.lock, indent=2) + '\n').encode()
        (self.aot / 'images.lock.json').write_bytes(data)
        self.pin = sha(data)
        if hasattr(self, 'recovery'):
            self.recovery['original_lock_sha256'] = self.pin
            self.save_recovery()

    def save_recovery(self):
        (self.aot / 'recovery.lock.json').write_text(json.dumps(self.recovery) + '\n')

    def write_zip(self, entries=None):
        if entries is None:
            entries = [(r['file'], self.payloads[r['file']], stat.S_IFREG)
                       for r in self.rows]
        with zipfile.ZipFile(self.archive, 'w', compression=zipfile.ZIP_STORED) as output:
            for name, data, kind in entries:
                entry = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
                entry.create_system = 3
                entry.external_attr = (kind | 0o644) << 16
                output.writestr(entry, data)

    def refresh_archive_pin(self):
        data = self.archive.read_bytes()
        self.recovery.update(archive_bytes=len(data), archive_sha256=sha(data))
        self.save_recovery()

    def seed_destinations(self):
        # Include both admitted old versions and a current source. The rest
        # remain absent, so a rejection must not install even one new member.
        for i in (0, 2, 24):
            row = self.rows[i]
            (self.aot / row['file']).write_bytes(self.previous[row['file']])
        row = self.rows[1]
        (self.aot / row['file']).write_bytes(self.payloads[row['file']])

    def call(self):
        with patch.object(import_recovery, 'ORIGINAL_LOCK_SHA256', self.pin):
            return import_recovery.import_recovery(self.archive, self.aot)


@contextmanager
def fixture():
    with tempfile.TemporaryDirectory(prefix='minis-recovery-test-') as directory:
        yield Fixture(Path(directory))


class RecoveryTests(unittest.TestCase):
    def tearDown(self):
        # These checks run AFTER all nested fixture/patch scopes have ended.
        self.assertEqual(import_recovery.ORIGINAL_LOCK_SHA256, REAL_PIN)
        for path, digest in PROTECTED.items():
            self.assertEqual(sha(path.read_bytes()), digest, f'real input changed: {path}')

    def reject(self, f, message, exception=ValueError):
        before = snapshot(f.root)
        try:
            with self.assertRaisesRegex(exception, message):
                f.call()
        finally:
            self.assertEqual(snapshot(f.root), before,
                             'rejection changed old bytes/names or left a partial import/stage')
        COUNTS['rejections'] += 1

    def assert_installed(self, f):
        self.assertEqual(sorted(p.name for p in f.aot.glob('aot_*.S')),
                         sorted(f.payloads))
        for name, payload in f.payloads.items():
            self.assertEqual((f.aot / name).read_bytes(), payload)
        self.assertFalse(list(f.aot.glob('.aojit-recovery-*')))

    def test_clean_and_idempotent(self):
        with fixture() as f:
            self.assertEqual(len(f.rows), 25)
            self.assertEqual(f.call(), 25)
            self.assert_installed(f)
            COUNTS['positive'] += 1
            before = snapshot(f.root)
            self.assertEqual(f.call(), 0)
            self.assertEqual(snapshot(f.root), before)
            self.assert_installed(f)
            COUNTS['positive'] += 1

    def test_admitted_supersedes(self):
        with fixture() as f:
            for row in f.rows:
                (f.aot / row['file']).write_bytes(f.previous[row['file']])
            self.assertEqual(f.call(), 25)
            self.assert_installed(f)
            COUNTS['positive'] += 1

    def test_mixed_current_superseded_and_missing(self):
        with fixture() as f:
            f.seed_destinations()
            self.assertEqual(f.call(), 24)
            self.assert_installed(f)
            COUNTS['positive'] += 1

    def test_archive_digest(self):
        with fixture() as f:
            f.seed_destinations()
            data = bytearray(f.archive.read_bytes())
            data[0] ^= 1
            f.archive.write_bytes(data)  # Same size; leave the locked hash intact.
            self.reject(f, 'recovery archive SHA-256 mismatch')

    def test_archive_size(self):
        for delta, message in ((1, 'input size mismatch'), (-1, 'input exceeds locked size')):
            with self.subTest(delta=delta), fixture() as f:
                f.seed_destinations()
                f.recovery['archive_bytes'] += delta
                f.save_recovery()
                self.reject(f, message)

    def test_member_digest(self):
        with fixture() as f:
            f.seed_destinations()
            name = f.rows[-1]['file']
            # A same-length comment change leaves the real header valid.
            f.payloads[name] = f.payloads[name].replace(b'tiny', b'TINY', 1)
            f.write_zip()
            f.refresh_archive_pin()  # Deliberately get beyond archive validation.
            self.reject(f, 'selected source SHA-256/size mismatch')

    def test_member_size(self):
        for delta in (-1, 1):
            with self.subTest(delta=delta), fixture() as f:
                f.seed_destinations()
                name = f.rows[-1]['file']
                data = f.payloads[name]
                f.payloads[name] = data[:-1] if delta < 0 else data + b'\n'
                f.write_zip()
                f.refresh_archive_pin()
                self.reject(f, 'invalid ZIP type, encryption or size')

    def test_real_headers(self):
        # Re-pin member AND archive hashes/sizes, but never alter the expected
        # header metadata. Each malformed source reaches the real image_info.
        for key in ('abi', 'module', 'family', 'build_id', 'symbol', 'translations'):
            with self.subTest(key=key), fixture() as f:
                f.seed_destinations()
                row = f.rows[-1]
                data = f.payloads[row['file']]
                if key == 'abi':
                    data = data.replace(str(int(f.lock['abi'], 16)).encode(), b'0', 1)
                elif key in ('module', 'family'):
                    label = b'Lpath' if key == 'module' else b'Lfamily'
                    anchor = label + b':\n  .asciz "' + row[key].encode() + b'"'
                    data = data.replace(anchor, label + b':\n  .asciz "wrong"', 1)
                elif key == 'build_id':
                    build = bytes.fromhex(row['build_id'])
                    anchor = ', '.join(str(b) for b in build).encode()
                    bad = bytes([build[0] ^ 1]) + build[1:]
                    data = data.replace(anchor, ', '.join(str(b) for b in bad).encode(), 1)
                elif key == 'symbol':
                    data = data.replace(row['recorder_symbol'].encode(), b'_ish_aot_module_wrong')
                else:
                    data = data.replace(f'.long {row["translations"]}, 0\n'.encode(), b'.long 999, 0\n', 1)
                self.assertNotEqual(data, f.payloads[row['file']])
                f.payloads[row['file']] = data
                # Only the integrity metadata is changed; semantic expectations
                # in the old lock/manifest remain untouched.
                row.update(sha256=sha(data), recorder_bytes=len(data))
                f.records[row['recorder_member']].update(sha256=sha(data), size=len(data))
                f.save_original()
                f.write_zip()
                f.refresh_archive_pin()
                self.reject(f, 'manifest/header mismatch: ' + key)

    def test_extra_and_duplicate_members(self):
        for duplicate in (False, True):
            with self.subTest(duplicate=duplicate), fixture() as f:
                f.seed_destinations()
                entries = [(r['file'], f.payloads[r['file']], stat.S_IFREG) for r in f.rows]
                name = f.rows[0]['file'] if duplicate else 'aot_extra.S'
                entries.append((name, b'extra', stat.S_IFREG))
                if duplicate:
                    with self.assertWarnsRegex(UserWarning, 'Duplicate name'):
                        f.write_zip(entries)
                else:
                    f.write_zip(entries)
                f.refresh_archive_pin()
                self.reject(f, 'ZIP must contain exactly the 25 canonical basenames')

    def test_missing_member(self):
        with fixture() as f:
            f.seed_destinations()
            f.write_zip([(r['file'], f.payloads[r['file']], stat.S_IFREG) for r in f.rows[:-1]])
            f.refresh_archive_pin()
            self.reject(f, 'ZIP must contain exactly the 25 canonical basenames')

    def test_traversal_members(self):
        for name in ('../outside.txt', '/outside.txt', 'nested/aot_bad.S', '..\\outside.txt'):
            with self.subTest(name=name), fixture() as f:
                f.seed_destinations()
                entries = [(r['file'], f.payloads[r['file']], stat.S_IFREG) for r in f.rows]
                entries[-1] = (name, entries[-1][1], stat.S_IFREG)
                f.write_zip(entries)
                f.refresh_archive_pin()
                self.reject(f, 'ZIP must contain exactly the 25 canonical basenames')

    def test_symlink_entry(self):
        with fixture() as f:
            f.seed_destinations()
            entries = [(r['file'], f.payloads[r['file']], stat.S_IFREG) for r in f.rows]
            name, data, _ = entries[-1]
            entries[-1] = (name, data, stat.S_IFLNK)  # Keep the correct size/hash.
            f.write_zip(entries)
            f.refresh_archive_pin()
            self.reject(f, 'invalid ZIP type, encryption or size')

    def test_encrypted_entry(self):
        with fixture() as f:
            f.seed_destinations()
            name = f.rows[-1]['file']
            with zipfile.ZipFile(f.archive) as archive:
                local = archive.getinfo(name).header_offset
                central = archive.start_dir
            data = bytearray(f.archive.read_bytes())
            struct.pack_into('<H', data, local + 6, struct.unpack_from('<H', data, local + 6)[0] | 1)
            while data[central:central + 4] == b'PK\x01\x02':
                name_len, extra_len, comment_len = struct.unpack_from('<HHH', data, central + 28)
                member = bytes(data[central + 46:central + 46 + name_len]).decode()
                if member == name:
                    flags = struct.unpack_from('<H', data, central + 8)[0]
                    struct.pack_into('<H', data, central + 8, flags | 1)
                    break
                central += 46 + name_len + extra_len + comment_len
            else:
                self.fail('fixture central directory member not found')
            f.archive.write_bytes(data)
            with zipfile.ZipFile(f.archive) as archive:
                self.assertEqual(archive.getinfo(name).flag_bits & 1, 1)
            f.refresh_archive_pin()
            self.reject(f, 'invalid ZIP type, encryption or size')

    def test_unknown_destination(self):
        with fixture() as f:
            f.seed_destinations()
            (f.aot / f.rows[-1]['file']).write_bytes(b'unrecognized user data\n')
            self.reject(f, 'unrecognized existing destination')

    def test_nonregular_destinations(self):
        for kind in ('dangling-symlink', 'symlink', 'directory'):
            with self.subTest(kind=kind), fixture() as f:
                f.seed_destinations()
                target = f.aot / f.rows[-1]['file']
                target.unlink()
                if kind == 'directory':
                    target.mkdir()
                    (target / 'keep.txt').write_bytes(b'old directory contents')
                else:
                    target.symlink_to('../missing.txt' if kind == 'dangling-symlink' else '../outside.txt')
                self.reject(f, 'refusing non-regular destination')

    def test_original_lock_tamper(self):
        with fixture() as f:
            f.seed_destinations()
            with (f.aot / 'images.lock.json').open('ab') as output:
                output.write(b' ')  # Valid JSON, but no longer matches the pin.
            self.reject(f, 'original images lock SHA-256 mismatch')

    def test_recovery_fixed_fields(self):
        cases = {
            'schema': (True, 2), 'kind': (1, 'wrong'),
            'original_lock_sha256': (None, '0' * 64),
            'repository': (False, 'other/repository'), 'tag': ([], 'other-tag'),
            'asset': ({}, 'other.zip'), 'source_commit': (1, '0' * 40),
        }
        for key, values in cases.items():
            for value in values:
                with self.subTest(key=key, value=value), fixture() as f:
                    f.seed_destinations()
                    f.recovery[key] = value
                    f.save_recovery()
                    self.reject(f, 'recovery lock mismatch: ' + key)

    def test_recovery_integer_types_and_bounds(self):
        for key in ('archive_bytes', 'release_id', 'asset_id'):
            for value in (True, False, None, 0, -1, 2**63, 1.5, '1', [], {}):
                with self.subTest(key=key, value=value), fixture() as f:
                    f.seed_destinations()
                    f.recovery[key] = value
                    f.save_recovery()
                    self.reject(f, 'recovery lock requires a positive integer: ' + key)

    def test_recovery_digest_types_and_format(self):
        for value in (None, True, 1, [], {}, 'g' * 64, 'A' * 64,
                      '0' * 63, '0' * 65, '0' * 64 + '\n'):
            with self.subTest(value=value), fixture() as f:
                f.seed_destinations()
                f.recovery['archive_sha256'] = value
                f.save_recovery()
                self.reject(f, 'recovery lock has invalid archive SHA-256')

    def test_recovery_field_set(self):
        with fixture() as probe:
            fields = tuple(probe.recovery)
        for field in fields + ('unexpected',):
            with self.subTest(field=field), fixture() as f:
                f.seed_destinations()
                if field == 'unexpected':
                    f.recovery[field] = 1
                else:
                    del f.recovery[field]
                f.save_recovery()
                self.reject(f, 'recovery lock has unexpected or missing fields')

    def test_recovery_root_types(self):
        for value in (None, [], 1, False, 'invalid'):
            with self.subTest(value=value), fixture() as f:
                f.seed_destinations()
                f.recovery = value
                f.save_recovery()
                self.reject(f, 'recovery lock has unexpected or missing fields')

    def test_strict_json_and_lock_size_bound(self):
        for case in ('duplicate-key', 'NaN', 'Infinity', '-Infinity', 'oversized'):
            with self.subTest(case=case), fixture() as f:
                f.seed_destinations()
                if case == 'oversized':
                    raw = b' ' * (import_recovery.CHUNK + 1)
                    message = 'lock exceeds size bound'
                elif case == 'duplicate-key':
                    raw = (json.dumps(f.recovery)[:-1] + ', "schema": 1}').encode()
                    message = 'duplicate JSON key: schema'
                else:
                    raw = json.dumps(f.recovery).replace('"release_id": 1', '"release_id": ' + case).encode()
                    message = 'invalid JSON constant: ' + case
                (f.aot / 'recovery.lock.json').write_bytes(raw)
                self.reject(f, message)

    def test_original_selected_count_and_uniqueness(self):
        for case in ('too-few', 'too-many', 'file', 'module', 'recorder_member', 'manifest'):
            with self.subTest(case=case), fixture() as f:
                f.seed_destinations()
                message = 'exactly 25 unique selected sources are required'
                if case == 'too-few':
                    f.rows.pop()
                elif case == 'too-many':
                    f.rows.append(copy.deepcopy(f.rows[0]))
                elif case == 'manifest':
                    records = f.lock['recorder_bundle']['manifest_images']
                    records.append(copy.deepcopy(records[0]))
                    message = 'duplicate recorder manifest member'
                else:
                    f.rows[-1][case] = f.rows[0][case]
                f.save_original()
                self.reject(f, message)

    def test_original_metadata_types(self):
        cases = [('translations', v) for v in (True, None, '1', 0, -1, 1.5)]
        cases += [('recorder_bytes', v) for v in (True, None, '1', 0, -1, 1.5)]
        cases += [('sha256', v) for v in (None, True, [], 'g' * 64)]
        for key, value in cases:
            with self.subTest(key=key, value=value), fixture() as f:
                f.seed_destinations()
                row = f.rows[-1]
                row[key] = value
                record = f.records[row['recorder_member']]
                record['size' if key == 'recorder_bytes' else key] = value
                f.save_original()
                self.reject(f, 'inconsistent selected image metadata')

    def test_install_failure_rolls_back_real_replacements(self):
        # The hook raises immediately before one real os.replace. Previous
        # replacements and all rollback operations remain real filesystem IO.
        for fail_at in (1, 6, 24):
            with self.subTest(fail_at=fail_at), fixture() as f:
                f.seed_destinations()
                state = dict(active=True, attempts=0, backups=0)
                targets = {str(f.aot / r['file']) for r in f.rows}

                def fail_once(event, args, state=state, targets=targets):
                    if not state['active'] or event != 'os.rename':
                        return
                    source, destination = map(os.fspath, args[:2])
                    if source in targets and destination.endswith('.previous'):
                        state['backups'] += 1
                    if destination in targets and Path(source).parent != f.aot:
                        state['attempts'] += 1
                        if state['attempts'] == fail_at:
                            state['active'] = False
                            raise OSError('injected recovery install failure')

                sys.addaudithook(fail_once)
                try:
                    self.reject(f, 'injected recovery install failure', OSError)
                    self.assertEqual(state['attempts'], fail_at)
                    self.assertGreaterEqual(state['backups'], 1)
                    COUNTS['rollback'] += 1
                finally:
                    state['active'] = False  # Audit hooks cannot be unregistered.


if __name__ == '__main__':
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(RecoveryTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    # Final preservation checks must not run under a synthetic pinned-lock patch.
    if import_recovery.ORIGINAL_LOCK_SHA256 != REAL_PIN:
        raise AssertionError('synthetic lock pin leaked from its patch scope')
    for path, digest in PROTECTED.items():
        if sha(path.read_bytes()) != digest:
            raise AssertionError(f'real original lock/importer changed: {path}')
    if result.wasSuccessful():
        print(f'PASS: {COUNTS["positive"]} positive scenarios; '
              f'{COUNTS["rejections"]} rejection scenarios '
              f'(including {COUNTS["rollback"]} real rollback faults); '
              'real original lock/importer byte SHA-256 preserved.')
    sys.exit(0 if result.wasSuccessful() else 1)
