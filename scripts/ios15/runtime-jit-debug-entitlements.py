#!/usr/bin/env python3
"""Create or verify the isolated TrollStore JIT-debug app entitlement set."""
import argparse
import plistlib
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE_PATH = ROOT / "src/ios/Minis.entitlements"
EXTRA_PATH = ROOT / "tools/privileged-helper/TrollStoreApp.extra.entitlements"
DEBUG_KEY = "get-task-allow"
FORBIDDEN = (
    "task_for_pid-allow",
    "com.apple.private.cs.debugger",
    "com.apple.system-task-ports",
    "com.apple.system-task-ports.control",
    "dynamic-codesigning",
    "com.apple.security.cs.allow-jit",
)
EXPECTED_EXTRA = {
    "platform-application": True,
    "com.apple.private.persona-mgmt": True,
    "com.apple.private.security.no-sandbox": True,
    "com.apple.private.security.storage.AppDataContainers": True,
    "com.apple.private.security.storage.AppBundles": True,
}


def strict_equal(left, right):
    """Compare plist values without Python's bool/int equality ambiguity."""
    if type(left) is not type(right):
        return False
    if isinstance(left, dict):
        return left.keys() == right.keys() and all(strict_equal(left[k], right[k]) for k in left)
    if isinstance(left, list):
        return len(left) == len(right) and all(strict_equal(a, b) for a, b in zip(left, right))
    return left == right


def read_plist(path):
    with Path(path).open("rb") as stream:
        value = plistlib.load(stream)
    if not isinstance(value, dict):
        raise ValueError(f"entitlements plist is not a dictionary: {path}")
    return value


def expected_entitlements(base=None, extra=None):
    """Return source app + reviewed TrollStore overlay + one debug marker."""
    base = read_plist(BASE_PATH) if base is None else dict(base)
    extra = read_plist(EXTRA_PATH) if extra is None else dict(extra)
    if not strict_equal(extra, EXPECTED_EXTRA):
        raise ValueError("TrollStore GUI entitlement overlay changed; review before packaging")
    if DEBUG_KEY in base or DEBUG_KEY in extra:
        raise ValueError("get-task-allow must be introduced only by this debug package")
    for key in FORBIDDEN:
        if key in base or key in extra:
            raise ValueError(f"unexpected debug/JIT entitlement in source input: {key}")
    result = dict(base)
    result.update(extra)
    result[DEBUG_KEY] = True
    for key in FORBIDDEN:
        if key in result:
            raise ValueError(f"debug package must not grant {key}")
    return result


def verify_signed(path):
    actual = read_plist(path)
    expected = expected_entitlements()
    if not strict_equal(actual, expected):
        missing = sorted(set(expected) - set(actual))
        added = sorted(set(actual) - set(expected))
        changed = sorted(k for k in set(actual) & set(expected) if not strict_equal(actual[k], expected[k]))
        raise ValueError(
            "signed app entitlements differ from reviewed debug set: "
            f"missing={missing}, added={added}, changed={changed}"
        )
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--output", type=Path, help="write the generated debug entitlement plist")
    group.add_argument("--verify", type=Path, help="verify entitlements extracted from the signed app")
    args = parser.parse_args()
    try:
        if args.verify:
            verify_signed(args.verify)
            print("PASS: signed app entitlements match the isolated get-task-allow debug set")
        else:
            result = expected_entitlements()
            args.output.parent.mkdir(parents=True, exist_ok=True)
            with args.output.open("wb") as stream:
                plistlib.dump(result, stream, fmt=plistlib.FMT_XML, sort_keys=True)
            print(f"Wrote isolated debug entitlements: {args.output}")
    except (OSError, plistlib.InvalidFileException, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
