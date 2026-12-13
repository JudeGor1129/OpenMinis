#!/usr/bin/env python3
"""Fetch only the byte-for-byte original embedded-toolchain public recovery ZIP.

No tokens, ambient proxies, automatic redirects, extraction or verification flags.
The original prepare-embedded-toolchain.sh gates must still run on this ZIP.
"""
import argparse
import hashlib
from http.client import HTTPException
import json
import os
from pathlib import Path
import re
import stat
import tempfile
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

REPOSITORY = 'JudeGor1129/OpenMinis'
COMMIT = '341aa741761a6520adc02a1ec47dd6fb5a272a31'
TAG = 'embedded-toolchain-run101-recovery-20261213'
RUN_ID = 45829292854
ARTIFACT_ID = 15135440340
ARTIFACT_NAME = 'OpenMinis-iOS-toolchain-' + COMMIT
ARCHIVE_BYTES = 172029696
ARCHIVE_SHA256 = 'f1ec8d55535601bd6b71fa563b5c46743cb7efddd7bf0310d179eed48e660dc6'
API = 'https://api.github.com/repos/' + REPOSITORY + '/'
DOWNLOAD_URL = ('https://github.com/' + REPOSITORY + '/releases/download/'
                + TAG + '/' + ARTIFACT_NAME + '.zip')
STORAGE = {'release-assets.githubusercontent.com', 'objects.githubusercontent.com'}
UA = 'OpenMinis-Original-Embedded-Toolchain-Recovery/1'
MAX_JSON = 1024 * 1024
MAX_REDIRECTS = 4
ROOT = Path(__file__).resolve().parents[2]


def strict_json(body):
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError('duplicate JSON key')
            result[key] = value
        return result

    def constant(_):
        raise ValueError('non-finite JSON number')

    if type(body) is bytes:
        body = body.decode('utf-8')
    return json.loads(body, object_pairs_hook=pairs, parse_constant=constant)


def shape(value, expected):
    """Exact dictionary keys, list element types and scalars; bool is not int."""
    if type(expected) is dict:
        if type(value) is not dict or set(value) != set(expected):
            raise ValueError('unexpected lock object shape')
        for key, child in expected.items():
            shape(value[key], child)
    elif type(expected) is list:
        if type(value) is not list or not value:
            raise ValueError('unexpected lock list shape')
        for child in value:
            shape(child, expected[0])
    elif type(value) is not expected:
        raise ValueError('unexpected lock field type')


def fixed_equal(actual, expected):
    return type(actual) is type(expected) and actual == expected


def require_fields(record, expected, label):
    if type(record) is not dict:
        raise ValueError(label + ' must be an object')
    for key, value in expected.items():
        if not fixed_equal(record.get(key), value):
            raise ValueError(label + ' mismatch: ' + key)


def load_locks(root=ROOT):
    root = Path(root) / 'toolchain-build'
    original = strict_json((root / 'verified-toolchain-lock.json').read_bytes())
    recovery = strict_json((root / 'embedded-toolchain-recovery.json').read_bytes())
    shape(original, {
        'schema': int, 'repository': str, 'workflow_run_id': int, 'head_sha': str,
        'artifact': {'id': int, 'name': str, 'archive_sha256': str, 'expires_at': str},
        'manifest': {'path': str, 'sha256': str, 'schema': int,
                     'architectures': [str], 'llvm_commit': str, 'minimum_ios': str,
                     'archives': {'libomllvm-arm64.a': {'arch': str, 'bytes': int, 'sha256': str},
                                  'libomllvm-arm64e.a': {'arch': str, 'bytes': int, 'sha256': str},
                                  'libomld64.a': {'bytes': int, 'sha256': str}}},
        'enabled_link_report': {'path': str, 'sha256': str, 'check': str,
                               'probe_minimum_ios': str, 'result_architectures': [str],
                               'result_filetypes': [int], 'not_tested': [str]}})
    require_fields(original, {'schema': 1, 'repository': REPOSITORY,
                             'workflow_run_id': RUN_ID, 'head_sha': COMMIT}, 'original lock')
    require_fields(original['artifact'], {'id': ARTIFACT_ID, 'name': ARTIFACT_NAME,
                                         'archive_sha256': ARCHIVE_SHA256}, 'original artifact')
    expected = {
        'schema': 1, 'kind': 'original-artifact-byte-for-byte',
        'repository': original['repository'], 'tag': TAG,
        'source_commit': original['head_sha'],
        'original_workflow_run_id': original['workflow_run_id'],
        'original_artifact_id': original['artifact']['id'],
        'asset': original['artifact']['name'] + '.zip',
        'archive_bytes': ARCHIVE_BYTES,
        'archive_sha256': original['artifact']['archive_sha256']}
    if type(recovery) is not dict or set(recovery) != set(expected) | {'release_id', 'asset_id'}:
        raise ValueError('unexpected recovery lock shape')
    require_fields(recovery, expected, 'recovery lock')
    for key in ('release_id', 'asset_id'):
        if type(recovery[key]) is not int or recovery[key] <= 0:
            raise ValueError('invalid recovery release/asset ID')
    return original, recovery


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def public_opener():
    # Disable ambient proxy credentials as well as automatic redirect handling.
    return build_opener(ProxyHandler({}), NoRedirect())


