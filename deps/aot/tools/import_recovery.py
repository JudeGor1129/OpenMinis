#!/usr/bin/env python3
"""Independent selected-25 recovery import; not original recorder ZIP validation.
No guest code is executed. Hashing and copying use bounded memory.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import zipfile
from pathlib import Path
from image_info import info

ORIGINAL_LOCK_SHA256 = '9f058e0f7eae10800c9d298fcff380ca64d42083bc1bec2d0a6560a35b46e71a'
REPOSITORY = 'JudeGor1129/OpenMinis'
TAG = 'aojit-run16-recovery-20261212'
ASSET = 'aojit-run16-selected25-recovery-20261212.zip'
SOURCE_COMMIT = '5e4a4a04c5d43ffbddb9482ac85b907c7d72dee9'
CHUNK = 1024 * 1024
SHA256 = re.compile(r'[0-9a-f]{64}\Z')
BASENAME = re.compile(r'aot_[A-Za-z0-9_.-]+\.S\Z')


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate JSON key: {key}')
        result[key] = value
    return result


def strict_json(data):
    def invalid(value):
        raise ValueError(f'invalid JSON constant: {value}')
    return json.loads(data, object_pairs_hook=unique_object, parse_constant=invalid)


def read_lock(path):
    with path.open('rb') as source:
        data = source.read(CHUNK + 1)
    if len(data) > CHUNK:
        raise ValueError('lock exceeds size bound')
    return data


def load_locks(aot):
    original = read_lock(aot / 'images.lock.json')
    if hashlib.sha256(original).hexdigest() != ORIGINAL_LOCK_SHA256:
        raise ValueError('original images lock SHA-256 mismatch')
    lock = strict_json(original)
    recovery = strict_json(read_lock(aot / 'recovery.lock.json'))
    fixed = dict(schema=1, kind='aojit-run16-selected-sources-recovery',
                 original_lock_sha256=ORIGINAL_LOCK_SHA256, repository=REPOSITORY,
                 tag=TAG, asset=ASSET, source_commit=SOURCE_COMMIT)
    fields = set(fixed) | {'archive_bytes', 'archive_sha256', 'release_id', 'asset_id'}
    if type(recovery) is not dict or set(recovery) != fields:
        raise ValueError('recovery lock has unexpected or missing fields')
    for key, value in fixed.items():
        if type(recovery[key]) is not type(value) or recovery[key] != value:
            raise ValueError(f'recovery lock mismatch: {key}')
    for key in ('archive_bytes', 'release_id', 'asset_id'):
        if type(recovery[key]) is not int or not 0 < recovery[key] < 2**63:
            raise ValueError(f'recovery lock requires a positive integer: {key}')
    if type(recovery['archive_sha256']) is not str or not SHA256.fullmatch(recovery['archive_sha256']):
        raise ValueError('recovery lock has invalid archive SHA-256')
    if lock['abi'] != '1f3bb5a0' or lock['inputs_available'] is not False:
        raise ValueError('unexpected original ABI or input policy')
    rows = lock['images']
    manifest = lock['recorder_bundle']['manifest_images']
    by_member = {m['file']: m for m in manifest}
    if len(by_member) != len(manifest):
        raise ValueError('duplicate recorder manifest member')
    if len(rows) != 25 or any(len({r[key] for r in rows}) != 25
                              for key in ('file', 'module', 'recorder_member')):
        raise ValueError('exactly 25 unique selected sources are required')
    for row in rows:
        name = row['file']
        if type(name) is not str or not BASENAME.fullmatch(name):
            raise ValueError('invalid canonical basename')
        record = by_member[row['recorder_member']]
        for key in ('module', 'family', 'build_id', 'translations', 'sha256'):
            if row[key] != record[key] or type(row[key]) is not type(record[key]):
                raise ValueError(f'{name}: original lock/manifest mismatch: {key}')
        if (record['abi'] != lock['abi'] or row['recorder_symbol'] != record['symbol']
                or type(row['recorder_bytes']) is not int or row['recorder_bytes'] <= 0
                or row['recorder_bytes'] != record['size']
                or type(row['translations']) is not int or row['translations'] <= 0
                or type(row['sha256']) is not str or not SHA256.fullmatch(row['sha256'])
                or not re.fullmatch(r'[0-9a-f]{40}', row['build_id'])
                or not re.fullmatch(r'_ish_aot_module_\w+', row['recorder_symbol'])):
            raise ValueError(f'{name}: inconsistent selected image metadata')
        old = row.get('supersedes_sha256')
        if old is not None and (type(old) is not str or not SHA256.fullmatch(old)):
            raise ValueError(f'{name}: invalid superseded SHA-256')
    return lock, recovery


def hash_stream(source, expected_size=None, output=None):
    digest, size = hashlib.sha256(), 0
    while True:
        limit = CHUNK if expected_size is None else min(CHUNK, expected_size - size + 1)
        data = source.read(limit)
        if not data:
            break
        size += len(data)
        if expected_size is not None and size > expected_size:
            raise ValueError('input exceeds locked size')
        digest.update(data)
        if output is not None:
            output.write(data)
    if expected_size is not None and size != expected_size:
        raise ValueError(f'input size mismatch: expected {expected_size}, got {size}')
    return digest.hexdigest(), size


def destination_state(path):
    try:
        value = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(value.st_mode):
        raise ValueError(f'{path.name}: refusing non-regular destination')
    return value.st_dev, value.st_ino, value.st_size, value.st_mtime_ns


def import_recovery(archive, aot):
    aot, archive = Path(aot), Path(archive)
    lock, recovery = load_locks(aot)
    rows = lock['images']
    records = {m['file']: m for m in lock['recorder_bundle']['manifest_images']}
    stage = Path(tempfile.mkdtemp(prefix='.aojit-recovery-', dir=aot))
    backups, installed = [], []
    retain_stage = False
    try:
        staged_zip = stage / 'recovery.zip'
        with archive.open('rb') as source, staged_zip.open('xb') as output:
            digest, _ = hash_stream(source, recovery['archive_bytes'], output)
        if digest != recovery['archive_sha256']:
            raise ValueError('recovery archive SHA-256 mismatch')
        staged_sources = {}
        with zipfile.ZipFile(staged_zip) as source_zip:
            entries = source_zip.infolist()
            members = {entry.filename: entry for entry in entries}
            if len(entries) != 25 or len(members) != 25 or set(members) != {r['file'] for r in rows}:
                raise ValueError('ZIP must contain exactly the 25 canonical basenames')
            for row in rows:
                name, entry = row['file'], members[row['file']]
                kind = stat.S_IFMT(entry.external_attr >> 16)
                if (kind not in (0, stat.S_IFREG) or entry.is_dir() or entry.flag_bits & 1
                        or entry.file_size != row['recorder_bytes']):
                    raise ValueError(f'{name}: invalid ZIP type, encryption or size')
                staged = stage / name
                with source_zip.open(entry) as source, staged.open('xb') as output:
                    digest, size = hash_stream(source, row['recorder_bytes'], output)
                if digest != row['sha256'] or size != row['recorder_bytes']:
                    raise ValueError(f'{name}: selected source SHA-256/size mismatch')
                actual, record = info(str(staged)), records[row['recorder_member']]
                for key in ('abi', 'module', 'family', 'build_id', 'symbol', 'translations'):
                    if actual[key] != record[key]:
                        raise ValueError(f'{name}: manifest/header mismatch: {key}')
                staged_sources[name] = staged
        pending = []
        for row in rows:
            target = aot / row['file']
            state = destination_state(target)
            if state is not None:
                descriptor = os.open(target, os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0))
                with os.fdopen(descriptor, 'rb') as source:
                    current, _ = hash_stream(source)
                if destination_state(target) != state:
                    raise ValueError(f'{target.name}: destination changed during validation')
                if current == row['sha256']:
                    continue
                if current != row.get('supersedes_sha256'):
                    raise ValueError(f'{target.name}: unrecognized existing destination')
            pending.append((staged_sources[row['file']], target, state))
        for source, target, state in pending:
            if destination_state(target) != state:
                raise ValueError(f'{target.name}: destination changed before installation')
            if state is not None:
                backup = stage / (target.name + '.previous')
                os.replace(target, backup)
                backups.append((backup, target))
            os.replace(source, target)
            installed.append(target)
        print(f'PASS: recovery ZIP digest/size and 25 selected source hashes/headers verified; {len(pending)} installed.')
        print('Original recorder ZIP and the 3 excluded sources were not verified or imported.')
        return len(pending)
    except BaseException as original:
        failures = []
        for target in reversed(installed):
            try:
                target.unlink()
            except OSError as exc:
                failures.append(str(exc))
        for backup, target in reversed(backups):
            try:
                os.replace(backup, target)
            except OSError as exc:
                failures.append(str(exc))
        if failures:
            retain_stage = True
            note = f'Rollback incomplete; preserved stage/backups at {stage}: {failures}'
            if hasattr(original, 'add_note'):
                original.add_note(note)
            print(note, file=sys.stderr)
        raise
    finally:
        if not retain_stage:
            shutil.rmtree(stage, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--aot-dir', type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    try:
        import_recovery(args.archive, args.aot_dir)
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile, RuntimeError) as exc:
        parser.exit(2, f'ERROR: {exc}\n')


if __name__ == '__main__':
    main()
