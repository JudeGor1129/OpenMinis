#!/usr/bin/env python3
"""Execute the complete production WorkBuddy request builders in a local SwiftPM fixture.

Only synthetic XCTest inputs execute. No source extraction, account operations,
Keychain reads, dependency downloads, signing or app installation are performed.
Requires macOS/Xcode (Combine, Security and URLSession.AsyncBytes).
"""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
SOURCES = (
    'Providers/ProviderAdapterProfile.swift',
    'Providers/ProviderAdapterCompiler.swift',
    'Providers/ProviderAdapterRuntime.swift',
    'Providers/OpenAI/OpenAIProvider.swift',
    'Providers/WorkBuddy/WorkBuddyGlobalOAuthManager.swift',
    'Providers/WorkBuddy/WorkBuddyOAuthManager.swift',
    'Providers/LLMProvider.swift',
    'Providers/LLMTypes.swift',
    'Providers/LLMError.swift',
    'Providers/URLBuilding.swift',
    'Providers/ThinkingLevelCatalog.swift',
    'Providers/ResponseIdleTimeoutSetting.swift',
)
DEPENDENCIES = ROOT / 'scripts/ios15/fixtures/WorkBuddyWireDependencies.swift'
TESTS = IOS / 'MinisTests/WorkBuddyWireTests.swift'
PACKAGE = '''// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "WorkBuddyWireFixture",
    platforms: [.macOS(.v12)],
    targets: [
        .target(name: "MinisWire"),
        .testTarget(name: "MinisWireTests", dependencies: ["MinisWire"])
    ],
    swiftLanguageVersions: [.v5]
)
'''


def fixture_inputs():
    inputs = [IOS / path for path in SOURCES] + [DEPENDENCIES,
        ROOT / 'scripts/ios15/fixtures/NetworkRoutingDependencies.swift', TESTS]
    missing = [str(path.relative_to(ROOT)) for path in inputs if not path.is_file()]
    if missing:
        raise ValueError('missing fixture inputs: ' + ', '.join(missing))
    names = [path.name for path in inputs[:-1]]
    if len(names) != len(set(names)):
        raise ValueError('duplicate fixture source basename')
    return inputs


def materialize_package(package):
    """Stage complete byte-identical sources; callable without Swift for auditing."""
    inputs = fixture_inputs()
    sources = package / 'Sources/MinisWire'
    tests = package / 'Tests/MinisWireTests'
    sources.mkdir(parents=True)
    tests.mkdir(parents=True)
    (package / 'Package.swift').write_text(PACKAGE, encoding='utf-8')
    for path in inputs:
        destination = (tests if path == TESTS else sources) / path.name
        shutil.copyfile(path, destination)
        if destination.read_bytes() != path.read_bytes():
            raise RuntimeError('Fixture input differs from original: ' + str(path))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-swift', action='store_true',
                        help='exit 2 rather than skip when Xcode Swift is unavailable')
    args = parser.parse_args()
    # Missing/ambiguous inputs are failures even on hosts that cannot run Swift.
    try:
        fixture_inputs()
    except ValueError as error:
        print('ERROR: ' + str(error), file=sys.stderr)
        return 1
    if not shutil.which('xcrun'):
        print('UNAVAILABLE: Xcode xcrun/Swift is required for the production WorkBuddy wire fixture.', flush=True)
        return 2 if args.require_swift else 0
    probe = subprocess.run(['xcrun', '--find', 'swift'], capture_output=True, text=True)
    if probe.returncode or not probe.stdout.strip():
        print('UNAVAILABLE: xcrun cannot locate Xcode Swift for the production WorkBuddy wire fixture.', flush=True)
        return 2 if args.require_swift else 0
    # No package dependencies: automatic resolution is disabled and no external
    # packages are downloaded. DEBUG capture dependencies and shipped branches
    # are both compiled; only request-building XCTest methods execute.
    with tempfile.TemporaryDirectory(prefix='minis-workbuddy-wire-') as directory:
        package = Path(directory)
        materialize_package(package)
        for configuration in ('debug', 'release'):
            command = ['xcrun', 'swift', 'test', '--package-path', str(package),
                       '--configuration', configuration,
                       '--disable-automatic-resolution', '-j', '2']
            print('+ ' + ' '.join(command), flush=True)
            result = subprocess.run(command, cwd=ROOT)
            if result.returncode:
                return result.returncode if result.returncode > 0 else 1
    print('WorkBuddyWire: production request fixture passed (Debug and Release)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