def open_response(opener, url, headers, timeout):
    try:
        response = opener.open(Request(url, headers=headers), timeout=timeout)
    except HTTPError as error:
        response = error
    except (OSError, ValueError, HTTPException):
        raise ValueError('public GitHub request failed') from None
    if response.geturl() != url or type(response.getcode()) is not int:
        response.close()
        raise ValueError('automatic redirect or invalid response status')
    return response


def bounded_json(opener, url):
    response = open_response(opener, url, {
        'User-Agent': UA, 'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28'}, 45)
    try:
        if response.getcode() != 200:
            raise ValueError('unexpected GitHub metadata status')
        body = response.read(MAX_JSON + 1)
        if len(body) > MAX_JSON:
            raise ValueError('GitHub metadata exceeds size bound')
        value = strict_json(body)
        if type(value) is not dict:
            raise ValueError('GitHub metadata must be an object')
        return value
    except (OSError, HTTPException):
        raise ValueError('GitHub metadata read failed') from None
    finally:
        response.close()


def release_metadata(opener, recovery):
    release = bounded_json(opener, API + 'releases/' + str(recovery['release_id']))
    require_fields(release, {'id': recovery['release_id'], 'tag_name': TAG,
                            'target_commitish': COMMIT, 'draft': False,
                            'prerelease': True}, 'release')
    assets = release.get('assets')
    if type(assets) is not list or any(type(asset) is not dict for asset in assets):
        raise ValueError('invalid release asset list')
    matches = [asset for asset in assets if
               asset.get('id') == recovery['asset_id'] or asset.get('name') == recovery['asset']]
    if len(matches) != 1:
        raise ValueError('recovery asset must be unique by both name and ID')
    require_fields(matches[0], {
        'id': recovery['asset_id'], 'name': recovery['asset'],
        'size': recovery['archive_bytes'], 'digest': 'sha256:' + recovery['archive_sha256'],
        'state': 'uploaded', 'browser_download_url': DOWNLOAD_URL}, 'release asset')
    ref = bounded_json(opener, API + 'git/ref/tags/' + TAG)
    require_fields(ref, {'ref': 'refs/tags/' + TAG}, 'Git tag ref')
    require_fields(ref.get('object'), {'type': 'commit', 'sha': COMMIT}, 'lightweight Git tag')
    return DOWNLOAD_URL


def storage_url(location):
    try:
        if type(location) is not str or not location.isascii():
            raise ValueError('non-ASCII redirect')
        parsed = urlsplit(location)
        valid = (location.startswith('https://') and parsed.scheme == 'https'
                 and parsed.hostname in STORAGE and parsed.username is None
                 and parsed.password is None and parsed.port in (None, 443)
                 and parsed.netloc in STORAGE | {host + ':443' for host in STORAGE}
                 and not parsed.fragment and '#' not in location and bool(parsed.path)
                 and '\\' not in location
                 and not any(ord(char) < 33 or ord(char) == 127 for char in location))
    except (ValueError, TypeError):
        valid = False
    if not valid:
        # A redirect can include a short-lived signed query: never print it.
        raise ValueError('unexpected public release storage redirect') from None
    return location


