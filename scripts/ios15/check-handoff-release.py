#!/usr/bin/env python3
"""Release Handoff source gates + independent metadata/ZIP policy fixtures.
NOT Swift execution/typechecking, CryptoKit AES/P256 tests, or device tests.
No network, credentials, package install, xcodebuild, or project mutation.
"""
from pathlib import Path
import argparse
import base64
import hashlib
import hmac
import io
import json
import os
import re
import struct
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
AGENT = ROOT / 'src/ios/Agent/Handoff'
VIEWS = ROOT / 'src/ios/Views/Handoff'
SWIFT = sorted(AGENT.glob('*.swift')) + sorted(VIEWS.glob('*.swift'))
SWIFT += [ROOT / 'src/ios/Agent/Backup' / f for f in ('BackupFormat.swift', 'BackupCrypto.swift', 'BackupOpenRouter.swift')]
SWIFT += [ROOT / 'src/ios/MinisApp.swift']

def source(name):
    return (AGENT / name).read_text()

def digest(data):
    return hashlib.sha256(data).hexdigest()

def hkdf(ikm, info):
    prk = hmac.digest(bytes(32), ikm, 'sha256')
    return hmac.digest(prk, info + b'\x01', 'sha256')

PASSWORD = 'fixture-only-never-a-real-secret'
SALT = bytes(range(16))
KEK = hashlib.pbkdf2_hmac('sha256', PASSWORD.encode(), SALT, 600000, 32)
MAC_KEY = hkdf(KEK, b'minisbak/mac')
PATH = 'data/memory/GLOBAL.md.enc'
ITEM = 'MemoryGlobalV2:GLOBAL'

# Empty MBK1 payload is a real official-format empty document (zero GCM
# segments). These fixtures do not claim to exercise nonempty AES-GCM data.
def fixture():
    m = {'format': 'minisbak/1',
         'encryption': {'scheme': 'minisbak-enc/1', 'kdf': {'alg': 'pbkdf2-hmac-sha256', 'iterations': 600000,
                         'salt': base64.b64encode(SALT).decode()}},
         'categories': {'memory': {'entries': 1, 'bytes': 0, 'encrypted': True}},
         'handoff': {'v': 1, 'mode': 'copy', 'key': 'passphrase', 'transfer_id': 'fixture',
                     'includes_credentials': False, 'credentials': [], 'excluded': [], 'scope': {'items': [ITEM]},
                     'items': [{'id': ITEM, 'kind': 'memory_global', 'content_hash': digest(b''), 'bytes': 0}]},
         'integrity': {PATH: digest(b'MBK1')}}
    return seal(m)

def seal(manifest):
    raw = json.dumps(manifest, sort_keys=True, separators=(',', ':')).encode()
    return {'manifest.json': raw, 'manifest.mac': base64.b64encode(hmac.digest(MAC_KEY, raw, 'sha256')), PATH: b'MBK1'}

def zip_bytes(files, compression=zipfile.ZIP_STORED):
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w', compression=compression) as z:
        for name, value in files.items():
            z.writestr(name, value)
    return out.getvalue()

def read_stored(raw):
    if not (22 <= len(raw) <= 24 * 1024 * 1024):
        raise ValueError('archive size')
    # Reference gate uses the standard library only after bounded size.
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        entries = z.infolist()
        if not 3 <= len(entries) <= 66:
            raise ValueError('entry count')
        result = {}
        for e in entries:
            if (e.filename in result or e.compress_type != 0 or e.flag_bits & ~0x800 or
                e.file_size != e.compress_size or e.file_size > 1024 * 1024 + 4096 or
                '\\' in e.filename or '\x00' in e.filename or len(e.filename.encode()) > 160 or
                any(x in ('', '.', '..') for x in e.filename.split('/')) or
                (e.external_attr >> 16) & 0xf000 == 0xa000):
                raise ValueError('unsafe entry')
            result[e.filename] = z.read(e)
        if len(result.get('manifest.json', b'')) > 256 * 1024:
            raise ValueError('manifest size')
        return result

