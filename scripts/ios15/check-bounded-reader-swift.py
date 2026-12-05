#!/usr/bin/env python3
"""Compile and execute the *production* Foundation-only reader with XCTest.

No application startup, account files, network, or private logs are used. SwiftPM
copies the production source byte-for-byte; Python only orchestrates/checks the
source contract. --require-swift makes missing execution support fail in CI.
"""
import argparse
import ast
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "src/ios/Agent/Chat/BoundedTextFileReader.swift"
TESTS = ROOT / "scripts/ios15/tests/BoundedTextFileReaderTests.swift"
CALLERS = [ROOT / "src/ios/Agent/Chat" / name for name in
           ["AIChatViewModel+FileTools.swift", "AIChatViewModel+HostFileTools.swift"]]


def run(command):
    print("+", " ".join(str(x) for x in command), flush=True)
    subprocess.run(command, check=True, cwd=ROOT)


def static_checks():
    source = SOURCE.read_text()
    tests = TESTS.read_text()
    # Source contract checks, NOT behavioral test substitutes.
    for forbidden in ["Data(contentsOf:", "String(contentsOf:", ".mappedIfSafe",
                      'components(separatedBy:', 'readDataToEndOfFile', 'readToEnd()']:
        assert forbidden not in source, f"Unbounded reader operation: {forbidden}"
    assert "handle.read(upToCount: count)" in source
    assert "static let chunkSize = 32 * 1024" in source
    assert "static let maximumCharacters = 80_000" in source
    assert "guard validator.remaining == 0" in source
    assert "byteBudget" in source and "changedDuringRead" in source
    for caller in CALLERS:
        text = caller.read_text()
        marker = "func executeHostReadFile(" if "HostFile" in caller.name else "func executeFileRead("
        method = text.split(marker, 1)[1].split("    // MARK:", 1)[0]
        if "HostFile" not in caller.name:
            method = method.split("    func executeFileWrite(", 1)[0]
        assert "BoundedTextFileReader.read(url:" in method, caller
        assert "Data(contentsOf:" not in method, caller
        assert "Task.detached" in method, caller
    assert "@testable import BoundedReaderFixtures" in tests
    assert tests.count("    func test") >= 13
    ast.parse(Path(__file__).read_text(), filename=__file__)
    print("PASS: bounded-source contracts, both production call sites, XCTest entry and Python syntax")
    # Optional non-compiler grammar check on Linux; never label this typecheck.
    try:
        import tree_sitter
        import tree_sitter_swift
    except ImportError:
        print("UNAVAILABLE: optional tree-sitter Swift syntax parser (not a compiler)")
    else:
        parser = tree_sitter.Parser(tree_sitter.Language(tree_sitter_swift.language()))
        for path in [SOURCE, TESTS, *CALLERS]:
            tree = parser.parse(path.read_bytes())
            assert not tree.root_node.has_error, f"Swift grammar errors: {path}"
        print("PASS: tree-sitter Swift syntax (reader, XCTest and both callers); no typecheck claimed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-swift", action="store_true")
    parser.add_argument("--static-only", action="store_true")
    args = parser.parse_args()
    if args.require_swift and args.static_only:
        parser.error("--static-only cannot satisfy --require-swift")
    static_checks()
    if args.static_only:
        print("NOT RUN: Swift compilation and XCTest execution (--static-only)")
        return 0
    swift = shutil.which("swift")
    swiftc = shutil.which("swiftc")
    if not swift or not swiftc:
        print("UNAVAILABLE: swift/swiftc missing; production XCTest NOT executed")
        return 2 if args.require_swift else 0
    with tempfile.TemporaryDirectory(prefix="minis-bounded-reader-") as directory:
        package = Path(directory)
        sources = package / "Sources/BoundedReaderFixtures"
        tests = package / "Tests/BoundedReaderFixturesTests"
        sources.mkdir(parents=True)
        tests.mkdir(parents=True)
        (package / "Package.swift").write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "BoundedReaderFixtures", platforms: [.macOS(.v12)],
    targets: [.target(name: "BoundedReaderFixtures"),
              .testTarget(name: "BoundedReaderFixturesTests", dependencies: ["BoundedReaderFixtures"])])
''')
        copied = sources / SOURCE.name
        shutil.copyfile(SOURCE, copied)
        assert copied.read_bytes() == SOURCE.read_bytes(), "Production source copy changed"
        shutil.copyfile(TESTS, tests / TESTS.name)
        run([swift, "test", "--package-path", str(package), "-j", "2"])
        # On a Mac with Xcode, also verify the actual helper's deployment API
        # availability. XCTest is macOS-only here; no test code enters the app.
        if sys.platform == "darwin" and shutil.which("xcrun"):
            sdk = subprocess.check_output(
                ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
            run(["xcrun", "--sdk", "iphoneos", "swiftc", "-swift-version", "5", "-typecheck",
                 "-target", "arm64-apple-ios15.0", "-sdk", sdk,
                 "-module-name", "BoundedReaderIOS15Check", str(SOURCE)])
            print("PASS: production helper type-checks against iOS 15 deployment target")
        else:
            print("UNAVAILABLE: iOS 15 SDK typecheck requires macOS with Xcode")
    print("PASS: real production BoundedTextFileReader XCTest suite executed successfully")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
