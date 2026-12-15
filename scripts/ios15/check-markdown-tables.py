#!/usr/bin/env python3
"""Check GFM source guards, then compile real production Swift parser fixtures."""
import argparse, re, shutil, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
PARSER = ROOT / 'src/ios/Agent/Markdown/MinisMarkdownParser.swift'
PREP = ROOT / 'src/ios/Views/Chat/MarkdownPrepRegex.swift'
FIXTURE = ROOT / 'scripts/ios15/tests/MarkdownTableTests.swift'
p = argparse.ArgumentParser()
p.add_argument('--require-swift', action='store_true')
args = p.parse_args()
def check(source):
    start = source.index('    fileprivate static func parseMarkdown<ResultType>')
    body = source[start:source.index('// MARK: - NodeType enum', start)]
    body = re.sub(r'//[^\n]*', '', body)
    assert '#available' not in body and '#unavailable' not in body, 'OS-gated GFM'
    match = re.search(r'let extensionNames: Set<String> = \[([^\]]+)\]', body)
    assert match, 'no unconditional extension set'
    assert set(re.findall(r'"([a-z]+)"', match[1])) == {'autolink', 'strikethrough', 'tagfilter', 'tasklist', 'table'}
    assert body.index('cmark_gfm_core_extensions_ensure_registered()') < body.index('cmark_find_syntax_extension')
    assert body.index('cmark_parser_attach_syntax_extension') < body.index('cmark_parser_feed')
    assert 'rows: unsafeNode.children.map(RawTableRow.init(unsafeNode:))' in source
source = PARSER.read_text()
check(source)
for bad in [source.replace(', "table"', ''), source.replace('let extensionNames: Set<String> =', 'if #available(iOS 16.0, *) {}\n        let extensionNames: Set<String> =')]:
    try: check(bad)
    except AssertionError: continue
    raise AssertionError('negative regression accepted')
print('PASS: unconditional GFM registration, AST bridge, 2 negative regressions')
renderer = (ROOT / 'src/ios/Views/Chat/SelectableMarkdownView.swift').read_text()
assert 'case .table(let alignments, let rows):' in renderer
assert 'final class TableScrollView: UIScrollView' in renderer
assert 'guard tailTrimmed.hasPrefix("|")' in PREP.read_text()
assert FIXTURE.is_file()
print('PASS: UIKit table renderer and streaming-tail guard retained')
swift = shutil.which('swift')
if not swift:
    print('UNAVAILABLE: Swift parser execution; no iOS UI/typecheck claimed')
    raise SystemExit(1 if args.require_swift else 0)
with tempfile.TemporaryDirectory(prefix='minis-gfm-table-') as directory:
    package = Path(directory)
    sources = package / 'Sources/MarkdownTableFixture'
    sources.mkdir(parents=True)
    for file in [PARSER, PREP]: shutil.copyfile(file, sources / file.name)
    shutil.copyfile(FIXTURE, sources / 'main.swift')
    (package / 'Package.swift').write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "MarkdownTableFixture", platforms: [.macOS(.v12)],
    dependencies: [.package(url: "https://github.com/swiftlang/swift-cmark", from: "0.4.0")],
    targets: [.executableTarget(name: "MarkdownTableFixture", dependencies: [
        .product(name: "cmark-gfm", package: "swift-cmark"),
        .product(name: "cmark-gfm-extensions", package: "swift-cmark")])])
''')
    subprocess.run([swift, 'run', '--package-path', str(package), '--jobs', '1', 'MarkdownTableFixture'], check=True, timeout=600)
print('PASS: production parser fixtures (not an iOS UI test)')