def verify_metadata(files, key=MAC_KEY):
    raw = files['manifest.json']
    expected = base64.b64decode(files['manifest.mac'], validate=True)
    if not hmac.compare_digest(hmac.digest(key, raw, 'sha256'), expected):
        raise ValueError('manifest MAC')
    m = json.loads(raw)
    b = m['handoff']
    if (m['format'] != 'minisbak/1' or m['encryption']['scheme'] != 'minisbak-enc/1' or
        b['v'] != 1 or b['mode'] != 'copy' or b['key'] != 'passphrase' or b['includes_credentials'] or
        b['credentials'] or b['excluded'] or set(m['categories']) != {'memory'}):
        raise ValueError('unsupported scope')
    kdf = m['encryption']['kdf']
    if kdf['alg'] != 'pbkdf2-hmac-sha256' or not 600000 <= kdf['iterations'] <= 2000000:
        raise ValueError('KDF')
    items = b['items']
    if len(items) != 1 or items[0]['id'] != ITEM or items[0]['kind'] != 'memory_global' or b['scope']['items'] != [ITEM]:
        raise ValueError('fixture scope mismatch')
    if set(m['integrity']) != {PATH} or set(files) != {'manifest.json', 'manifest.mac', PATH}:
        raise ValueError('exact coverage')
    if digest(files[PATH]) != m['integrity'][PATH]:
        raise ValueError('cipher hash')
    if files[PATH] != b'MBK1' or items[0]['content_hash'] != digest(b'') or items[0]['bytes'] != 0:
        raise ValueError('empty document hash')
    return m

class SourceGates(unittest.TestCase):
    def test_scope_and_defaults(self):
        p = source('HandoffReleasePolicy.swift')
        for value in ('maxItems = 64', 'maxDocumentBytes = 1024 * 1024', 'maxPayloadBytes = 16 * 1024 * 1024'):
            self.assertIn(value, p)
        self.assertIn('(choices[$0.id] ?? .skip) != .skip', source('HandoffReleaseStore.swift'))
        self.assertIn('choices[row.id] ?? .skip', (VIEWS/'HandoffReleaseReceiveView.swift').read_text())
    def test_import_status_labels_are_localized(self):
        catalog = json.loads((ROOT/'src/ios/Localizable.xcstrings').read_text())['strings']
        for key in ('New document', 'Conflict — local content differs'):
            self.assertIn(key, catalog)
            for lang in ('zh-Hans', 'zh-Hant'):
                value = catalog[key]['localizations'][lang]['stringUnit']['value']
                self.assertTrue(value, (key, lang))
    def test_mandatory_authentication(self):
        s = source('HandoffReleaseReceiver.swift')
        for gate in ('files["manifest.mac"]', 'macBytes.count == 32', 'verifyManifestMAC(rawBytes:',
                     'verifierMatches', 'enc.scheme == BackupCrypto.scheme', 'HandoffHash.sha256Hex(plain) == item.contentHash',
                     'Set(manifest.integrity.keys) == paths', 'Set(files.keys) == paths.union',
                     'Set(block.scope.items) == Set(ids)', 'block.mode == "copy"', '!block.includesCredentials',
                     '(600_000...2_000_000)', 'bundle.bitCount == 256', 'key.bitCount == 256', 'rawItems.count == ids.count'):
            self.assertIn(gate, s)
        self.assertNotIn('try? BackupCrypto.verify', s)
        self.assertNotIn('BackupImporter', s)
    def test_no_lossy_decode_or_ordinary_restore(self):
        s = source('HandoffManifest.swift')
        self.assertNotIn('LenientItem', s)
        self.assertNotIn('compactMap(\\.item)', s)
        f = (ROOT/'src/ios/Agent/Backup/BackupFormat.swift').read_text()
        self.assertIn('c.contains(.handoff)', f)
        self.assertIn('decoder.userInfo[Self.handoffDecodingKey] as? Bool != true', f)
        r = source('HandoffReleaseReceiver.swift')
        self.assertIn('decoder.userInfo[BackupManifest.handoffDecodingKey] = true', r)
    def test_ecies_not_stubbed(self):
        s = source('HandoffOfflineCrypto.swift')
        for gate in ('sharedSecretFromKeyAgreement', 'hkdfDerivedSymmetricKey', 'AES.GCM.seal', 'AES.GCM.open',
                     'HandoffHash.lp(transferId)', 'guard raw.count == 32', 'HandoffHash.sha256Hex(rcptSPKI) == f.rcpt'):
            self.assertIn(gate, s)
    def test_recovery_and_path_checks(self):
        s = source('HandoffReleaseStore.swift')
        for gate in ('O_NOFOLLOW', 'O_EXCL', 'renameat(', 'NSFileCoordinator', 'row.localHash', 'e.afterHash',
                     'completeFileProtection', 'isExcludedFromBackup', 'undoLifetime', 'BackupActivityLock.shared.withLock(.restore)'):
            self.assertIn(gate, s)
        self.assertLess(s.index('try save(Receipt'), s.index('try write(row.document.name'))
        self.assertIn('expected: row.localHash', s)
        self.assertIn('expected: e.afterHash', s)
    def test_ios15_and_release(self):
        for file in AGENT.glob('*.swift'):
            self.assertNotIn('#if DEBUG', file.read_text())
        for file in VIEWS.glob('*.swift'):
            s = file.read_text()
            for token in ('NavigationStack', 'ShareLink', 'ContentUnavailableView', '.presentationDetents', 'LabeledContent', '#if DEBUG'):
                self.assertNotIn(token, s)
            self.assertIn('MinisNavigationContainer', s)
        app = (ROOT/'src/ios/MinisApp.swift').read_text()
        self.assertIn('sessionLockStore.appIsLocked ? nil : openRouter.pendingHandoff', app)
        self.assertIn('AlwaysOnController.shared.start()', app)
    def test_bounded_archive(self):
        s = source('HandoffReleaseArchive.swift')
        for gate in ('flags & ~0x0800 == 0', 'method == 0', 'packed == size', 'files[name] == nil',
                     'range.0 == tail', 'position == end', 'maxArchiveBytes', 'maxManifestBytes'):
            self.assertIn(gate, s)
        self.assertNotIn('BackupZipExtractor.extract(', s)
        self.assertNotIn('BackupPackageReader.readEntry(', s)

