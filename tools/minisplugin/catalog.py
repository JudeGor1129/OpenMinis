#!/usr/bin/env python3
"""Offline OpenMinis catalog signing and verification (Python 3 + OpenSSL 3)."""
import argparse
import base64
import ctypes as C
import hashlib
import importlib.util
import json
import os
import re
import stat
import sys
import tempfile
import zipfile
from contextlib import contextmanager
from pathlib import Path

LIMIT, COUNT = 262144, 100
CATALOG = 'catalog.json'
ID = r'[a-z][a-z0-9]{1,11}\.[a-z][a-z0-9]{1,11}'
NUM = r'(?:0|[1-9][0-9]{0,3})'
VERSION = rf'{NUM}\.{NUM}\.{NUM}'
PACKAGE = re.compile(rf'({ID})-({VERSION})\.minisplugin')
PEM_SECRET = re.compile(rb'-----BEGIN [A-Z0-9 -]*PRIVATE KEY-----')
# RFC 8410: PKCS#8 v0, Ed25519 OID, no parameters/attributes, 32-byte seed.
PKCS8 = bytes.fromhex('302e020100300506032b657004220420')
BEGIN, END = b'-----BEGIN PRIVATE KEY-----', b'-----END PRIVATE KEY-----'


class Error(Exception):
    pass


def require(ok, code):
    if not ok:
        raise Error(code)


