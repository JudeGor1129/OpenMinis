#!/usr/bin/env python3
"""Offline negative tests: real downloader/metadata, tiny bytes, no live GitHub.

Only download_archive's explicit size/hash parameters use small fixtures. Production
load_locks always checks the original 172029696-byte archive and its pinned SHA.
"""
import copy
from email.message import Message
import hashlib
from http.client import BadStatusLine, IncompleteRead
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, ProxyHandler

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    'embedded_recovery', ROOT / 'scripts/ios15/fetch-embedded-toolchain-recovery.py')
f = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(f)
DATA = b'original ZIP tiny offline fixture\x00\xff\n'
SHA = hashlib.sha256(DATA).hexdigest()
STORAGE = 'https://release-assets.githubusercontent.com/github-production-release-asset/fixture?sig=SECRET'
ORIGINAL = (ROOT / 'toolchain-build/verified-toolchain-lock.json').read_bytes()


def recovery_lock():
    return {'schema': 1, 'kind': 'original-artifact-byte-for-byte',
            'repository': f.REPOSITORY, 'tag': f.TAG, 'source_commit': f.COMMIT,
            'original_workflow_run_id': f.RUN_ID, 'original_artifact_id': f.ARTIFACT_ID,
            'release_id': 101, 'asset_id': 202, 'asset': f.ARTIFACT_NAME + '.zip',
            'archive_bytes': f.ARCHIVE_BYTES, 'archive_sha256': f.ARCHIVE_SHA256}


def metadata(recovery=None):
    r = recovery if recovery is not None else recovery_lock()
    release = {'id': r['release_id'], 'tag_name': f.TAG, 'target_commitish': f.COMMIT,
               'draft': False, 'prerelease': True, 'assets': [{
                   'id': r['asset_id'], 'name': r['asset'], 'size': r['archive_bytes'],
                   'digest': 'sha256:' + r['archive_sha256'], 'state': 'uploaded',
                   'browser_download_url': f.DOWNLOAD_URL}]}
    ref = {'ref': 'refs/tags/' + f.TAG,
           'object': {'type': 'commit', 'sha': f.COMMIT}}
    return release, ref


class Response(io.BytesIO):
    def __init__(self, body=b'', status=200, headers=None, url=None, on_read=None):
        super().__init__(body)
        self.status, self.url, self.on_read = status, url, on_read
        self.headers = Message()
        for key, value in (headers or {}).items():
            self.headers[key] = value
        self.read_sizes = []
        self.bytes_read = 0
        self.close_count = 0

    def getcode(self):
        return self.status

    def geturl(self):
        return self.url

    def read(self, size=-1):
        if size <= 0:
            raise AssertionError('unbounded read')
        self.read_sizes.append(size)
        if self.on_read:
            self.on_read()
        data = super().read(size)
        self.bytes_read += len(data)
        return data

    def close(self):
        self.close_count += 1
        super().close()


class FakeNetwork:
    def __init__(self, *responses):
        self.responses = list(responses)
        self.calls = []
        self.used = []

    def open(self, request, timeout):
        self.calls.append((request, timeout))
        if not self.responses:
            raise AssertionError('unexpected request')
        response = self.responses.pop(0)
        self.used.append(response)
        if isinstance(response, BaseException):
            raise response
        if response.url is None:
            response.url = request.full_url
        return response

    def assert_closed(self, test):
        for response in self.used:
            if isinstance(response, Response):
                test.assertTrue(response.closed, 'unclosed fake response')
            elif isinstance(response, HTTPError):
                test.assertTrue(response.fp.closed, 'unclosed HTTPError response')


