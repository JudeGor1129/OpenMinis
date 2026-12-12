#!/usr/bin/env python3
"""Download an explicitly selected, fixed public recovery release. No credentials."""
import argparse
import os
import tempfile
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from import_recovery import load_locks, strict_json, hash_stream

UA = 'Minis-AOJIT-Selected25-Recovery'
API = 'https://api.github.com/repos/JudeGor1129/OpenMinis/'
STORAGE = {'release-assets.githubusercontent.com', 'objects.githubusercontent.com'}


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def bounded_json(opener, url):
    with opener.open(Request(url, headers={'User-Agent': UA, 'Accept': 'application/vnd.github+json',
                                          'X-GitHub-Api-Version': '2022-11-28'}), timeout=45) as response:
        if response.getcode() != 200:
            raise ValueError('unexpected GitHub metadata response')
        body = response.read(1024 * 1024 + 1)
    if len(body) > 1024 * 1024:
        raise ValueError('release metadata exceeds size bound')
    return strict_json(body)


def fixed_equal(actual, expected):
    return type(actual) is type(expected) and actual == expected


def release_metadata(opener, recovery):
    release = bounded_json(opener, API + 'releases/' + str(recovery['release_id']))
    for key, value in {'id': recovery['release_id'], 'tag_name': recovery['tag'],
                       'target_commitish': recovery['source_commit'], 'draft': False,
                       'prerelease': True}.items():
        if not fixed_equal(release.get(key), value):
            raise ValueError('release identity mismatch: ' + key)
    assets = release.get('assets')
    if type(assets) is not list:
        raise ValueError('missing release asset list')
    matches = [a for a in assets if type(a) is dict and
               (a.get('id') == recovery['asset_id'] or a.get('name') == recovery['asset'])]
    if len(matches) != 1:
        raise ValueError('recovery asset must be unique')
    asset = matches[0]
    url = f"https://github.com/{recovery['repository']}/releases/download/{recovery['tag']}/{recovery['asset']}"
    for key, value in {'id': recovery['asset_id'], 'name': recovery['asset'],
                       'size': recovery['archive_bytes'], 'digest': 'sha256:' + recovery['archive_sha256'],
                       'state': 'uploaded', 'browser_download_url': url}.items():
        if not fixed_equal(asset.get(key), value):
            raise ValueError('release asset mismatch: ' + key)
    ref = bounded_json(opener, API + 'git/ref/tags/' + recovery['tag'])
    if (ref.get('ref') != 'refs/tags/' + recovery['tag'] or
            ref.get('object', {}).get('type') != 'commit' or
            ref.get('object', {}).get('sha') != recovery['source_commit']):
        raise ValueError('dependency tag no longer points to locked source commit')
    return url


def storage_url(location):
    try:
        url = urlsplit(location)
        good = (url.scheme == 'https' and url.hostname in STORAGE and
                not url.username and not url.password and url.port in (None, 443) and
                not url.fragment and bool(url.path) and
                not any(ord(c) < 33 or ord(c) == 127 for c in location))
    except ValueError:
        good = False
    if not good:
        # Do not expose signed storage URLs in exceptions/logs.
        raise ValueError('unexpected public release storage redirect')
    return location


def asset_response(opener, url):
    # Initial URL is constructed from the validated fixed identity, never input URLs.
    for hop in range(4):
        try:
            response = opener.open(Request(url, headers={'User-Agent': UA}), timeout=180)
        except HTTPError as exc:
            try:
                if exc.code not in (301, 302, 303, 307, 308) or hop == 3:
                    raise ValueError('public recovery asset HTTP failure: ' + str(exc.code)) from None
                url = storage_url(exc.headers.get('Location', ''))
            finally:
                exc.close()
        else:
            if response.getcode() != 200:
                response.close()
                raise ValueError('unexpected public asset response status')
            return response
    raise ValueError('excessive release redirects')


def fetch_recovery(output=None, aot=None, opener=None):
    aot = Path(aot) if aot is not None else Path(__file__).resolve().parents[1]
    _, recovery = load_locks(aot)
    opener = opener if opener is not None else build_opener(NoRedirect)
    url = release_metadata(opener, recovery)
    if output is None:
        print('PASS: recovery release/tag/asset metadata match independent lock (ZIP not downloaded)')
        return
    output = Path(output)
    if output.is_symlink() or (output.exists() and not output.is_file()):
        raise ValueError('refusing non-regular recovery archive destination')
    temporary = None
    try:
        with asset_response(opener, url) as response:
            with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as file:
                temporary = Path(file.name)
                sha, total = hash_stream(response, recovery['archive_bytes'], file)
                file.flush()
                os.fsync(file.fileno())
        if sha != recovery['archive_sha256']:
            raise ValueError('recovery archive SHA-256 mismatch')
        temporary.replace(output)
        print(f"PASS: independent recovery ZIP downloaded; {total} bytes; SHA-256 {sha}")
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--output', type=Path)
    mode.add_argument('--check-metadata', action='store_true')
    args = parser.parse_args()
    try:
        fetch_recovery(args.output)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.exit(2, f'ERROR: {type(exc).__name__}: recovery fetch failed\n')