def asset_response(opener):
    url = DOWNLOAD_URL
    for hop in range(MAX_REDIRECTS + 1):
        response = open_response(opener, url, {'User-Agent': UA}, 180)
        status = response.getcode()
        if status == 200:
            return response
        try:
            if status not in (301, 302, 303, 307, 308):
                raise ValueError('unexpected public asset response status')
            if hop == MAX_REDIRECTS:
                raise ValueError('excessive public release redirects')
            locations = response.headers.get_all('Location') if hasattr(response.headers, 'get_all') else None
            if locations is not None and len(locations) != 1:
                raise ValueError('ambiguous public release redirect')
            url = storage_url(response.headers.get('Location', ''))
        finally:
            response.close()
    raise ValueError('excessive public release redirects')


def regular_destination(output):
    try:
        mode = output.lstat().st_mode
    except FileNotFoundError:
        return
    if not stat.S_ISREG(mode):
        raise ValueError('refusing non-regular recovery archive destination')


def hash_stream(response, expected_bytes, destination):
    digest = hashlib.sha256()
    total = 0
    while True:
        # At most one byte beyond the expected bound is ever read or retained.
        chunk = response.read(min(1024 * 1024, expected_bytes - total + 1))
        if not chunk:
            break
        total += len(chunk)
        if total > expected_bytes:
            raise ValueError('recovery archive exceeds locked size')
        digest.update(chunk)
        destination.write(chunk)
    if total != expected_bytes:
        raise ValueError('recovery archive shorter than locked size')
    return digest.hexdigest(), total


def download_archive(opener, output, expected_bytes, expected_sha256):
    """Pure transfer seam for small offline fixtures; CLI gets limits only from locks."""
    if type(expected_bytes) is not int or expected_bytes <= 0:
        raise ValueError('invalid expected archive size')
    if type(expected_sha256) is not str or not re.fullmatch(r'[0-9a-f]{64}', expected_sha256):
        raise ValueError('invalid expected archive digest')
    output = Path(output)
    regular_destination(output)
    temporary = None
    try:
        response = asset_response(opener)
        try:
            length = response.headers.get('Content-Length')
            if length is not None and (not re.fullmatch(r'[0-9]+', length)
                                       or int(length) != expected_bytes):
                raise ValueError('public asset Content-Length mismatch')
            encoding = response.headers.get('Content-Encoding')
            if encoding is not None and encoding.lower() != 'identity':
                raise ValueError('unexpected public asset content encoding')
            with tempfile.NamedTemporaryFile(prefix='.embedded-toolchain-recovery-',
                                             suffix='.part', dir=output.parent,
                                             delete=False) as handle:
                temporary = Path(handle.name)
                digest, total = hash_stream(response, expected_bytes, handle)
                if digest != expected_sha256:
                    raise ValueError('recovery archive SHA-256 mismatch')
                handle.flush()
                os.fsync(handle.fileno())
        finally:
            response.close()
        # Recheck after I/O; atomic replace never follows a destination symlink.
        regular_destination(output)
        os.replace(temporary, output)
        return digest, total
    except (OSError, HTTPException):
        raise ValueError('public recovery archive transfer failed') from None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def fetch_recovery(output=None, root=ROOT, opener=None):
    _, recovery = load_locks(root)
    if output is not None:
        regular_destination(Path(output))
    opener = public_opener() if opener is None else opener
    release_metadata(opener, recovery)
    if output is None:
        print('PASS: original recovery release/tag/asset metadata match locks (ZIP not downloaded)')
        return
    digest, total = download_archive(opener, output, recovery['archive_bytes'],
                                     recovery['archive_sha256'])
    print(f'PASS: original recovery ZIP downloaded; {total} bytes; SHA-256 {digest}')
    print('Run original prepare-embedded-toolchain.sh with OM_EMBEDDED_TOOLCHAIN_ARCHIVE; '
          'no runtime verification was performed.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--check-metadata', action='store_true')
    mode.add_argument('--output', type=Path)
    args = parser.parse_args()
    try:
        fetch_recovery(args.output)
    except (OSError, ValueError, KeyError, TypeError, OverflowError, HTTPException, RecursionError):
        # Deliberately omit exception/URL bodies: HTTP failures may carry signed URLs.
        parser.exit(2, 'ERROR: original embedded-toolchain recovery fetch failed\n')


if __name__ == '__main__':
    main()