def sdk():
    # Never search the working directory or the package directory for code.
    path = Path(__file__).resolve().with_name('plugin.py')
    require(path.is_file() and not path.is_symlink(), 'E_SDK')
    spec = importlib.util.spec_from_file_location('_minis_sdk', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def dumps(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode('utf-8')


def loads(data):
    def unique(pairs):
        obj = dict(pairs)
        require(len(obj) == len(pairs), 'E_JSON_DUPLICATE')
        return obj
    try:
        return json.loads(data.decode('utf-8'), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise Error('E_JSON') from None


def b64(data):
    return base64.b64encode(data).decode('ascii')


def unb64(text, length=None):
    require(type(text) is str and len(text) <= LIMIT, 'E_BASE64')
    try:
        data = base64.b64decode(text, validate=True)
    except ValueError:
        raise Error('E_BASE64') from None
    require(b64(data) == text and (length is None or len(data) == length), 'E_BASE64')
    return data


# OpenSSL EVP one-shot Ed25519. All pointers have explicit ABI types.
def openssl():
    name = 'libcrypto.3.dylib' if sys.platform == 'darwin' else 'libcrypto.so.3'
    try:
        lib = C.CDLL(name)
        ptr, buf, size, integer = C.c_void_p, C.c_char_p, C.c_size_t, C.c_int
        def bind(symbol, result, *args):
            fn = getattr(lib, symbol)
            fn.restype, fn.argtypes = result, args
        bind('OPENSSL_version_major', C.c_uint)
        require(lib.OPENSSL_version_major() == 3, 'E_OPENSSL3')
        for kind in ('private', 'public'):
            bind(f'EVP_PKEY_new_raw_{kind}_key_ex', ptr, ptr, buf, buf, buf, size)
        bind('EVP_PKEY_free', None, ptr)
        bind('EVP_PKEY_get_raw_public_key', integer, ptr, ptr, C.POINTER(size))
        bind('EVP_MD_CTX_new', ptr)
        bind('EVP_MD_CTX_free', None, ptr)
        for op in ('Sign', 'Verify'):
            bind(f'EVP_Digest{op}Init', integer, ptr, ptr, ptr, ptr, ptr)
        bind('EVP_DigestSign', integer, ptr, ptr, C.POINTER(size), buf, size)
        bind('EVP_DigestVerify', integer, ptr, buf, size, buf, size)
        return lib
    except (OSError, AttributeError):
        raise Error('E_OPENSSL3') from None


@contextmanager
def owned(pointer, release):
    require(pointer, 'E_OPENSSL')
    try:
        yield pointer
    finally:
        release(pointer)


def private(seed):
    p = crypto.EVP_PKEY_new_raw_private_key_ex(None, b'ED25519', None, seed, len(seed))
    return owned(p, crypto.EVP_PKEY_free)


def public_key(seed):
    with private(seed) as key:
        out, n = C.create_string_buffer(32), C.c_size_t(32)
        ok = crypto.EVP_PKEY_get_raw_public_key(key, out, C.byref(n))
        require(ok == 1 and n.value == 32, 'E_OPENSSL')
        return out.raw


def sign(seed, data):
    with private(seed) as key, owned(crypto.EVP_MD_CTX_new(), crypto.EVP_MD_CTX_free) as ctx:
        require(crypto.EVP_DigestSignInit(ctx, None, None, None, key) == 1, 'E_OPENSSL')
        out, n = C.create_string_buffer(64), C.c_size_t(64)
        ok = crypto.EVP_DigestSign(ctx, out, C.byref(n), data, len(data))
        require(ok == 1 and n.value == 64, 'E_OPENSSL')
        return out.raw


def authenticate(pub, data, sig):
    p = crypto.EVP_PKEY_new_raw_public_key_ex(None, b'ED25519', None, pub, len(pub))
    with owned(p, crypto.EVP_PKEY_free) as key, owned(crypto.EVP_MD_CTX_new(), crypto.EVP_MD_CTX_free) as ctx:
        require(crypto.EVP_DigestVerifyInit(ctx, None, None, None, key) == 1, 'E_OPENSSL')
        require(crypto.EVP_DigestVerify(ctx, sig, len(sig), data, len(data)) == 1, 'E_SIGNATURE')


def local(path):
    path = Path(path)
    require('..' not in path.parts and path.absolute() == path.resolve(strict=True), 'E_PATH')
    return path.absolute()


def regular(info):
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, 'E_FILE')


def read_file(path, secret=False):
    info = path.lstat()
    regular(info)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as f:
        opened = os.fstat(fd)
        regular(opened)
        require(os.path.samestat(info, opened), 'E_FILE')
        if secret:
            require(opened.st_uid == os.geteuid() and not opened.st_mode & 0o077, 'E_KEY_MODE')
        limit = 4096 if secret else LIMIT
        require(opened.st_size <= limit, 'E_LIMIT')
        data = f.read(limit + 1)
        require(len(data) == opened.st_size, 'E_LIMIT')
        return data


def load_seed(path):
    lines = read_file(path, secret=True).splitlines()
    require(len(lines) >= 3 and lines[0] == BEGIN and lines[-1] == END, 'E_KEY')
    try:
        der = unb64(b''.join(lines[1:-1]).decode('ascii'), 48)
    except (UnicodeError, Error):
        raise Error('E_KEY') from None
    require(der.startswith(PKCS8), 'E_KEY')
    return der[len(PKCS8):]


def directory(path):
    root = local(path)
    require(root.is_dir(), 'E_PATH')
    return root


def external_key(root, path):
    key = local(path)
    require(key != root and root not in key.parents, 'E_KEY_LOCATION')
    return key


def inventory(root):
    # Only names discovered here can ever be opened, never paths from JSON.
    packages = {}
    catalog = False
    with os.scandir(root) as files:
        for item in files:
            info = item.stat(follow_symlinks=False)
            regular(info)
            require(info.st_size <= LIMIT, 'E_LIMIT')
            if item.name == CATALOG:
                catalog = True
                continue
            match = PACKAGE.fullmatch(item.name)
            require(match, 'E_FILENAME')
            ident, version = match.groups()
            require(ident not in packages, 'E_DUPLICATE_ID')
            require(len(packages) < COUNT, 'E_COUNT')
            packages[ident] = (version, item.name)
    return packages, catalog


def collect(root, packages, expected=None):
    if expected is not None:
        require(packages.keys() == expected.keys(), 'E_PACKAGE_SET')
    plugin = sdk()
    rows = []
    # plugin.read reopens its Path. Give it exactly the bytes that were hashed.
    with tempfile.TemporaryDirectory(prefix='minis-read-') as tmp:
        for ident, (version, filename) in sorted(packages.items()):
            raw = read_file(root / filename)
            digest = hashlib.sha256(raw).hexdigest()
            if expected is not None:
                require(expected[ident]['sha256'] == digest, 'E_DIGEST')
            require(not PEM_SECRET.search(raw) and PKCS8 not in raw, 'E_KEY_IN_PACKAGE')
            snapshot = Path(tmp) / filename
            snapshot.write_bytes(raw)
            try:
                manifest = plugin.read(snapshot)
                # Only inspect members after the SDK has bounded sizes and checked the archive.
                with zipfile.ZipFile(snapshot) as z:
                    for info in z.infolist():
                        data = z.read(info)
                        require(not PEM_SECRET.search(data) and PKCS8 not in data, 'E_KEY_IN_PACKAGE')
            except Error:
                raise
            except Exception:
                raise Error('E_PACKAGE') from None
            snapshot.unlink()
            require((manifest['id'], manifest['version']) == (ident, version), 'E_IDENTITY')
            row = dict(id=ident, name=manifest['name'], version=version, sha256=digest)
            if expected is not None:
                require(expected[ident] == row, 'E_IDENTITY')
            rows.append(row)
    return rows


def envelope(seed, payload):
    data = dumps(dict(payload=b64(payload), signature=b64(sign(seed, payload))))
    require(len(data) <= LIMIT, 'E_LIMIT')
    return data


def unpack(data):
    doc = loads(data)
    require(type(doc) is dict and set(doc) == {'payload', 'signature'}, 'E_ENVELOPE')
    return unb64(doc['payload']), unb64(doc['signature'], 64)


def listings(data, pub):
    payload, sig = unpack(data)
    authenticate(pub, payload, sig)  # verify the original bytes, not re-encoded JSON
    rows = loads(payload)
    require(type(rows) is list and len(rows) <= COUNT, 'E_COUNT')
    result = {}
    for row in rows:
        require(type(row) is dict and set(row) == {'id', 'name', 'version', 'sha256'}
                and all(type(v) is str for v in row.values()), 'E_LISTING')
        ident, name = row['id'], row['name']
        require(re.fullmatch(ID, ident) and re.fullmatch(VERSION, row['version'])
                and re.fullmatch('[0-9a-f]{64}', row['sha256']), 'E_LISTING')
        require(0 < len(name.encode('utf-8', 'surrogatepass')) <= 64 and
                not re.search(r'[\x00-\x1f\x7f-\x9f\ud800-\udfff]', name), 'E_LISTING')
        require(ident not in result, 'E_DUPLICATE_ID')
        result[ident] = row
    return result


def publish(root, data):
    # Never truncate an existing catalog on a failed build.
    fd, path = tempfile.mkstemp(dir=root, prefix='.catalog-')
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(data)
            f.flush()
            os.fsync(fd)
        os.replace(path, root / CATALOG)
    finally:
        if os.path.exists(path):
            os.unlink(path)


def build(root, key):
    key = external_key(root, key)
    packages, existing = inventory(root)
    if existing:
        unpack(read_file(root / CATALOG))  # don't overwrite unrelated data
    rows = collect(root, packages)
    seed = load_seed(key)
    data = envelope(seed, dumps(rows))
    require(listings(data, public_key(seed)) == {r['id']: r for r in rows}, 'E_SIGN')
    publish(root, data)
    return len(rows)


def verify(root, pub):
    packages, existing = inventory(root)
    require(existing, 'E_NO_CATALOG')
    expected = listings(read_file(root / CATALOG), pub)
    return len(collect(root, packages, expected))


def fixture(path, ident, name='测试插件', version='1.0.0'):
    manifest = dict(api=1, id=ident, name=name, version=version, author='Test',
                    permissions=['command'], settings=[], tools=[], events=[],
                    commands=[dict(name='demo', description='Demo', input=False,
                                   action=dict(kind='card', text='OK'))])
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr(zipfile.ZipInfo('manifest.json'), dumps(manifest), compress_type=8)


def selftest():
    failures = 0

    def reject(code, fn, *args):
        nonlocal failures
        try:
            fn(*args)
        except Error as err:
            require(str(err) == code, 'E_TEST_EXPECTED_' + code + '_GOT_' + str(err))
            failures += 1
            return
        raise Error('E_TEST_ACCEPTED_' + code)

    with tempfile.TemporaryDirectory(prefix='minis-test-') as tmp:
        base = Path(tmp).resolve()
        root = base / 'dist'
        root.mkdir()
        key = base / 'test.pem'
        seed = os.urandom(32)
        with os.fdopen(os.open(key, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'wb') as f:
            f.write(b'\n'.join([BEGIN, base64.b64encode(PKCS8 + seed), END, b'']))
        pub = unb64(b64(public_key(load_seed(key))), 32)
        require(pub == public_key(seed), 'E_TEST_KEY')
        pkg = root / 'test.alpha-1.0.0.minisplugin'
        cat = root / CATALOG
        fixture(root / 'test.beta-1.0.0.minisplugin', 'test.beta')
        fixture(pkg, 'test.alpha')
        require(build(root, key) == verify(root, pub) == 2, 'E_TEST_ROUNDTRIP')
        original = cat.read_bytes()
        payload, sig = unpack(original)
        rows = loads(payload)
        require([r['id'] for r in rows] == ['test.alpha', 'test.beta'], 'E_TEST_ORDER')
        build(root, key)
        require(cat.read_bytes() == original, 'E_TEST_REPEAT')
        reject('E_SIGNATURE', verify, root, public_key(os.urandom(32)))
        cat.write_bytes(dumps(dict(payload=b64(payload + b' '), signature=b64(sig))))
        reject('E_SIGNATURE', verify, root, pub)
        flipped = bytes([sig[0] ^ 1]) + sig[1:]
        cat.write_bytes(dumps(dict(payload=b64(payload), signature=b64(flipped))))
        reject('E_SIGNATURE', verify, root, pub)
        cat.write_bytes(envelope(seed, b' ' + payload))
        require(verify(root, pub) == 2, 'E_TEST_BYTES')
        for change, code in [({'id': '../escape'}, 'E_LISTING'),
                             ({'name': 'Wrong'}, 'E_IDENTITY'),
                             ({'version': '1.0.1'}, 'E_IDENTITY'),
                             ({'sha256': '0' * 64}, 'E_DIGEST')]:
            cat.write_bytes(envelope(seed, dumps([dict(rows[0], **change), rows[1]])))
            reject(code, verify, root, pub)
        cat.write_bytes(envelope(seed, dumps(rows * 2)))
        reject('E_DUPLICATE_ID', verify, root, pub)
        cat.write_bytes(envelope(seed, dumps([rows[0]] * 101)))
        reject('E_COUNT', verify, root, pub)
        cat.write_bytes(original.ljust(LIMIT))
        require(verify(root, pub) == 2, 'E_TEST_LIMIT')
        cat.write_bytes(original.ljust(LIMIT + 1))
        reject('E_LIMIT', verify, root, pub)
        cat.write_bytes(original)
        good = pkg.read_bytes()
        pkg.write_bytes(good + b'x')
        reject('E_DIGEST', verify, root, pub)
        pkg.unlink()
        reject('E_PACKAGE_SET', verify, root, pub)
        pkg.write_bytes(b'x' * (LIMIT + 1))
        reject('E_LIMIT', build, root, key)
        pkg.write_bytes(b'invalid ZIP')
        reject('E_PACKAGE', build, root, key)
        pkg.write_bytes(good)
        with zipfile.ZipFile(pkg, 'a') as z:
            z.writestr(zipfile.ZipInfo('README.md'), BEGIN + b' (dummy marker)', compress_type=8)
        reject('E_KEY_IN_PACKAGE', build, root, key)
        fixture(pkg, 'test.wrong')
        reject('E_IDENTITY', build, root, key)
        pkg.write_bytes(good)
        extra = root / 'test.alpha-1.0.1.minisplugin'
        fixture(extra, 'test.alpha', version='1.0.1')
        reject('E_DUPLICATE_ID', build, root, key)
        extra.unlink()
        extra = root / 'test.extra-1.0.0.minisplugin'
        extra.symlink_to(pkg)
        reject('E_FILE', verify, root, pub)
        extra.unlink()
        os.link(pkg, extra)
        reject('E_FILE', build, root, key)
        extra.unlink()
        reject('E_KEY_LOCATION', build, base, key)
        reject('E_KEY_LOCATION', build, root, pkg)
        alias = base / 'alias'
        alias.symlink_to(root, target_is_directory=True)
        reject('E_PATH', directory, alias)
        reject('E_PATH', directory, root / '..' / 'dist')
        key.chmod(0o644)
        reject('E_KEY_MODE', build, root, key)
        key.chmod(0o600)
        (root / 'unexpected.pem').touch()
        reject('E_FILENAME', build, root, key)
        require(cat.read_bytes() == original, 'E_TEST_ATOMIC')
    require(not base.exists(), 'E_TEST_CLEANUP')
    print(f'PASS: Ed25519, SDK packages, byte-exact round trip, limits, cleanup; {failures} negative cases')


def main():
    global crypto
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='op', required=True)
    for op, desc in [('build', '校验全部包并原子生成 catalog.json'),
                     ('public-key', '仅输出供 iOS 使用的 Base64 公钥'),
                     ('verify', '验证 catalog.json 和所有包')]:
        p = sub.add_parser(op, help=desc, allow_abbrev=False)
        p.add_argument('directory', type=Path, help='专用本地发布目录')
        if op == 'verify':
            p.add_argument('--public-key', required=True, help='可信 Ed25519 公钥（Base64）')
        else:
            p.add_argument('--key', required=True, type=Path, help='发布目录外的 Ed25519 私钥 PEM 路径')
    sub.add_parser('test', help='仅使用临时密钥与临时包自测')
    args = parser.parse_args()
    crypto = openssl()
    if args.op == 'test':
        selftest()
        return
    root = directory(args.directory)
    if args.op == 'public-key':
        key = external_key(root, args.key)
        inventory(root)
        print(b64(public_key(load_seed(key))))
    elif args.op == 'build':
        print('OK: catalog.json, packages:', build(root, args.key))
    else:
        print('OK: verified packages:', verify(root, unb64(args.public_key, 32)))


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    try:
        main()
    except Error as exc:
        sys.exit(str(exc))
    except OSError:
        sys.exit('E_IO')
    except Exception:
        # Never echo raw SDK exceptions, key material or untrusted input.
        sys.exit('E_INTERNAL')
