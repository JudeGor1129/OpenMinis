#!/usr/bin/env python3
"""Exercise real stream and TextKit guards, without a live model or device."""
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

IOS = Path(__file__).resolve().parents[2] / 'src/ios'
md = (IOS / 'Views/Chat/SelectableMarkdownView.swift').read_text()
wire = (IOS / 'Providers/OpenAI/OpenAIProvider.swift').read_text()
agent = (IOS / 'Providers/OpenAI/OpenAIAgentProvider.swift').read_text()
fallback = (IOS / 'Agent/Chat/AIChatViewModel+Fallback.swift').read_text()
vm = (IOS / 'Agent/Chat/AIChatViewModel.swift').read_text()


def extract(text, start, stop):
    a = text.index(start)
    return text[a:text.index(stop, a + len(start))]


for start, stop in [('    func streamMessage(', '    private static func boundedStreamErrorBody'),
                    ('    func streamRaw(', '    // MARK: - Request Building')]:
    method = extract(wire, start, stop)
    assert 'let session = makeChatStreamSession()' in method
    assert 'defer { session.invalidateAndCancel() }' in method
    assert 'Self.boundedStreamErrorBody(byteStream)' in method
    assert 'finishTasksAndInvalidate()' not in method
    end = method.split('continuation.onTermination = ')[1]
    assert 'session.invalidateAndCancel()' in end and 'task.cancel()' in end
resp = extract(agent, '    private func streamResponsesAPI(', '    // MARK: - Prompt Cache Key')
assert resp.index('responses: for try await') < resp.index('case "response.completed":')
terminal = resp.split('case "response.completed":', 1)[1]
assert terminal.index('yield(.usage(') < terminal.index('yield(.done(') < terminal.index('break responses')
assert 'break responses' not in agent.split('    private func streamResponsesAPI(')[0]
assert fallback.count('try Self.checkRequestCancellation(error)') >= 4
assert 'try Self.checkRequestCancellation(streamError)' in vm
assert 'guard !sameRenderTarget || markdown != coordinator.lastMarkdown' in md
assert 'if canExtendStorage, let oldStorage =' in md
assert 'Self.isSafeAppendBoundary(attributed.string as NSString' in md
assert 'mtv.attributedText = liveStorage' not in md
paint = extract(md, '        let legacyBand: CGRect?', '        let layoutElapsed =')
assert 'Self.chatPaintBand(textView.bounds, viewport: textView.convert(window.bounds' in paint
assert 'textView.layoutManager.ensureLayout(forBoundingRect: region, in: textView.textContainer)' in paint
assert 'else if fastPathTaken && newAttachInTail == 0' in paint
assert 'if let band = legacyBand { textView.setNeedsDisplay(band) }' in paint
legacy = paint.split('} else if let band = legacyBand,', 1)[1].split('ensureLayoutMs =', 1)[0]
assert 'bounds.height + 800' not in legacy and 'textView.setNeedsLayout()' in legacy
print('PASS: iOS 15 redraw and viewport layout guards')
print('PASS: stream ownership, Responses terminal order, cancellation and cell reuse guards')