class PolicyFixtures(unittest.TestCase):
    def test_empty_authenticated_roundtrip(self):
        verify_metadata(read_stored(zip_bytes(fixture())))
    def test_manifest_tamper_and_missing_mac(self):
        f = fixture(); f['manifest.json'] += b' '
        with self.assertRaises(ValueError): verify_metadata(f)
        f = fixture(); del f['manifest.mac']
        with self.assertRaises(KeyError): verify_metadata(f)
    def test_wrong_key(self):
        with self.assertRaises(ValueError): verify_metadata(fixture(), bytes(32))
    def test_payload_and_content_hash_tamper(self):
        f = fixture(); f[PATH] += b'x'
        with self.assertRaises(ValueError): verify_metadata(f)
        m = json.loads(fixture()['manifest.json']); m['handoff']['items'][0]['content_hash'] = '0' * 64
        with self.assertRaises(ValueError): verify_metadata(seal(m))
    def test_unlisted_and_missing_payload(self):
        f = fixture(); f['secrets.json'] = b'not-a-real-credential'
        with self.assertRaises(ValueError): verify_metadata(f)
        f = fixture(); del f[PATH]
        with self.assertRaises(ValueError): verify_metadata(f)
    def test_uncovered_scope_and_credential_packages(self):
        for field, value in [('v', 2), ('mode', 'move'), ('includes_credentials', True), ('excluded', ['omitted'])]:
            with self.subTest(field=field):
                m = json.loads(fixture()['manifest.json']); m['handoff'][field] = value
                with self.assertRaises(ValueError): verify_metadata(seal(m))
        m = json.loads(fixture()['manifest.json']); m['handoff']['scope']['items'] = []
        with self.assertRaises(ValueError): verify_metadata(seal(m))
    def test_bounded_kdf(self):
        for rounds in [0, 1, 599999, 2000001, 2**63]:
            m = json.loads(fixture()['manifest.json']); m['encryption']['kdf']['iterations'] = rounds
            with self.assertRaises(ValueError): verify_metadata(seal(m))
    def test_archive_path_aliases(self):
        for name in ['../escape', '/absolute', 'a//b', 'a/./b', 'a/../b', 'a\\b']:
            f = fixture(); f[name] = b'x'
            with self.assertRaises(ValueError): read_stored(zip_bytes(f))
    def test_compressed_and_truncated_rejected(self):
        with self.assertRaises(ValueError): read_stored(zip_bytes(fixture(), zipfile.ZIP_DEFLATED))
        with self.assertRaises(zipfile.BadZipFile): read_stored(zip_bytes(fixture())[:-10])
    def test_duplicates_and_symlinks(self):
        import warnings
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w') as z:
            for k, v in fixture().items(): z.writestr(k, v)
            with warnings.catch_warnings():
                warnings.simplefilter('ignore'); z.writestr(PATH, b'MBK1')
        with self.assertRaises(ValueError): read_stored(buf.getvalue())
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w') as z:
            for k, v in fixture().items(): z.writestr(k, v)
            link = zipfile.ZipInfo('link'); link.external_attr = 0o120777 << 16
            z.writestr(link, '../outside')
        with self.assertRaises(ValueError): read_stored(buf.getvalue())
    def test_nofollow_filesystem_capability(self):
        if not hasattr(os, 'O_NOFOLLOW'): self.skipTest('O_NOFOLLOW unavailable')
        with tempfile.TemporaryDirectory(prefix='handoff-policy-') as d:
            root = Path(d); (root/'target').write_bytes(b'unchanged')
            (root/'GLOBAL.md').symlink_to('target')
            with self.assertRaises(OSError): os.open(root/'GLOBAL.md', os.O_RDONLY | os.O_NOFOLLOW)
            self.assertEqual((root/'target').read_bytes(), b'unchanged')
    def test_conflict_and_undo_policy(self):
        def safe(current, before, after):
            return current == before or current == after
        self.assertTrue(safe(None, None, 'incoming'))  # interrupted before creating
        self.assertTrue(safe('old', 'old', 'incoming'))
        self.assertTrue(safe('incoming', 'old', 'incoming'))
        self.assertFalse(safe('later edit', 'old', 'incoming'))
        self.assertNotEqual(None, digest(b''))  # absent != empty
    def test_sha_and_hkdf_domains(self):
        self.assertEqual(digest(b''), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')
        self.assertEqual(len({hkdf(KEK, x) for x in (b'minisbak/data', b'minisbak/mac', b'minisbak/verify', b'minisbak/secrets')}), 4)
        lp = lambda x: struct.pack('>I', len(x)) + x
        self.assertNotEqual(lp(b'a') + lp(b'bc'), lp(b'ab') + lp(b'c'))

def syntax_check(required):
    candidate = Path('/tmp/minis-swift-parse')
    if candidate.is_dir(): sys.path.insert(0, str(candidate))
    try:
        from tree_sitter import Language, Parser
        import tree_sitter_swift
    except ImportError:
        print('Swift grammar: UNAVAILABLE (no compiler/typecheck claimed).')
        return not required
    parser = Parser(Language(tree_sitter_swift.language()))
    failures = []
    for f in SWIFT:
        data = f.read_bytes(); tree = parser.parse(data)
        nodes = [tree.root_node]
        while nodes:
            n = nodes.pop()
            if n.type == 'ERROR' or n.is_missing:
                failures.append((str(f.relative_to(ROOT)), n.start_point, n.type))
            nodes.extend(n.children)
    print(f'Swift grammar: {len(SWIFT)} files, {len(failures)} errors; NOT typechecked.')
    for failure in failures: print(failure)
    return not failures

if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--require-syntax', action='store_true')
    args = ap.parse_args()
    result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__]))
    parsed = syntax_check(args.require_syntax)
    print('Scope: source gates + Python reference policy fixtures only. CI/device tests still required.')
    sys.exit(0 if result.wasSuccessful() and parsed else 1)
