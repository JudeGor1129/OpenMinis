#!/usr/bin/env python3
"""Test isolated JIT-debug packaging policy or verify signed entitlements."""
import argparse
import importlib.util
import plistlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE = "6383ad0e8e4c6c94443d8e1f2430114ddde986fa"
ALLOWED = {
    ".github/workflows/ios15.yml",
    "scripts/ios15/check-runtime-jit-debug-package.py",
    "scripts/ios15/package-runtime-jit-debug.sh",
    "scripts/ios15/runtime-jit-debug-entitlements.py",
}
EXPECTED_HELPER = {
    "platform-application": True,
    "com.apple.private.security.no-sandbox": True,
    "com.apple.private.security.container-required": False,
}
SPEC = importlib.util.spec_from_file_location(
    "runtime_jit_debug_entitlements", ROOT / "scripts/ios15/runtime-jit-debug-entitlements.py"
)
ENT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ENT)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def verify_signed(app_path, helper_path):
    app = ENT.read_plist(app_path)
    helper = ENT.read_plist(helper_path)
    expected_app = ENT.expected_entitlements()
    expected_helper = ENT.read_plist(ROOT / "tools/privileged-helper/Helper.entitlements")
    if not ENT.strict_equal(expected_helper, EXPECTED_HELPER):
        raise ValueError("source helper entitlement policy changed")
    if not ENT.strict_equal(app, expected_app):
        raise ValueError("signed app entitlement set differs from isolated debug policy")
    if not ENT.strict_equal(helper, expected_helper):
        raise ValueError("signed helper entitlement set differs from production helper policy")
    print("PASS: signed debug app adds only get-task-allow; helper entitlements unchanged")


def expect_rejected(label, callback):
    try:
        callback()
    except (ValueError, AssertionError):
        return
    raise AssertionError("negative case was accepted: " + label)


def self_test():
    base = ENT.read_plist(ROOT / "src/ios/Minis.entitlements")
    overlay = ENT.read_plist(ROOT / "tools/privileged-helper/TrollStoreApp.extra.entitlements")
    result = ENT.expected_entitlements(base, overlay)
    assert result["get-task-allow"] is True
    assert all(ENT.strict_equal(result.get(k), v) for k, v in base.items()), "base app entitlements changed"
    assert all(ENT.strict_equal(result.get(k), v) for k, v in overlay.items()), "TrollStore overlay changed"
    assert not any(k in result for k in ENT.FORBIDDEN), "debug package gained excess privileges"
    assert base.get("get-task-allow") is None and overlay.get("get-task-allow") is None
    helper = ENT.read_plist(ROOT / "tools/privileged-helper/Helper.entitlements")
    assert ENT.strict_equal(helper, EXPECTED_HELPER)

    for key, value in (("get-task-allow", False), ("get-task-allow", 1),
                       ("com.apple.private.cs.debugger", True),
                       ("com.apple.security.cs.allow-jit", True)):
        bad = dict(result)
        bad[key] = value
        if key == "get-task-allow" and value is False:
            expect_rejected("false get-task-allow", lambda b=bad: _check_app(b, result))
        else:
            expect_rejected("extra/wrong debug entitlement " + key,
                            lambda b=bad: _check_app(b, result))
    expect_rejected("missing get-task-allow", lambda: _check_app(
        {k: v for k, v in result.items() if k != "get-task-allow"}, result))
    expect_rejected("source overlay drift", lambda: ENT.expected_entitlements(
        base, dict(overlay, **{"com.apple.private.security.no-sandbox": False})))
    expect_rejected("source already has get-task-allow", lambda: ENT.expected_entitlements(
        dict(base, **{"get-task-allow": True}), overlay))

    package = (ROOT / "scripts/ios15/package-runtime-jit-debug.sh").read_text()
    subprocess.run(["bash", "-n", "scripts/ios15/package-runtime-jit-debug.sh"], cwd=ROOT, check=True)
    production = subprocess.check_output(
        ["git", "show", BASE + ":scripts/ios15/package-trollstore.sh"], cwd=ROOT
    )
    assert (ROOT / "scripts/ios15/package-trollstore.sh").read_bytes() == production
    assert "MINIS_EXPERIMENTAL_RUNTIME_JIT-0" in package and "== 1" in package
    assert "AOJIT_OFF-false" in package and "debug IPA requires AOJIT enabled" in package
    assert "libish_aot.a" in package and ".minis-build-id" in package
    assert "aot_off_marker.o" in package and "verified translation objects" in package
    assert "runtime-jit=1" in package and "get-task-allow=true" in package
    assert "com.openminis.app" in package
    for unsafe in ("ideviceinstaller", "dpkg -i", "ssh ", "killall", "respring"):
        assert unsafe not in package, "device-changing command present: " + unsafe

    workflow = (ROOT / ".github/workflows/ios15.yml").read_text()
    input_block = workflow.split("      runtime_jit_debug_package:", 1)[1].split("      aojit_off:", 1)[0]
    assert "type: boolean" in input_block and "default: false" in input_block
    assert "inputs.runtime_jit_debug_package" in workflow
    assert "Validate runtime JIT debug package request" in workflow
    assert "EXPERIMENTAL_RUNTIME_JIT" in workflow and "AOJIT_OFF_INPUT" in workflow
    assert "Package isolated runtime JIT-debug TrollStore IPA" in workflow
    assert workflow.index("bash scripts/ios15/package-trollstore.sh") < workflow.index(
        "bash scripts/ios15/package-runtime-jit-debug.sh")
    assert "path: build/ios15/artifacts/" in workflow

    changed = set(git("diff", "--name-only", BASE).splitlines())
    untracked = set(git("ls-files", "--others", "--exclude-standard").splitlines())
    actual = changed | untracked
    assert actual == ALLOWED, f"unexpected project scope: {sorted(actual ^ ALLOWED)}"
    print("PASS: isolated entitlement positives/negatives, unchanged production package, opt-in CI wiring, four-file scope")


def _check_app(actual, expected):
    if not ENT.strict_equal(actual, expected):
        raise ValueError("app entitlement mismatch")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-signed-entitlements", nargs=2, metavar=("APP", "HELPER"))
    args = parser.parse_args()
    try:
        if args.verify_signed_entitlements:
            verify_signed(*args.verify_signed_entitlements)
        else:
            self_test()
    except (AssertionError, OSError, plistlib.InvalidFileException, ValueError,
            subprocess.CalledProcessError) as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
