#!/usr/bin/env python3
"""Offline execution tests for recovery metadata/download safety, no real network."""
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
from urllib.error import HTTPError
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'deps/aot/tools'))
import fetch_recovery as f
import import_recovery as imp
COUNT = 0


def run_tests():
    global COUNT
    with tempfile.TemporaryDirectory(prefix='aojit-fetch-test-') as folder:
        aot = Path(folder)
        shutil.copy2(ROOT / 'scripts/ios15/fixtures/aojit-run16.images.lock.json', aot / 'images.lock.json')
        recovery = json.loads((ROOT / 'deps/aot/recovery.lock.json').read_text())
        data = b'independent archive test bytes'
        recovery['archive_bytes'] = len(data)
        recovery['archive_sha256'] = hashlib.sha256(data).hexdigest()
        (aot / 'recovery.lock.json').write_text(json.dumps(recovery))
        url = f"https://github.com/{recovery['repository']}/releases/download/{recovery['tag']}/{recovery['asset']}"
        base = {'id': recovery['release_id'], 'tag_name': recovery['tag'],
                'target_commitish': recovery['source_commit'], 'draft': False, 'prerelease': True,
                'assets': [{'id': recovery['asset_id'], 'name': recovery['asset'],
                            'size': len(data), 'digest': 'sha256:' + recovery['archive_sha256'],
                            'state': 'uploaded', 'browser_download_url': url}]}
        ref = {'ref': 'refs/tags/' + recovery['tag'],
               'object': {'type': 'commit', 'sha': recovery['source_commit']}}

        class Response(io.BytesIO):
            def getcode(self): return 200
            def read(self, size=-1):
                assert 0 < size <= 1024 * 1024 + 1, 'unbounded read'
                return super().read(size)

        class Opener:
            def __init__(self, release=None, reference=None, body=None, redirects=None):
                self.release = base if release is None else release
                self.reference = ref if reference is None else reference
                self.body = data if body is None else body
                self.redirects = ['https://release-assets.githubusercontent.com/test/file?sig=fake'] if redirects is None else redirects
                self.requests = []
                self.hop = 0

            def open(self, request, timeout):
                assert timeout > 0
                headers = {k.lower(): v for k, v in request.header_items()}
                assert 'authorization' not in headers and 'cookie' not in headers
                self.requests.append(request.full_url)
                if request.full_url == f.API + 'releases/' + str(recovery['release_id']):
                    return Response(json.dumps(self.release).encode())
                if request.full_url == f.API + 'git/ref/tags/' + recovery['tag']:
                    return Response(json.dumps(self.reference).encode())
                if self.hop < len(self.redirects):
                    location = self.redirects[self.hop]
                    self.hop += 1
                    raise HTTPError(request.full_url, 302, 'test', {'Location': location}, io.BytesIO())
                return Response(self.body)

        output = aot / 'download.zip'
        def rejected(label, opener):
            global COUNT
            output.write_bytes(b'previous content')
            before = set(aot.iterdir())
            try:
                f.fetch_recovery(output, aot, opener)
            except ValueError:
                pass
            else:
                raise AssertionError('accepted negative case: ' + label)
            assert output.read_bytes() == b'previous content', label
            assert set(aot.iterdir()) == before, label + ': leaked temp'
            COUNT += 1

        with patch.dict(os.environ, {'AOJIT_ARTIFACT_TOKEN': 'sentinel-not-to-leak', 'GH_TOKEN': 'sentinel-not-to-leak'}):
            op = Opener()
            f.fetch_recovery(output, aot, op)
            assert output.read_bytes() == data and len(op.requests) == 4
            COUNT += 1
            op = Opener()
            f.fetch_recovery(None, aot, op)
            assert len(op.requests) == 2
            COUNT += 1
            f.fetch_recovery(output, aot, Opener(redirects=[]))
            assert output.read_bytes() == data
            COUNT += 1
            f.fetch_recovery(output, aot, Opener(redirects=['https://objects.githubusercontent.com/one', 'https://release-assets.githubusercontent.com/two']))
            assert output.read_bytes() == data
            COUNT += 1

        for key, value in [('id', 1), ('tag_name', 'wrong'), ('target_commitish', '0'*40),
                           ('draft', True), ('prerelease', False), ('draft', 0)]:
            meta = copy.deepcopy(base); meta[key] = value
            rejected('release ' + key, Opener(release=meta))
        for key, value in [('id', 1), ('name', 'wrong.zip'), ('size', len(data)+1), ('size', True),
                           ('digest', 'sha256:'+'0'*64), ('state', 'new'),
                           ('browser_download_url', 'https://evil.invalid/file')]:
            meta = copy.deepcopy(base);meta['assets'][0][key] = value
            rejected('asset ' + key, Opener(release=meta))
        meta = copy.deepcopy(base);meta['assets'].append(copy.deepcopy(meta['assets'][0]))
        rejected('duplicate asset', Opener(release=meta))
        meta = copy.deepcopy(ref);meta['object']['sha'] = '0'*40
        rejected('tag moved', Opener(reference=meta))
        for location in ['http://release-assets.githubusercontent.com/file', 'https://evil.invalid/file',
                         'https://release-assets.githubusercontent.com.evil.invalid/file',
                         'https://user:pass@release-assets.githubusercontent.com/file',
                         'https://release-assets.githubusercontent.com:444/file',
                         'https://release-assets.githubusercontent.com/file#fragment',
                         '//release-assets.githubusercontent.com/file',
                         'https://release-assets.githubusercontent.com/space in-path',
                         'https://api.github.com/repos/something', '']:
            rejected('redirect', Opener(redirects=[location]))
        rejected('too many redirects', Opener(redirects=['https://objects.githubusercontent.com/a'] * 4))
        rejected('oversize', Opener(body=data+b'x'))
        rejected('truncated', Opener(body=data[:-1]))
        rejected('wrong digest', Opener(body=b'x'*len(data)))
        output.unlink(); output.symlink_to(aot / 'absent')
        try:
            f.fetch_recovery(output, aot, Opener())
        except ValueError:
            pass
        else:
            raise AssertionError('dangling destination symlink accepted')
        assert output.is_symlink() and not (aot / 'absent').exists()
        COUNT += 1
        assert hashlib.sha256((aot/'images.lock.json').read_bytes()).hexdigest() == imp.ORIGINAL_LOCK_SHA256
    print(f'PASS: {COUNT} recovery fetch tests (real production downloader, fake network, bounded reads, no credentials)')


if __name__ == '__main__':
    run_tests()
