#!/usr/bin/env python3
"""Run actual C window tests; on macOS also run production capture/scan fixtures."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
TESTS = ROOT / 'scripts/ios15/tests'


def run(*args):
    subprocess.run([str(a) for a in args], cwd=ROOT, check=True, timeout=120)


def check_wiring():
    executor = (IOS / 'iSH/ISHShellExecutor.m').read_text()
    coordinator = (IOS / 'Agent/ISH/ISHExecutionCoordinator.swift').read_text()
    tools = (IOS / 'Agent/Chat/AIChatViewModel+ConcurrentTools.swift').read_text()
    capture = (IOS / 'iSH/ISHShellOutputCapture.inc').read_text()
    glue = (IOS / 'Agent/Chat/AIChatViewModel+ISHCommand.swift').read_text()
    assert '#include "ISHShellOutputCapture.inc"' in executor
    assert 'fsContext:fsContext outputCapture:nil' in executor  # legacy callers
    assert 'ctx.pendingPreview.count < 128' in executor and '16 * 1024' in executor
    assert 'ctx.pendingURLs.count < 8' in executor and 'ctx.previewScheduled' in executor
    assert 'if (proxyEnv.count) [outputCapture disableArchive];' in executor
    assert 'if (ctx.outputCapture)' in executor and '[self readBoundedPipe:' in executor
    assert 'boundedOutput: true' in tools
    assert 'let canSkipFileScan = Self.canSkipShellFileScan(command: command)' in tools
    assert 'let preSnapshot: ShellFileScanSnapshot?' in tools
    assert 'snapshotMinisFileScan()' in tools
    assert 'var delta = await changedMinisFiles(since: before)' in tools
    file_tools = (IOS / 'Agent/Chat/AIChatViewModel+FileTools.swift').read_text()
    assert 'private nonisolated static func scanMinisFileChanges(' in file_tools
    assert 'let complete = Self.visitMinisFiles(at: base)' in file_tools
    assert 'shellFileEventGeneration(for: scanSessionId)' in tools
    assert 'recordShellScanResult(' in tools
    assert 'lack of an event never' in tools
    assert 'let postSnapshot' not in tools
    assert 'case ":", "true", "false": return true' in file_tools
    assert 'lstat(resolved.path, &fileStatus) == 0' in file_tools
    assert 'let size = Int(fileStatus.st_size)' in file_tools and 'fileStatus.st_ctimespec.tv_nsec' in file_tools
    assert 'fileIdentity: identity' in file_tools and 'fileStatus.st_dev' in file_tools and 'fileStatus.st_ino' in file_tools
    assert 'errorHandler: { _, _ in complete = false; return true }' in file_tools
    assert 'if !snapshot.complete' in file_tools
    tracker = (IOS / 'Agent/Sync/V2/SessionFileChangeTracker.swift').read_text()
    assert 'shellFileEventGenerations[sid, default: 0] &+= 1' in tracker
    assert 'drainAllWithMtimeFilter' in tracker  # sync drain remains separate
    assert 'func shellFileEventGeneration(for sessionId: String)' in tracker
    assert 'func recordShellScanResult(' in tracker
    assert '8 * 1024 * 1024' in capture
    assert capture.index('unlink(name)') < capture.index('ISHWriteAll(_fd,')
    assert 'O_EXCL | O_CLOEXEC | O_NOFOLLOW' in capture
    assert 'complete:(!_archiveFull && _reachedEOF)' in capture
    assert 'archiveEnabled: !privateAtLaunch && customEnv.isEmpty' in coordinator
    assert 'transcripts: privacy ? [] : snapshot.transcripts' in coordinator
    assert 'stdoutGap: snapshot.stdoutOmission' in coordinator and 'stderrGap: snapshot.stderrOmission' in coordinator
    assert 'dropLast(guardWidth)' in coordinator and 'dropFirst(guardWidth)' in coordinator
    assert 'Preview withheld by Privacy Mode' not in coordinator
    assert 'dispatch_group_notify(ctx.readersDrained' in executor
    assert 'if (_activeExecutions[key] == ctx)' in executor
    assert executor.count('dispatch_group_enter(ctx.readersDrained)') == 1
    assert executor.count('dispatch_group_leave(ctx.readersDrained)') == 1
    assert 'transcript.export(to: staged), !EnvVarPrivacyStore.isEnabled()' in glue
    assert 'boundedResult(timedCapture, exitCode: -1, timedOut: true)' in coordinator
    assert 'case "shell_execute" where shellCaptureNote != nil:' in tools
    assert 'else if let shellCaptureNote {' in tools
    print('PASS: bounded shell wiring, legacy fallback, privacy publication gates (source checks)', flush=True)


def check_observation(compiler, tmp):
    # Compile the production observation window with a deterministic state
    # provider, not the iOS kernel. No task_info or timers in this fixture.
    header = (IOS/'iSH/ISHKernel.h').read_text()
    kernel = (IOS/'iSH/ISHKernel.m').read_text()
    shape = header[header.index('typedef struct {', header.index('/// One aggregate')):header.index('FOUNDATION_EXPORT void MinisShellObservationBegin')]
    diagnostics_start = header.index('typedef struct {', header.index('// Process-wide diagnostics'))
    diagnostics_end = header.index('FOUNDATION_EXPORT void MinisShellObservationCopyDiagnostics', diagnostics_start)
    diagnostics = header[diagnostics_start:diagnostics_end]
    body = kernel.split('// [shell-observation-begin]', 1)[1].split('// [shell-observation-end]', 1)[0]
    assert 'task_info(' not in body and 'dispatch_source_create' not in body
    assert 'minis_note_shell_sample(footprint, pressureCritical);' in kernel
    src = tmp/'observation.c'
    src.write_text('''#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <assert.h>
#include <stdio.h>
struct minis_jit_status { uint32_t state; };
static void minis_jit_get_status(struct minis_jit_status *s) { s->state = 6; }
''' + shape + diagnostics + body + '''
int main(void) {
    minis_note_shell_sample(999, true); // idle ignored
    MinisShellObservationBegin();
    minis_note_shell_sample(100, false);
    MinisShellObservationBegin();
    minis_note_shell_sample(300, true);
    MinisShellObservation inner = MinisShellObservationEnd();
    assert(inner.samples == 0 && inner.sampledPeakBytes == 0 && inner.criticalTicks == 0);
    minis_note_shell_sample(200, false);
    minis_note_shell_sample(0, false);
    assert(pthread_mutex_lock(&shellObservationLock) == 0);
    minis_note_shell_sample(1200, true); // contention must never block the governor
    assert(pthread_mutex_unlock(&shellObservationLock) == 0);
    MinisShellObservation outer = MinisShellObservationEnd();
    assert(outer.samples == 3 && outer.sampledPeakBytes == 300 && outer.criticalTicks == 1);
    assert(outer.jitState == 6);
    MinisShellObservationBegin();
    MinisShellObservation quick = MinisShellObservationEnd();
    assert(quick.samples == 0 && quick.sampledPeakBytes == 0 && quick.criticalTicks == 0);
    puts("PASS: extracted observation code: overlap, contention, peak, reset and empty samples");
}
''')
    run(compiler, '-std=c11', '-pthread', '-O2', '-Wall', '-Wextra', '-Werror', src, '-o', tmp/'observation')
    run(tmp/'observation')


def preview_source():
    # Intentionally exclude all environment, settings and keychain access.
    coordinator = (IOS / 'Agent/ISH/ISHExecutionCoordinator.swift').read_text()
    redactor = (IOS / 'Shared/EnvVarRedactor.swift').read_text()
    glue = (IOS / 'Agent/Chat/AIChatViewModel+ISHCommand.swift').read_text()
    code = coordinator[coordinator.index('enum ShellOutputPreview {'):coordinator.index('/// Errors specific')]
    mask = redactor[:redactor.index('    /// Convenience wrapper')] + '}\n'
    cleanup = glue[glue.index('    nonisolated static func sanitizeTerminalOutput'):glue.index('// The native descriptors')]
    source = mask + '\n@MainActor enum AIChatViewModel {\n' + cleanup + '\n' + code
    assert 'loadAllValues' not in source and 'EnvVarStore' not in source
    return source


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--require-apple', action='store_true')
    options = cli.parse_args()
    check_wiring()
    compiler = shutil.which('clang') or shutil.which('cc')
    if not compiler:
        sys.exit('UNAVAILABLE: C compiler')
    with tempfile.TemporaryDirectory(prefix='minis-shell-check-') as d:
        tmp = Path(d)
        run(compiler, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-I', IOS/'iSH',
            TESTS/'shell_output_window.c', '-o', tmp/'window')
        run(tmp/'window')
        check_observation(compiler, tmp)
        production = tmp / 'PreviewProduction.swift'
        production.write_text(preview_source())
        assert (TESTS / 'ShellOutputPreviewTests.swift').is_file()
        swiftc = shutil.which('swiftc')
        if swiftc:
            run(swiftc, '-swift-version', '5', '-O', production, TESTS/'ShellOutputPreviewTests.swift', '-o', tmp/'preview')
            run(tmp/'preview')
        else:
            print('NOT RUN: Swift preview execution (requires swiftc)')
        if sys.platform != 'darwin' or not swiftc:
            print('NOT RUN: Objective-C Foundation execution, bridge typecheck and Swift scan fixtures (requires macOS/Xcode)')
            return 2 if options.require_apple else 0
        run(compiler, '-fobjc-arc', '-O2', '-framework', 'Foundation', '-I', IOS/'iSH',
            TESTS/'shell_capture_tests.m', '-o', tmp/'capture')
        run(tmp/'capture')
        bridge = tmp / 'bridge.swift'
        bridge.write_text('''import Foundation
func verify(_ url: URL) -> Bool {
    let capture = ISHShellOutputCapture(archiveEnabled: false)
    let output = capture.seal()
    return output.transcripts.contains { $0.isStdErr && $0.complete && $0.export(to: url) }
}
''')
        run(swiftc, '-swift-version', '5', '-typecheck', '-import-objc-header',
            IOS/'iSH/ISHShellExecutor.h', bridge)
        print('PASS: Swift imports the native capture interface', flush=True)
        # Compile the production helpers, not a second implementation of them.
        src = (IOS/'Agent/Chat/AIChatViewModel+FileTools.swift').read_text()
        type_start = src.index('struct MinisShellFileScanStamp:')
        type_end = src.index('// MARK: - File Tool Execution', type_start)
        scan_types = src[type_start:type_end]
        methods = src.split('    func snapshotMinisFiles()', 1)[1].split('    /// Resolve a minis:// URL', 1)[0]
        extracted = tmp / 'ScanProduction.swift'
        extracted.write_text('''import Foundation\n''' + scan_types + '''
@MainActor final class AIChatViewModel {
    nonisolated static let minisLinuxBaseDir = "/var/minis"
    let fixture: URL
    init(fixture: URL) { self.fixture = fixture }
    func resolveHostPath(_ path: String) -> URL? { fixture }
}
extension AIChatViewModel {
    func snapshotMinisFiles()''' + methods + '}\n')
        run(swiftc, '-swift-version', '5', '-O', extracted, TESTS/'ShellFileScanTests.swift', '-o', tmp/'scan')
        run(tmp/'scan')
    return 0


if __name__ == '__main__':
    sys.exit(main())