def json_response(value):
    return Response(json.dumps(value).encode('utf-8'))


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='embedded-recovery-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.locks = self.root / 'toolchain-build'
        self.locks.mkdir()
        self.original_path = self.locks / 'verified-toolchain-lock.json'
        self.recovery_path = self.locks / 'embedded-toolchain-recovery.json'
        self.output = self.root / 'archive.zip'
        self.reset_locks()

    def reset_locks(self):
        self.original_path.write_bytes(ORIGINAL)
        self.recovery_path.write_text(json.dumps(recovery_lock()), encoding='utf-8')

    def assert_rejected(self, function, *args):
        with self.assertRaises((ValueError, OSError, TypeError)):
            function(*args)

    def assert_download_failure(self, network, expected_sha=SHA, expected_bytes=len(DATA)):
        self.output.write_bytes(b'previous good ZIP')
        self.assert_rejected(f.download_archive, network, self.output, expected_bytes, expected_sha)
        self.assertEqual(self.output.read_bytes(), b'previous good ZIP')
        self.assertEqual(list(self.root.glob('.embedded-toolchain-recovery-*.part')), [])
        network.assert_closed(self)

    def test_01_original_and_recovery_lock_accept_exact_identity(self):
        original, recovery = f.load_locks(self.root)
        self.assertEqual(original, json.loads(ORIGINAL))
        self.assertEqual(recovery, recovery_lock())

    def test_02_every_recovery_fixed_field_is_bound(self):
        good = recovery_lock()
        for key, value in good.items():
            if key in ('release_id', 'asset_id'):
                continue
            with self.subTest(field=key):
                bad = copy.deepcopy(good)
                bad[key] = value + 1 if type(value) is int else value + '-changed'
                self.recovery_path.write_text(json.dumps(bad))
                self.assert_rejected(f.load_locks, self.root)
        for key in good:
            with self.subTest(missing=key):
                bad = copy.deepcopy(good)
                del bad[key]
                self.recovery_path.write_text(json.dumps(bad))
                self.assert_rejected(f.load_locks, self.root)
        self.recovery_path.write_text(json.dumps(dict(good, url='https://evil.invalid/')))
        self.assert_rejected(f.load_locks, self.root)

    def test_03_recovery_types_reject_bool_float_string_and_bad_ids(self):
        good = recovery_lock()
        for key, value in good.items():
            invalid = [None, [], {}, True, False, 1.0, '1'] if type(value) is int else [None, [], {}, 1, True]
            for replacement in invalid:
                with self.subTest(field=key, value=replacement):
                    bad = copy.deepcopy(good)
                    bad[key] = replacement
                    self.recovery_path.write_text(json.dumps(bad))
                    self.assert_rejected(f.load_locks, self.root)
        for key in ('release_id', 'asset_id'):
            for value in (0, -1):
                bad = copy.deepcopy(good)
                bad[key] = value
                self.recovery_path.write_text(json.dumps(bad))
                self.assert_rejected(f.load_locks, self.root)

    def test_04_original_binding_and_nested_shape_cannot_drift(self):
        good = json.loads(ORIGINAL)
        paths = [('schema',), ('repository',), ('head_sha',), ('workflow_run_id',),
                 ('artifact', 'id'), ('artifact', 'name'), ('artifact', 'archive_sha256')]
        for path in paths:
            with self.subTest(path=path):
                bad = copy.deepcopy(good)
                parent = bad if len(path) == 1 else bad[path[0]]
                value = parent[path[-1]]
                parent[path[-1]] = value + 1 if type(value) is int else value + 'x'
                self.original_path.write_text(json.dumps(bad))
                self.assert_rejected(f.load_locks, self.root)
        def scalar_paths(value, path=()):
            if type(value) is dict:
                for key, child in value.items():
                    yield from scalar_paths(child, path + (key,))
            elif type(value) is list:
                for index, child in enumerate(value):
                    yield from scalar_paths(child, path + (index,))
            else:
                yield path, value
        for path, value in scalar_paths(good):
            with self.subTest(type_path=path):
                bad = copy.deepcopy(good)
                parent = bad
                for key in path[:-1]:
                    parent = parent[key]
                parent[path[-1]] = True if type(value) is int else 1
                self.original_path.write_text(json.dumps(bad))
                self.assert_rejected(f.load_locks, self.root)
        for bad in ([], None, dict(good, unexpected=1), dict(good, artifact=[])):
            self.original_path.write_text(json.dumps(bad))
            self.assert_rejected(f.load_locks, self.root)

    def test_05_duplicate_json_and_nonfinite_numbers_rejected(self):
        for raw in (b'{"id":1,"id":1}', b'{"x":{"id":1,"id":2}}',
                    b'{"x":NaN}', b'{"x":Infinity}', b'{"x":-Infinity}', b'\xff', b'{'):
            with self.subTest(raw=raw):
                self.assert_rejected(f.strict_json, raw)
        for path, raw in ((self.original_path, ORIGINAL),
                          (self.recovery_path, json.dumps(recovery_lock()).encode())):
            self.reset_locks()
            path.write_bytes(raw[:-1] + b',"schema":1}')
            self.assert_rejected(f.load_locks, self.root)

    def test_06_small_fixture_never_weakens_production_locks(self):
        original = json.loads(ORIGINAL)
        recovery = recovery_lock()
        original['artifact']['archive_sha256'] = SHA
        recovery['archive_sha256'], recovery['archive_bytes'] = SHA, len(DATA)
        self.original_path.write_text(json.dumps(original))
        self.recovery_path.write_text(json.dumps(recovery))
        self.assert_rejected(f.load_locks, self.root)
        self.original_path.write_bytes(ORIGINAL)
        self.assert_rejected(f.load_locks, self.root)

    def test_07_metadata_accepts_and_requests_exact_public_endpoints(self):
        release, ref = metadata()
        network = FakeNetwork(json_response(release), json_response(ref))
        self.assertEqual(f.release_metadata(network, recovery_lock()), f.DOWNLOAD_URL)
        self.assertEqual([r.full_url for r, _ in network.calls], [
            f.API + 'releases/101', f.API + 'git/ref/tags/' + f.TAG])
        for request, timeout in network.calls:
            self.assertEqual(timeout, 45)
            self.assertEqual(set(k.lower() for k in dict(request.header_items())),
                             {'user-agent', 'accept', 'x-github-api-version'})
            self.assertEqual(request.get_method(), 'GET')
        network.assert_closed(self)

    def test_08_metadata_rejects_wrong_release_identity_and_types(self):
        good, ref = metadata()
        wrong = {'id': [102, True, 101.0, '101', None], 'tag_name': ['wrong', None],
                 'target_commitish': ['main', '0' * 40, None],
                 'draft': [True, 0, 'false', None], 'prerelease': [False, 1, 'true', None]}
        for key, replacements in wrong.items():
            for value in replacements:
                with self.subTest(field=key, value=value):
                    bad = copy.deepcopy(good)
                    bad[key] = value
                    network = FakeNetwork(json_response(bad), json_response(ref))
                    self.assert_rejected(f.release_metadata, network, recovery_lock())
                    self.assertEqual(len(network.calls), 1)
                    network.assert_closed(self)

    def test_09_metadata_rejects_wrong_asset_fields_and_ambiguous_matches(self):
        good, ref = metadata()
        wrong = {'id': [203, True, 202.0, '202', None], 'name': ['wrong.zip', None],
                 'size': [f.ARCHIVE_BYTES - 1, True, float(f.ARCHIVE_BYTES), None],
                 'digest': [None, SHA, 'sha256:' + '0' * 64], 'state': ['new', None],
                 'browser_download_url': ['https://evil.invalid/archive',
                                          f.DOWNLOAD_URL + '?token=x',
                                          f.DOWNLOAD_URL.replace('https:', 'http:'), None]}
        for key, replacements in wrong.items():
            for value in replacements:
                with self.subTest(field=key, value=value):
                    bad = copy.deepcopy(good)
                    bad['assets'][0][key] = value
                    network = FakeNetwork(json_response(bad), json_response(ref))
                    self.assert_rejected(f.release_metadata, network, recovery_lock())
                    network.assert_closed(self)
        asset = good['assets'][0]
        for assets in (None, {}, [], [None], [asset, copy.deepcopy(asset)],
                       [asset, {'id': asset['id'], 'name': 'other'}],
                       [asset, {'id': 999, 'name': asset['name']}],
                       [{'id': asset['id'], 'name': 'other'}, {'id': 999, 'name': asset['name']}]):
            network = FakeNetwork(json_response(dict(good, assets=assets)))
            self.assert_rejected(f.release_metadata, network, recovery_lock())
            network.assert_closed(self)

    def test_10_metadata_requires_exact_lightweight_commit_tag(self):
        release, good = metadata()
        bad_refs = [[], None, {}, dict(good, ref='refs/heads/main'),
                    dict(good, object=None), dict(good, object=[]),
                    dict(good, object={'type': 'tag', 'sha': f.COMMIT}),
                    dict(good, object={'type': 'commit', 'sha': '0' * 40}),
                    dict(good, object={'type': 'commit', 'sha': True})]
        for bad in bad_refs:
            with self.subTest(ref=bad):
                network = FakeNetwork(json_response(release), json_response(bad))
                self.assert_rejected(f.release_metadata, network, recovery_lock())
                network.assert_closed(self)

    def test_11_metadata_bounded_strict_json_status_redirect_and_closure(self):
        release, ref = metadata()
        bodies = [b'{"id":101,"id":101}', b'{"assets":[{"id":202,"id":202}]}',
                  b'{"id":NaN}', b'[]', b'null', b'{', b'\xff', b' ' * (f.MAX_JSON + 10)]
        for body in bodies:
            response = Response(body)
            network = FakeNetwork(response)
            self.assert_rejected(f.release_metadata, network, recovery_lock())
            self.assertLessEqual(response.bytes_read, f.MAX_JSON + 1)
            network.assert_closed(self)
        for status in (201, 301, 302, 403, 404, 429, 500, True):
            response = json_response(release)
            response.status = status
            network = FakeNetwork(response)
            self.assert_rejected(f.release_metadata, network, recovery_lock())
            self.assertEqual(len(network.calls), 1)
            network.assert_closed(self)
        response = json_response(release)
        response.url = 'https://evil.invalid/SECRET'
        network = FakeNetwork(response)
        self.assert_rejected(f.release_metadata, network, recovery_lock())
        network.assert_closed(self)
        body = io.BytesIO(b'error')
        error = HTTPError(f.API + 'releases/101', 302, 'SECRET',
                          {'Location': STORAGE}, body)
        network = FakeNetwork(error)
        self.assert_rejected(f.release_metadata, network, recovery_lock())
        self.assertTrue(body.closed)
        network.assert_closed(self)

    def test_12_small_download_has_real_sha_fsync_and_atomic_publication(self):
        self.output.write_bytes(b'previous good ZIP')
        checks = []
        def during_read():
            self.assertEqual(self.output.read_bytes(), b'previous good ZIP')
            checks.append(True)
        response = Response(DATA, headers={'Content-Length': str(len(DATA))}, on_read=during_read)
        network = FakeNetwork(response)
        with patch.object(f.os, 'fsync', wraps=os.fsync) as sync:
            self.assertEqual(f.download_archive(network, self.output, len(DATA), SHA), (SHA, len(DATA)))
            self.assertEqual(sync.call_count, 1)
        self.assertTrue(checks)
        self.assertEqual(hashlib.sha256(self.output.read_bytes()).hexdigest(), SHA)
        self.assertEqual(self.output.read_bytes(), DATA)
        self.assertEqual(list(self.root.glob('*.part')), [])
        self.assertEqual(list(self.root.glob('.embedded-toolchain-recovery-*.part')), [])
        network.assert_closed(self)

    def test_13_redirects_are_manual_bounded_and_credential_free(self):
        responses = [Response(status=302, headers={'Location': STORAGE})]
        for index in range(3):
            responses.append(Response(status=(301, 307, 308)[index], headers={
                'Location': 'https://objects.githubusercontent.com/archive/' + str(index) + '?sig=SECRET'}))
        responses.append(Response(DATA))
        network = FakeNetwork(*responses)
        self.assertEqual(f.download_archive(network, self.output, len(DATA), SHA), (SHA, len(DATA)))
        self.assertEqual(len(network.calls), 5)
        self.assertEqual(network.calls[0][0].full_url, f.DOWNLOAD_URL)
        for request, timeout in network.calls:
            self.assertEqual(set(k.lower() for k in dict(request.header_items())), {'user-agent'})
            self.assertEqual(timeout, 180)
            self.assertIsNone(request.data)
        network.assert_closed(self)
        for status in (301, 302, 303, 307, 308):
            error_body = io.BytesIO()
            error = HTTPError(f.DOWNLOAD_URL, status, 'redirect', {'Location': STORAGE}, error_body)
            network = FakeNetwork(error, Response(DATA))
            f.download_archive(network, self.output, len(DATA), SHA)
            self.assertTrue(error_body.closed)
            network.assert_closed(self)
        network = FakeNetwork(*[Response(status=302, headers={'Location': STORAGE}) for _ in range(5)])
        self.assert_download_failure(network)
        self.assertEqual(len(network.calls), 5)

    def test_14_unsafe_redirect_urls_are_never_followed_or_logged(self):
        invalid = ['', '/relative', '//objects.githubusercontent.com/path',
                   'http://objects.githubusercontent.com/path', 'file:///etc/passwd',
                   'https://evil.invalid/SECRET',
                   'https://objects.githubusercontent.com.evil.invalid/SECRET',
                   'https://objects.githubusercontent.com@evil.invalid/SECRET',
                   'https://user:SECRET@objects.githubusercontent.com/path',
                   'https://user@objects.githubusercontent.com/path',
                   'https://@objects.githubusercontent.com/path',
                   'https://objects.githubusercontent.com:80/path',
                   'https://objects.githubusercontent.com:444/path',
                   'https://objects.githubusercontent.com:bad/path',
                   'https://objects.githubusercontent.com./path',
                   'https://objects.githubusercontent.com/path#SECRET',
                   'https://objects.githubusercontent.com/path#',
                   'https://objects.githubusercontent.com',
                   'https://objects.githubusercontent.com/a\\b?sig=SECRET',
                   'https://objects.githubusercontent.com/\nSECRET',
                   'https://objects.githubusercontent.com/\tSECRET',
                   'https://objects.githubusercontent.com/ SECRET',
                   'https://objects.githubusercontent.com/\x7fSECRET',
                   'https://objects.githubusercontent.com/中文',
                   'https://github.com/other/release.zip', 'https://api.github.com/path']
        for location in invalid:
            with self.subTest(location=location):
                network = FakeNetwork(Response(status=302, headers={'Location': location}))
                self.output.write_bytes(b'previous good ZIP')
                with self.assertRaises(ValueError) as caught:
                    f.download_archive(network, self.output, len(DATA), SHA)
                self.assertNotIn('SECRET', str(caught.exception))
                self.assertNotIn('http', str(caught.exception))
                self.assertEqual(len(network.calls), 1)
                self.assertEqual(self.output.read_bytes(), b'previous good ZIP')
                network.assert_closed(self)
        for location in ('https://objects.githubusercontent.com/path?sig=SECRET',
                         'https://release-assets.githubusercontent.com:443/path?sig=SECRET'):
            self.assertEqual(f.storage_url(location), location)

    def test_15_short_long_corrupt_and_read_failure_preserve_existing_file(self):
        for payload, digest in ((DATA[:-1], SHA), (DATA + b'extra', SHA),
                                (b'x' * len(DATA), SHA), (DATA, '0' * 64)):
            with self.subTest(payload=payload, digest=digest):
                response = Response(payload)
                self.assert_download_failure(FakeNetwork(response), digest)
                self.assertLessEqual(response.bytes_read, len(DATA) + 1)
        def fail_read():
            raise OSError('signed-url=SECRET')
        self.assert_download_failure(FakeNetwork(Response(DATA, on_read=fail_read)))
        self.output.unlink()
        network = FakeNetwork(Response(DATA[:-1]))
        self.assert_rejected(f.download_archive, network, self.output, len(DATA), SHA)
        self.assertFalse(self.output.exists())
        network.assert_closed(self)

    def test_16_headers_and_http_status_fail_closed(self):
        for headers in ({'Content-Length': str(len(DATA) + 1)}, {'Content-Length': '0'},
                        {'Content-Length': '-1'}, {'Content-Length': ' 34'},
                        {'Content-Length': 'bad'}, {'Content-Encoding': 'gzip'}):
            with self.subTest(headers=headers):
                response = Response(DATA, headers=headers)
                self.assert_download_failure(FakeNetwork(response))
                self.assertEqual(response.bytes_read, 0)
        for status in (201, 204, 206, 300, 304, 400, 401, 403, 404, 500, True):
            self.assert_download_failure(FakeNetwork(Response(DATA, status=status)))
        self.assert_download_failure(FakeNetwork(Response(DATA, url=STORAGE)))
        error = HTTPError(STORAGE, 403, 'SECRET', {}, io.BytesIO(b'denied'))
        self.assert_download_failure(FakeNetwork(error))
        ambiguous = Response(status=302, headers={'Location': STORAGE})
        ambiguous.headers['Location'] = 'https://evil.invalid/SECRET'
        self.assert_download_failure(FakeNetwork(ambiguous))

    def test_17_symlink_directory_fifo_and_dangling_targets_rejected_pre_network(self):
        target = self.root / 'target.zip'
        target.write_bytes(b'do not change target')
        variants = ['symlink', 'dangling', 'directory', 'fifo']
        for kind in variants:
            with self.subTest(kind=kind):
                if kind == 'symlink':
                    self.output.symlink_to(target)
                elif kind == 'dangling':
                    self.output.symlink_to(self.root / 'missing.zip')
                elif kind == 'directory':
                    self.output.mkdir()
                else:
                    os.mkfifo(self.output)
                network = FakeNetwork()
                self.assert_rejected(f.download_archive, network, self.output, len(DATA), SHA)
                self.assertEqual(network.calls, [])
                self.assertEqual(target.read_bytes(), b'do not change target')
                if kind == 'directory':
                    self.output.rmdir()
                else:
                    self.output.unlink()

    def test_18_destination_rechecked_after_stream_and_temp_removed(self):
        target = self.root / 'target.zip'
        target.write_bytes(b'do not change target')
        changed = []
        def switch_destination():
            if not changed:
                self.output.symlink_to(target)
                changed.append(True)
        network = FakeNetwork(Response(DATA, on_read=switch_destination))
        self.assert_rejected(f.download_archive, network, self.output, len(DATA), SHA)
        self.assertTrue(self.output.is_symlink())
        self.assertEqual(target.read_bytes(), b'do not change target')
        self.assertEqual(list(self.root.glob('.embedded-toolchain-recovery-*.part')), [])
        network.assert_closed(self)

    def test_19_write_fsync_replace_and_temp_creation_failures_keep_output(self):
        for attribute in ('fsync', 'replace'):
            with self.subTest(failure=attribute):
                network = FakeNetwork(Response(DATA))
                with patch.object(f.os, attribute, side_effect=OSError('SECRET')):
                    self.assert_download_failure(network)
        network = FakeNetwork(Response(DATA))
        with patch.object(f.tempfile, 'NamedTemporaryFile', side_effect=OSError('SECRET')):
            self.assert_download_failure(network)
        self.output.write_bytes(b'previous good ZIP')
        missing = self.root / 'missing' / 'archive.zip'
        network = FakeNetwork(Response(DATA))
        self.assert_rejected(f.download_archive, network, missing, len(DATA), SHA)
        self.assertFalse(missing.exists())
        network.assert_closed(self)
        real_factory = f.tempfile.NamedTemporaryFile
        class BrokenWriter:
            def __init__(self, *args, **kwargs):
                self.file = real_factory(*args, **kwargs)
                self.name = self.file.name
            def __enter__(self):
                return self
            def __exit__(self, *args):
                self.file.close()
            def write(self, _):
                raise OSError('SECRET write failed')
        with patch.object(f.tempfile, 'NamedTemporaryFile', BrokenWriter):
            self.assert_download_failure(FakeNetwork(Response(DATA)))

    def test_20_invalid_pure_download_parameters_do_not_open_network(self):
        for size, sha in ((True, SHA), (0, SHA), (-1, SHA), (len(DATA) * 1.0, SHA),
                          ('34', SHA), (len(DATA), True), (len(DATA), SHA.upper()),
                          (len(DATA), '0' * 63), (len(DATA), SHA + '/evil')):
            network = FakeNetwork()
            self.assert_rejected(f.download_archive, network, self.output, size, sha)
            self.assertEqual(network.calls, [])

    def test_21_public_opener_has_no_ambient_proxy_auth_cookie_or_redirect(self):
        with patch.dict(os.environ, {'HTTPS_PROXY': 'http://user:SECRET@proxy.invalid:8080',
                                    'GH_TOKEN': 'SECRET', 'GITHUB_TOKEN': 'SECRET'}):
            opener = f.public_opener()
        self.assertFalse(any(type(h) is HTTPRedirectHandler for h in opener.handlers))
        redirects = [h for h in opener.handlers if isinstance(h, HTTPRedirectHandler)]
        self.assertEqual(len(redirects), 1)
        self.assertIsNone(redirects[0].redirect_request(None, None, None, None, None, None))
        self.assertFalse(any('Auth' in type(h).__name__ or 'Cookie' in type(h).__name__
                             for h in opener.handlers))
        self.assertFalse(any(isinstance(h, ProxyHandler) and h.proxies for h in opener.handlers))
        network = FakeNetwork(URLError('https://objects.githubusercontent.com/SECRET'))
        with self.assertRaises(ValueError) as caught:
            f.download_archive(network, self.output, len(DATA), SHA)
        self.assertNotIn('SECRET', str(caught.exception))

    def test_22_orchestration_loads_production_locks_and_metadata_before_transfer(self):
        release, ref = metadata()
        network = FakeNetwork(json_response(release), json_response(ref))
        capture = io.StringIO()
        with patch.object(sys, 'stdout', capture):
            f.fetch_recovery(root=self.root, opener=network)
        self.assertIn('ZIP not downloaded', capture.getvalue())
        self.assertEqual(len(network.calls), 2)
        network.assert_closed(self)
        network = FakeNetwork(json_response(release), json_response(ref), Response(DATA))
        self.output.write_bytes(b'previous good ZIP')
        self.assert_rejected(f.fetch_recovery, self.output, self.root, network)
        self.assertEqual(self.output.read_bytes(), b'previous good ZIP')
        network.assert_closed(self)
        # No mock of load_locks or transfer: tiny bytes fail production's size gate.
        self.recovery_path.write_text(json.dumps(dict(recovery_lock(), archive_bytes=len(DATA))))
        network = FakeNetwork()
        self.assert_rejected(f.fetch_recovery, self.output, self.root, network)
        self.assertEqual(network.calls, [])
        self.reset_locks()
        bad, ref = metadata()
        bad['prerelease'] = False
        network = FakeNetwork(json_response(bad), json_response(ref), Response(DATA))
        self.assert_rejected(f.fetch_recovery, self.output, self.root, network)
        self.assertEqual(len(network.calls), 1)
        network.assert_closed(self)

    def test_23_cli_modes_and_error_redaction(self):
        for argv in ([], ['--check-metadata', '--output', 'x'], ['--unknown']):
            with self.subTest(argv=argv), patch.object(sys, 'argv', ['fetch'] + argv):
                with patch.object(sys, 'stderr', io.StringIO()), self.assertRaises(SystemExit) as caught:
                    f.main()
                self.assertEqual(caught.exception.code, 2)
        for argv in (['--check-metadata'], ['--output', str(self.output)]):
            error = HTTPError(STORAGE, 403, 'SECRET', {}, io.BytesIO())
            with patch.object(sys, 'argv', ['fetch'] + argv), patch.object(sys, 'stderr', io.StringIO()) as err:
                with patch.object(f, 'fetch_recovery', side_effect=error), self.assertRaises(SystemExit) as caught:
                    f.main()
                self.assertEqual(caught.exception.code, 2)
                self.assertEqual(err.getvalue(), 'ERROR: original embedded-toolchain recovery fetch failed\n')
            error.close()


    def test_24_protocol_failures_are_redacted_and_responses_closed(self):
        for error in (IncompleteRead(b'SECRET', 10), BadStatusLine('signed-url=SECRET')):
            for mode in ('connect', 'metadata-read', 'archive-read'):
                with self.subTest(error=type(error).__name__, mode=mode):
                    def fail_read():
                        raise error
                    response = Response(DATA, on_read=fail_read)
                    network = FakeNetwork(error if mode == 'connect' else response)
                    if mode == 'metadata-read':
                        operation = lambda: f.release_metadata(network, recovery_lock())
                    else:
                        self.output.write_bytes(b'previous good ZIP')
                        operation = lambda: f.download_archive(network, self.output, len(DATA), SHA)
                    with self.assertRaises(ValueError) as caught:
                        operation()
                    self.assertNotIn('SECRET', str(caught.exception))
                    network.assert_closed(self)
                    if mode != 'metadata-read':
                        self.assertEqual(self.output.read_bytes(), b'previous good ZIP')
                    self.assertEqual(list(self.root.glob('.embedded-toolchain-recovery-*.part')), [])


    def test_25_real_recovery_binding_and_workflow_keep_original_gates(self):
        original, recovery = f.load_locks(ROOT)
        self.assertEqual(recovery['archive_sha256'], original['artifact']['archive_sha256'])
        self.assertEqual(recovery['release_id'], 480031650)
        self.assertEqual(recovery['asset_id'], 872804495)
        workflow = (ROOT / '.github/workflows/ios15.yml').read_text()
        self.assertEqual(workflow.count('python3 -B scripts/ios15/check-embedded-toolchain-recovery.py'), 1)
        self.assertEqual(workflow.count('python3 -B scripts/ios15/fetch-embedded-toolchain-recovery.py --output "$zip"'), 1)
        self.assertEqual(workflow.count('OM_EMBEDDED_TOOLCHAIN_ARCHIVE="$zip" bash scripts/ios15/prepare-embedded-toolchain.sh'), 1)
        self.assertIn("'toolchain-build/embedded-toolchain-recovery.json'", workflow)
        prepare = (ROOT / 'scripts/ios15/prepare-embedded-toolchain.sh').read_text()
        for gate in ('--metadata', '--archive "$ARCHIVE" --root "$TMP"',
                     'verify-artifacts.sh', '-verify_arch arm64 arm64e',
                     'OM_TOOLCHAIN_VERIFIED remains intentionally unset'):
            self.assertIn(gate, prepare)


if __name__ == '__main__':
    # Even an accidental escape from FakeNetwork must fail, never touch the wire.
    with patch.object(socket, 'create_connection', side_effect=AssertionError('real network forbidden')), \
            patch.object(socket.socket, 'connect', side_effect=AssertionError('real network forbidden')):
        unittest.main(verbosity=2)