swift = r'''import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
// Foundation-only stand-ins for UIKit font identity and the LLM error cases.
typealias UIFont = NSString
extension NSAttributedString.Key { static let font = NSAttributedString.Key("NSFont") }
enum LLMError: Error { case cancelled, networkError(underlying: Error), other }
@main enum Test {
'''
swift += extract(wire, '    private static func boundedStreamErrorBody', '    // MARK: - Request body size guard')
swift += extract(fallback, '    nonisolated static func checkRequestCancellation', '    func streamWithAutoRetry(')
swift += extract(md, '    private static func chatPaintBand(', '    // END bounded chat display')
swift += extract(md, '    private static func isSafeAppendBoundary(', '    /// Recursively collect `.image`')
swift += r'''
    static func main() async throws {
        let tall = CGRect(x: 0, y: 0, width: 370, height: 100_000)
        func band(_ y: CGFloat, _ h: CGFloat = 800) -> CGRect? {
            chatPaintBand(tall, viewport: CGRect(x: 0, y: y, width: 390, height: h))
        }
        precondition(band(0) == CGRect(x: 0, y: 0, width: 370, height: 1040))
        precondition(band(55_000) == CGRect(x: 0, y: 54_760, width: 370, height: 1280))
        precondition(band(99_700)?.maxY == tall.maxY && band(99_700)?.height == 540)
        precondition(band(0, 99_999)?.height == 3584 && band(101_000) == nil)
        precondition(band(-801) == nil && band(0, 0) == nil && band(0, -1) == nil)
        precondition(band(.nan) == nil && band(0, .infinity) == nil)
        precondition(chatPaintBand(.null, viewport: tall) == nil)
        precondition(chatPaintBand(tall, viewport: .infinite) == nil)
        let scrolled = CGRect(x: 2, y: 9300, width: 321, height: 600)
        precondition(chatPaintBand(scrolled, viewport: tall) == scrolled)
        print("PASS: iOS 15 bounded layout, long messages, detached, scrolled and invalid geometry")
        for value in ["😀", "e\u{301}", "👨‍👩‍👧", "✈️", "👍🏽"] {
            let ns = (value + "中") as NSString
            for i in 0..<value.utf16.count {
                precondition(!isSafeAppendBoundary(ns, offset: i))
            }
            precondition(isSafeAppendBoundary(ns, offset: value.utf16.count))
            precondition(!isSafeAppendBoundary(ns, offset: ns.length))
        }
        let body = NSAttributedString(string: "a中c", attributes: [.font: "A" as NSString])
        let old = NSMutableAttributedString(attributedString: body)
        let middle = NSRange(location: 1, length: 1)
        old.addAttribute(.font, value: "B" as NSString, range: middle)
        precondition(!prefixesEqualIgnoringFontSubstitution(body, old))
        old.addAttribute(nsOriginalFontKey, value: "A" as NSString, range: middle)
        precondition(prefixesEqualIgnoringFontSubstitution(body, old))
        old.addAttribute(.init("different"), value: 1, range: middle)
        precondition(!prefixesEqualIgnoringFontSubstitution(body, old))
        precondition(!prefixesEqualIgnoringFontSubstitution(old, body))
        let errors: [Error] = [CancellationError(), URLError(.cancelled), LLMError.cancelled,
                               LLMError.networkError(underlying: URLError(.cancelled))]
        for e in errors {
            do { try checkRequestCancellation(e); fatalError("unexpected retry") }
            catch is CancellationError {}
        }
        try checkRequestCancellation(URLError(.timedOut))
        try checkRequestCancellation(LLMError.networkError(underlying: URLError(.networkConnectionLost)))
        let input = AsyncThrowingStream<UInt8, Error> { c in
            for _ in 0..<(64 * 1024) { c.yield(97) }
            c.finish(throwing: URLError(.timedOut)) // never read past limit
        }
        let text = try await boundedStreamErrorBody(input)
        precondition(text == String(repeating: "a", count: 65536))
        let broken = AsyncThrowingStream<UInt8, Error> { c in
            c.yield(98); c.finish(throwing: URLError(.timedOut))
        }
        do { _ = try await boundedStreamErrorBody(broken); fatalError("read error swallowed") }
        catch let e as URLError { precondition(e.code == .timedOut) }
        print("PASS: Swift graphemes, interior style changes, CJK substitution, cancellation and error byte cap")
    }
}
'''
if shutil.which('swiftc'):
    with tempfile.TemporaryDirectory() as td:
        source = Path(td) / 'Probe.swift'
        source.write_text(swift)
        exe = Path(td) / 'probe'
        subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', source, '-o', exe], check=True, timeout=90)
        subprocess.run([exe], check=True, timeout=20)
elif sys.platform == 'darwin':
    raise SystemExit('swiftc required on macOS')
else:
    print('SKIP: swiftc unavailable; source checks only')
