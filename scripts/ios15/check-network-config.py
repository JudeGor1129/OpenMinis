#!/usr/bin/env python3
"""Check the network config port against the local (old) audit interfaces.

Source-contract and syntax checks only: this does not claim an iOS build,
Swift typecheck, runtime tests, or real network/Keychain validation. No installs,
network requests, app startup or persisted settings changes are performed.
Optional tree-sitter packages can be supplied on PYTHONPATH. If swiftc exists,
its parser is also run. --require-syntax fails when neither parser is available.
"""
import argparse
import ast
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "src/ios/Agent/Network/NetworkConfigFields.swift"
CONFIG = ROOT / "src/ios/Shared/Config"


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def section(text, start, end):
    return text.split(start, 1)[1].split(end, 1)[0]


def source_checks():
    source = SOURCE.read_text()
    code = re.sub(r"//[^\n]*", "", source)
    for symbol in ["ConfigReadable", "ReadableArg", "ConfigReadableRenderer",
                   "RedactedConfigValue", "ReadableLine", "WriteOnlySecretField",
                   "PeerBridge", "bonjourEnabled", "resolveSecret", "NetworkKeychain"]:
        require(not re.search(r"\b" + symbol + r"\b", code),
                "Unsupported or unsafe dependency: " + symbol)
    require("ClosureField(" not in code, "Use only the dedicated local adapter")
    require("private struct NetworkConfigField: ConfigField" in code,
            "Missing compatibility adapter")
    writer = section(code, "@MainActor func write(_ value:", "\n}\n")
    sequence = ["let normalized = try normalizer(value)",
                "try valueSchema.validate(normalized)",
                "try validator(normalized)", "try writer(normalized)"]
    positions = [writer.index(step) for step in sequence]
    require(positions == sorted(positions), "Validation must precede mutation")
    require("static func registerNetworkRouting(into r: ConfigRegistry)" in code,
            "Parent registration entry point changed")
    for path in ["network.routingEnabled", "network.defaultRoute", "network.status",
                 "network.tailscale.enabled", "network.tailscale.hostname",
                 "network.tailscale.controlURL", "network.tailscale.exitNode",
                 "network.tailscale.loggedIn", "network.tailscale.signOutAndClear",
                 "network.tailscale.status"]:
        require('path: "' + path + '"' in code, "Missing network field: " + path)
    for flag in ["acceptRoutes", "exitNodeDNS", "exitNodeFailClosed"]:
        require('("' + flag + '"' in code, "Missing Tailscale flag: " + flag)
    require("for scope in NetworkScope.allCases" in code, "Missing scoped routes")
    for follow in ["false", "true"]:
        require("NetworkConfigRoute.validate($0, allowFollow: " + follow + ")" in code,
                "Route semantic validation is missing")
    for name in ["normalize", "validate", "phrase"]:
        require("static func " + name + "(" in code, "Missing route helper: " + name)
    for name in ["status", "statusValue", "normalizeExitNode", "validateExitNode", "exitNodePhrase"]:
        require("static func " + name + "(" in code, "Missing Tailscale helper: " + name)
    for path in ["network.tailscale.authKey", r"proxies.\(id).password"]:
        require(re.search(r'HiddenField\(\s*path: "' + re.escape(path) + '"', code),
                "Credential field is not hidden: " + path)
    require("var addable: Bool { false }" in code,
            "Old bridge must reject proxy add before displaying/auditing its payload")
    add = section(code, "func add(_ payload:", "func remove(id:")
    require("Set(values.keys).isSubset(of: allowed)" in add, "Unknown add keys not rejected")
    require('"password"' not in add and '"authKey"' not in add, "Credential add key allowed")
    require("permissionDenied" in add and "saveProxy" not in add, "Direct add can mutate")
    mutate = section(code, "private func mutate(", "private static func validateProxy(")
    require(mutate.index("change(&candidate)") < mutate.index("try Self.validateProxy(candidate)")
            < mutate.index("NetworkHub.shared.saveProxy(candidate, password: nil)"),
            "Proxy must be validated as a value copy before save")
    require(code.count(".saveProxy(") == 1, "Unexpected proxy mutation path")
    bypass = section(code, "private static func normalizeBypass(", "\n}\n")
    require("compactMap" not in bypass and "throw ConfigError.typeMismatch" in bypass,
            "Malformed bypass entries must not be silently dropped")
    require("valueSchema: .array(.string(maxLength: 253))" in code,
            "Keep old bridge array append/remove and pre-confirm type validation")
    bridge = (ROOT / "src/ios/NativeOffloads/ConfigOffloadBridge.swift").read_text()
    require(bridge.index("guard collection.addable") < bridge.index("let auditedPayload"),
            "Bridge no longer denies add before audit payload creation")
    closure = (CONFIG / "Fields/ClosureField.swift").read_text()
    collection = (CONFIG / "Fields/ConfigCollection.swift").read_text()
    require("struct HiddenField: ConfigField" in closure and "struct ReadOnlyField: ConfigField" in closure,
            "Local read-only/hidden APIs missing")
    require("var addable: Bool { get }" in collection, "Collection add gate missing")
    ast.parse(Path(__file__).read_text(), filename=__file__)
    print("PASS: local API, normalization-before-mutation, hidden secrets, disabled add, strict proxy source contracts")


def syntax_checks(required):
    parsed = False
    try:
        from tree_sitter import Language, Parser
        import tree_sitter_swift
    except ImportError:
        print("UNAVAILABLE: optional tree-sitter Swift grammar parser")
    else:
        tree = Parser(Language(tree_sitter_swift.language())).parse(SOURCE.read_bytes())
        require(not tree.root_node.has_error, "NetworkConfigFields.swift has Swift grammar errors")
        print("PASS: production NetworkConfigFields.swift tree-sitter grammar (not a typecheck)")
        parsed = True
    swift = shutil.which("swiftc")
    if swift:
        files = [SOURCE, CONFIG / "ConfigField.swift", CONFIG / "ConfigError.swift",
                 CONFIG / "Fields/ClosureField.swift", CONFIG / "Fields/ConfigCollection.swift"]
        subprocess.run([swift, "-frontend", "-parse", *map(str, files)], check=True)
        print("PASS: Swift compiler parse of production field and local interfaces (not a typecheck)")
        parsed = True
    else:
        print("UNAVAILABLE: swiftc/iOS compiler; no typecheck, iOS build or runtime test claimed")
    require(parsed or not required, "No Swift syntax parser available; provide swiftc or tree-sitter")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-syntax", action="store_true")
    args = parser.parse_args()
    source_checks()
    syntax_checks(args.require_syntax)


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, ValueError, IndexError, subprocess.CalledProcessError) as error:
        print("FAIL:", error, file=sys.stderr)
        sys.exit(1)
