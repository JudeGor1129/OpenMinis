#!/usr/bin/env python3
"""Hermetic RE-tools status guards/fixtures; never a doctor or device test.

Runs the exact embedded shell against synthetic proc files. When swiftc is
available, typechecks and executes the exact Swift metadata probe and lifecycle
gate with temporary fakefs data and a controllable fake executor. --require-swift
makes a missing compiler fatal. No App build, guest boot, installation, or actual
tool launch occurs.
"""
import argparse
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
MANAGER = ROOT / "src/ios/iSH/RootfsManager.swift"
VIEW = ROOT / "src/ios/Views/Rootfs/RootfsManagementView.swift"
SOURCE = MANAGER.read_text()
UI = VIEW.read_text()
MODEL = SOURCE.split("// MARK: - Read-only RE tools status\n", 1)[1].split("// MARK: - End RE tools status", 1)[0]
STATUS_UI = UI.split("// RE_TOOLS_STATUS_UI_BEGIN", 1)[1].split("// RE_TOOLS_STATUS_UI_END", 1)[0]
SHELL = textwrap.dedent(re.search(r'static let identityCommand = #"""\n(.*?)\n    """#', MODEL, re.S).group(1)) + "\n"
MANAGER_REFRESH = "    func refreshREToolsStatus(" + SOURCE.split("    func refreshREToolsStatus(", 1)[1].split("    /// Why `isInstalled`", 1)[0]
WRAPPER = MANAGER_REFRESH.split("    private func reToolsStatus(includeRuntime: Bool)", 1)[1]
LIFECYCLE = SOURCE.split("// MARK: - RE tools lifecycle gate\n", 1)[1].split("// MARK: - End RE tools lifecycle gate", 1)[0]
REFRESH = UI.split("    func refreshRETools(includeRuntime: Bool)", 1)[1].split("    func install()", 1)[0]


class SourceGuards(unittest.TestCase):
    def test_existing_xcode_registration(self):
        pbx = (ROOT / "src/ios/Minis.xcodeproj/project.pbxproj").read_text()
        for name in ("RootfsManagementView.swift", "RootfsManager.swift"):
            self.assertIn(name + " in Sources */ = {isa = PBXBuildFile", pbx)
        self.assertIn("MinisREToolsStatusSection(viewModel: viewModel)", UI)

    def test_bounded_opt_in_guest_probe(self):
        self.assertEqual(WRAPPER.count("executeCommandSync("), 1)
        for text in ("includeRuntime && installed", "!ISHKernel.shared.isBooted", "didResetWhileBooted", "timeout: 5", "result.exitCode == 0", "result.error.rawValue == 0"):
            self.assertIn(text, WRAPPER)
        self.assertNotIn("errorOutput", WRAPPER)
        self.assertNotRegex(WRAPPER, r'\b(?:boot|installIfNeeded|reset)\s*\(')
        self.assertNotRegex(WRAPPER + MODEL, r'\b(?:Process|posix_spawn|system)\s*\(')

    def test_background_refresh_and_manual_button(self):
        self.assertIn("RootfsManager.shared.refreshREToolsStatus(includeRuntime: includeRuntime)", REFRESH)
        self.assertIn("reToolsLifecycle.refresh(read: { self.reToolsStatus(includeRuntime: includeRuntime) }, publish: completion)", MANAGER_REFRESH)
        order = ("guard beginRefresh() else", "DispatchQueue.global(qos: .utility).async", "let value = read()", "DispatchQueue.main.async", "defer { self.end(.refresh) }", "publish(value)")
        self.assertEqual(sorted(order, key=LIFECYCLE.index), list(order))
        self.assertNotRegex(LIFECYCLE, r"\b(?:wait|sync)\s*\(")
        self.assertIn("refreshRETools(includeRuntime: false)", REFRESH)
        self.assertIn("pendingREToolsRefresh", REFRESH)
        self.assertEqual(UI.count("refreshRETools(includeRuntime: true)"), 1)
        self.assertIn(".disabled(viewModel.isRefreshingRETools || viewModel.isProcessing)", STATUS_UI)
        for newer_api in ("NavigationStack", "ContentUnavailableView", "ViewThatFits", "onChange(of:initial:"):
            self.assertNotIn(newer_api, STATUS_UI)

    def test_all_mutations_acquire_before_work(self):
        entry = "\n        try reToolsLifecycle.beginMutation()\n        defer { reToolsLifecycle.endMutation() }\n"
        for signature in ("func installIfNeeded() throws {", "func reset(keepUserData: Bool = false) throws -> URL? {", "func restoreUserData(from backupURL: URL) throws {"):
            self.assertTrue(SOURCE.split(signature, 1)[1].startswith(entry), signature)
        reset = SOURCE.split("func reset(keepUserData:", 1)[1].split("func restoreUserData(", 1)[0]
        self.assertLess(reset.index("copyItem(at: userDataPath"), reset.index("recordResetWhileBooted()"))
        self.assertLess(reset.index("recordResetWhileBooted()"), reset.index("try discardOldRootfs()"))
        for signature in ("func install() {", "func resetRootfs(keepUserData: Bool) {", "func restoreBackup() {"):
            self.assertTrue(UI.split(signature, 1)[1].startswith("\n        guard !rootfsActionsDisabled else { return }"), signature)
        self.assertEqual(UI.count(".disabled(viewModel.rootfsActionsDisabled"), 4)
        self.assertIn("isProcessing || isRefreshingRETools || reToolsStatus?.identity == .probeNeedsRestart", UI)

    def test_unconfirmed_timeout_is_not_released_as_safe(self):
        self.assertIn("result.error == .timeout || result.error == .cancelled", WRAPPER)
        self.assertIn("reToolsLifecycle.recordUnconfirmedProbeExit()", WRAPPER)
        self.assertIn("guard !probeExitUnconfirmed else { throw MutationError.probeExitUnconfirmed }", LIFECYCLE)
        self.assertLess(WRAPPER.index("reToolsLifecycle.hasUnconfirmedProbeExit"), WRAPPER.index("executeCommandSync("))

    def test_file_bridge_limits_and_secret_allowlist(self):
        for text in ("dataPath", "resolvingSymlinksInPath()", 'base.path + "/"', "FileAttributeType == .typeRegular", "read(upToCount: 65_537)"):
            self.assertIn(text, MODEL)
        self.assertNotRegex(MODEL, r'\bData\s*\(\s*contentsOf:')
        for text in ("EnvVarStore", "ProcessInfo", "getenv(", "print(", "logger.", "NSLog("):
            self.assertNotIn(text, MODEL)
        config = MODEL.split("private struct PathConfiguration", 1)[1].split("private static func guestPath", 1)[0]
        self.assertEqual(re.findall(r'case \w+ = "([A-Z_]+)"', config), ["GHIDRA_INSTALL_DIR", "JAVA_HOME"])
        for text in ("/package.json", "/Ghidra/application.properties", 'property("JAVA_VERSION"', "minis-ish-compat.json", "record.schema == 1", "record.baseVersion == reaVersion"):
            self.assertIn(text, MODEL)

    def test_no_connectivity_success_inferred(self):
        for text in ("待验证", "需重验", "清单版本", "兼容准备记录", "未启动 JVM"):
            self.assertIn(text, STATUS_UI)
        self.assertNotIn(".green", STATUS_UI)
        self.assertNotIn("checkmark.circle", STATUS_UI)
        self.assertNotIn("runtimeVerified ? .available", MODEL)
        self.assertIn("未核验适配文件哈希", MODEL)
        self.assertIn("当前 runtime 联通仍需重验", MODEL)
        self.assertIn('[ -r "$proc/environ" ]', SHELL)
        self.assertNotRegex(SHELL, r'(?:<|cat|head|read|env|printenv).*\$proc/environ')
        self.assertNotRegex(SHELL, r'\b(?:rea|doctor|java|node|analyzeHeadless|apk|npm)\b')


class ShellFixtures(unittest.TestCase):
    def probe(self, start="12345", missing=(), stat=None, comm="fixture ) name", newline=True):
        with tempfile.TemporaryDirectory(prefix="minis-re-status-") as temp:
            root = Path(temp)
            for name in ("status", "environ"):
                if name not in missing:
                    (root / name).write_text("PRIVATE_SENTINEL_DO_NOT_PRINT")
            if "stat" not in missing:
                content = stat if stat is not None else "77 (" + comm + ") " + " ".join(["S"] + ["0"] * 18 + [start] + ["0"] * 5)
                (root / "stat").write_text(content + ("\n" if newline else ""))
            before = {p.name: p.read_bytes() for p in root.iterdir()}
            command = SHELL.replace('proc="/proc/$$"', "proc=" + shlex.quote(temp), 1)
            result = subprocess.run(["/bin/sh", "-c", command], capture_output=True, text=True, timeout=5, env={"PATH": "/no-external-commands", "ENV": "/dev/null"})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(before, {p.name: p.read_bytes() for p in root.iterdir()})
            self.assertNotIn("PRIVATE_SENTINEL", result.stdout + result.stderr)
            fields = dict(line.split("=", 1) for line in result.stdout.splitlines())
            self.assertEqual(set(fields), {"minis_re_tools_probe", "status", "environ", "starttime"})
            self.assertEqual(fields["minis_re_tools_probe"], "1")
            return fields

    def test_positive_starttime_and_parentheses(self):
        self.assertEqual(self.probe()["starttime"], "nonzero")

    def test_zero_and_zero_padded_starttime(self):
        for start in ("0", "00000"):
            with self.subTest(start=start):
                self.assertEqual(self.probe(start=start)["starttime"], "zero")

    def test_invalid_or_negative_starttime(self):
        for start in ("-1", "1x", "$(false)"):
            with self.subTest(start=start):
                self.assertEqual(self.probe(start=start)["starttime"], "invalid")

    def test_missing_identity_files(self):
        for name in ("status", "environ", "stat"):
            with self.subTest(name=name):
                fields = self.probe(missing=(name,))
                self.assertEqual(fields["starttime" if name == "stat" else name], "invalid" if name == "stat" else "missing")

    def test_malformed_short_and_unterminated_stat(self):
        for stat in ("", "not a stat record", "77 (name) S 0 0"):
            with self.subTest(stat=stat):
                self.assertEqual(self.probe(stat=stat)["starttime"], "invalid")
        self.assertEqual(self.probe(newline=False)["starttime"], "invalid")


SWIFT_FIXTURE = r'''
var checks = 0
func expect(_ value: @autoclosure () -> Bool, _ label: String) {
    checks += 1
    precondition(value(), label)
}
let fm = FileManager.default
let fixture = fm.temporaryDirectory.appendingPathComponent("minis-re-tools-" + UUID().uuidString)
let dataRoot = fixture.appendingPathComponent("data")
try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: fixture) }
func put(_ path: String, _ text: String) throws {
    let url = dataRoot.appendingPathComponent(String(path.dropFirst()))
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}
func remove(_ path: String) throws {
    try fm.removeItem(at: dataRoot.appendingPathComponent(String(path.dropFirst())))
}
func status(_ installed: Bool = true, _ identity: RootfsREToolsStatus.RuntimeIdentity = .notChecked) -> RootfsREToolsStatus {
    RootfsREToolsProbe.snapshot(dataPath: dataRoot, rootfsInstalled: installed, identity: identity)
}
let pkg = "/usr/local/lib/node_modules/rea-agents"
let ghidra = "/opt/ios-re-tools/ghidra_12.2_PUBLIC"
let config = "/root/.config/rea/rea.json"
let marker = pkg + "/minis-ish-compat.json"
let packageText = #"{"name":"rea-agents","version":"7.0.0"}"#
let configurationText = #"{"GHIDRA_INSTALL_DIR":"/opt/ios-re-tools/ghidra_12.2_PUBLIC","JAVA_HOME":"/opt/test-jdk","ignored":"PRIVATE_UNLISTED_VALUE"}"#
expect(status(false).rea.installation == .unavailable, "uninstalled rootfs is unavailable, not missing REA")
expect(status(false).ghidra.version == nil, "unavailable rootfs has no stale version")
expect(status().rea.installation == .notDetected, "empty rootfs has no common REA install")
expect(status().ghidra.installation == .notDetected, "empty rootfs has no common Ghidra install")
try put(pkg + "/package.json", packageText)
expect(status().rea.installation == .incomplete, "manifest alone cannot imply complete installation")
try put("/usr/local/bin/rea", pkg + "/scripts/rea.mjs")
try put(pkg + "/scripts/rea.mjs", "// fixture, never executed")
expect(status().rea.installation == .filesFound, "REA file evidence")
expect(status().rea.version == "7.0.0", "version from manifest")
expect(status().identity == .notChecked, "installation is not connectivity")
try put(ghidra + "/Ghidra/application.properties", "application.name=Ghidra\napplication.version=12.2\n")
expect(status().ghidra.installation == .incomplete, "Ghidra metadata alone not complete")
try put(ghidra + "/support/analyzeHeadless", "# fixture, never executed")
expect(status().ghidra.installation == .filesFound, "discover common Ghidra folder")
expect(status().ghidra.version == "12.2", "Ghidra metadata version")
try put(config, configurationText)
try put("/opt/test-jdk/release", "JAVA_VERSION=\"25.0.5.1\"\n")
expect(status().javaVersion == "25.0.5.1", "JDK release metadata")
expect(status().configuration.contains("Ghidra 已指定"), "whitelisted path presence")
expect(!status().configuration.contains("PRIVATE_UNLISTED_VALUE"), "unlisted configuration never displayed")
expect(status().compatibility.contains("未发现"), "missing compat marker not verified")
try put(marker, #"{"schema":1,"base_version":"7.0.0","compatibility_prepared":true,"runtime_verified":false}"#)
expect(status().compatibility.contains("未做 runtime 验证"), "prepared marker is pending")
expect(status().identity == .notChecked, "marker never changes runtime result")
try put(marker, #"{"schema":1,"base_version":"7.0.0","compatibility_prepared":true,"runtime_verified":true}"#)
expect(status().compatibility.contains("仍需重验"), "historical verified flag cannot green current runtime")
try put(marker, #"{"schema":1,"base_version":"6.0.0","compatibility_prepared":true,"runtime_verified":true}"#)
expect(status().compatibility.contains("不匹配"), "compat base version drift")
try put(marker, #"{"schema":2,"base_version":"7.0.0","compatibility_prepared":true,"runtime_verified":false}"#)
expect(status().compatibility.contains("不匹配"), "unknown marker schema")
try put(marker, "{")
expect(status().compatibility.contains("不匹配"), "malformed marker degrades")
try put(pkg + "/package.json", String(repeating: "x", count: 65_537))
expect(status().rea.installation == .unavailable, "oversized manifest is not read")
try put(pkg + "/package.json", #"{"name":"wrong-package","version":"7.0.0"}"#)
expect(status().rea.installation == .unavailable, "wrong npm manifest")
try put(pkg + "/package.json", #"{"name":"rea-agents","version":"7.0.0\nPRIVATE"}"#)
expect(status().rea.version == nil, "unsafe version is not displayed")
try put(pkg + "/package.json", packageText)
try put(config, #"{"GHIDRA_INSTALL_DIR":"/opt/missing"}"#)
expect(status().ghidra.installation == .incomplete, "explicit broken config must not fall back")
try put(config, #"{"GHIDRA_INSTALL_DIR":"/../../outside"}"#)
expect(status().configuration.contains("无效"), "traversal configuration rejected")
try put(config, #"{"GHIDRA_INSTALL_DIR":42}"#)
expect(status().configuration.contains("无效"), "nonstring path is invalid")
let outside = fixture.appendingPathComponent("outside")
// Resolve a real external leaf, not a dangling descendant: Foundation may
// preserve an unresolved path when its final component does not exist.
// Valid outside metadata and a launcher make confinement bypass observable.
try fm.createDirectory(at: outside.appendingPathComponent("Ghidra"), withIntermediateDirectories: true)
try fm.createDirectory(at: outside.appendingPathComponent("support"), withIntermediateDirectories: true)
try Data("application.version=98.76.54\n".utf8).write(to: outside.appendingPathComponent("Ghidra/application.properties"))
try Data("# external fixture, never executed".utf8).write(to: outside.appendingPathComponent("support/analyzeHeadless"))
try fm.createSymbolicLink(at: dataRoot.appendingPathComponent("link"), withDestinationURL: outside)
try put(config, #"{"GHIDRA_INSTALL_DIR":"/link"}"#)
expect(status().ghidra.installation == .unavailable, "native symlink escape rejected")
expect(status().ghidra.version == nil, "external symlink metadata must not be returned")
try put(config, configurationText)
try put(ghidra + "/Ghidra/application.properties", "application.version=12.2 PRIVATE\n")
expect(status().ghidra.version == nil, "unsafe Ghidra version rejected")
expect(status().ghidra.installation == .unavailable, "invalid Ghidra metadata not missing")
try put(ghidra + "/Ghidra/application.properties", "application.version=12.2\n")
try remove(pkg + "/scripts/rea.mjs")
expect(status().rea.installation == .incomplete, "missing launcher dependency")
let good = "minis_re_tools_probe=1\nstatus=present\nenviron=present\nstarttime=nonzero\n"
expect(RootfsREToolsProbe.parseIdentity(good) == .available, "proc prerequisite result")
for bad in ["", good + "status=missing\n", good + "extra=1\n", good.replacingOccurrences(of: "probe=1", with: "probe=2"), String(repeating: "a", count: 513)] {
    expect(RootfsREToolsProbe.parseIdentity(bad) == .unavailable, "malformed probe must fail closed")
}
for bad in [good.replacingOccurrences(of: "status=present", with: "status=missing"), good.replacingOccurrences(of: "environ=present", with: "environ=missing"), good.replacingOccurrences(of: "starttime=nonzero", with: "starttime=zero"), good.replacingOccurrences(of: "starttime=nonzero", with: "starttime=invalid")] {
    expect(RootfsREToolsProbe.parseIdentity(bad) == .upgradeRequired, "missing proc prerequisite needs runtime attention")
}
expect(status(true, .available).rea.installation == .incomplete, "proc availability never repairs missing installation files")
try put(pkg + "/scripts/rea.mjs", "// restored fixture, never executed")
expect(status(true, .available).rea.installation == .filesFound, "restored installation is discovered independently of proc identity")
expect(status(true, .available).rea.summary.contains("待验证"), "proc availability never validates tool")
expect(status(true, .available).identity.summary.contains("联通待验证"), "identity summary is not green connectivity")
expect(status(false, .restartRequired).identity == .restartRequired, "reset lifecycle result survives")
print("PASS: Foundation-only Swift typecheck and \(checks) metadata/parser assertions; not an App build or runtime acceptance")
'''


# Wire the exact manager refresh functions and lifecycle implementation to
# deterministic test doubles. Production mutation entry guards are checked
# above; the test mutation touches only in-memory state, never a real rootfs.
SWIFT_LIFECYCLE = r'''
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}
func wait(_ flag: DispatchSemaphore, _ stage: String) {
    check(flag.wait(timeout: .now() + 8) == .success, "test did not reach \(stage)")
}
func drainMain(until finished: () -> Bool) {
    let deadline = Date().addingTimeInterval(8)
    while !finished() && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    check(finished(), "missing status publication")
}

struct FakeResult {
    enum Failure: Int { case none = 0, timeout = -3, cancelled = -4 }
    var error: Failure
    var exitCode: Int { error == .none ? 0 : -1 }
    var output: String {
        "minis_re_tools_probe=1\nstatus=present\nenviron=present\nstarttime=nonzero\n"
    }
}
final class FakePlan {
    let checked = DispatchSemaphore(value: 0)
    let start = DispatchSemaphore(value: 0)
    let executing = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)
    let result: FakeResult
    init(_ error: FakeResult.Failure) { result = FakeResult(error: error) }
}
final class ISHKernel {
    static let shared = ISHKernel()
    var isBooted: Bool {
        guard let plan = ISHShellExecutor.plan else { preconditionFailure("unexpected guest boot check") }
        check(!Thread.isMainThread, "probe running on UI thread")
        plan.checked.signal()
        wait(plan.start, "executor admission")
        return true
    }
}
enum ISHShellExecutor {
    // Only changed between completed reads, never while a worker can use it.
    static var plan: FakePlan?
    static func executeCommandSync(_ command: String, timeout: TimeInterval, lineCallback: ((String) -> Void)?) -> FakeResult {
        check(command == RootfsREToolsProbe.identityCommand && timeout == 5 && lineCallback == nil, "changed probe contract")
        guard let plan else { preconditionFailure("unexpected guest execution") }
        plan.executing.signal()
        wait(plan.finish, "executor completion")
        return plan.result
    }
}
final class FakeManager {
    let reToolsLifecycle = RootfsREToolsLifecycle()
    let dataPath: URL
    var isInstalled = true
    var mutations = 0
    var didResetWhileBooted: Bool { reToolsLifecycle.didResetWhileBooted }
    init(_ path: URL) { dataPath = path }
    func simulateReset() throws {
        try reToolsLifecycle.beginMutation()
        defer { reToolsLifecycle.endMutation() }
        mutations += 1
        reToolsLifecycle.recordResetWhileBooted()
        isInstalled = false
    }
@@MANAGER_REFRESH@@
}

func rejectedReset(_ manager: FakeManager, _ expected: RootfsREToolsLifecycle.MutationError, _ stage: String) {
    do {
        try manager.simulateReset()
        preconditionFailure("reset entered mutation at \(stage)")
    } catch let error as RootfsREToolsLifecycle.MutationError {
        check(error == expected, "wrong reset error at \(stage)")
    } catch {
        preconditionFailure("unexpected reset error at \(stage): \(error)")
    }
}

func runProbe(_ manager: FakeManager, error: FakeResult.Failure) -> RootfsREToolsStatus.RuntimeIdentity {
    let plan = FakePlan(error)
    ISHShellExecutor.plan = plan
    var outcome: RootfsREToolsStatus.RuntimeIdentity?
    check(manager.refreshREToolsStatus(includeRuntime: true) { status in
        check(Thread.isMainThread, "status not published on main")
        rejectedReset(manager, .busy, "main publication")
        outcome = status.identity
    }, "initial refresh not admitted")
    wait(plan.checked, "boot check after installation check")
    rejectedReset(manager, .busy, "before guest execution")
    plan.start.signal()
    wait(plan.executing, "execution")
    rejectedReset(manager, .busy, "while guest running")
    check(manager.mutations == 0 && manager.isInstalled, "blocked reset mutated state")
    plan.finish.signal()
    drainMain { outcome != nil }
    ISHShellExecutor.plan = nil
    return outcome!
}

let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("minis-lifecycle-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: fixture) }
let manager = FakeManager(fixture)
try manager.reToolsLifecycle.beginMutation()
check(!manager.refreshREToolsStatus(includeRuntime: true) { _ in
    preconditionFailure("refresh published during an active mutation")
}, "refresh admitted during mutation")
manager.reToolsLifecycle.endMutation()
check(runProbe(manager, error: .none) == .available, "successful guest identity parse lost")
try manager.simulateReset()
var afterReset: RootfsREToolsStatus.RuntimeIdentity?
check(manager.refreshREToolsStatus(includeRuntime: true) { afterReset = $0.identity }, "post-reset refresh rejected")
drainMain { afterReset != nil }
check(manager.mutations == 1 && afterReset == .restartRequired, "old result or guest reused after reset")

for error in [FakeResult.Failure.timeout, .cancelled] {
    let manager = FakeManager(fixture)
    check(runProbe(manager, error: error) == .probeNeedsRestart, "unconfirmed exit misclassified")
    rejectedReset(manager, .probeExitUnconfirmed, "after probe completed without exit confirmation")
    var followup: RootfsREToolsStatus.RuntimeIdentity?
    check(manager.refreshREToolsStatus(includeRuntime: true) { followup = $0.identity }, "metadata after timeout unavailable")
    drainMain { followup != nil }
    check(followup == .probeNeedsRestart && manager.mutations == 0, "timeout quarantine lost")
}
print("PASS: exact Swift refresh lifecycle rejects overlap at admission, execution and publication; timeout/cancel fail closed")
'''


class SwiftFixtures(unittest.TestCase):
    @unittest.skipUnless(shutil.which("swiftc"), "swiftc unavailable: Foundation Swift typecheck/metadata fixtures NOT run")
    def test_exact_foundation_swift_model(self):
        self.compile_and_run(MODEL + "\n" + SWIFT_FIXTURE)

    @unittest.skipUnless(shutil.which("swiftc"), "swiftc unavailable: Swift fake-executor timing fixtures NOT run")
    def test_exact_refresh_lifecycle(self):
        self.compile_and_run(MODEL + "\n" + LIFECYCLE + "\n" + SWIFT_LIFECYCLE.replace("@@MANAGER_REFRESH@@", MANAGER_REFRESH))

    @unittest.skipUnless(shutil.which("swiftc"), "swiftc unavailable: confinement mutation fixture NOT run")
    def test_swift_model_rejects_confinement_bypass(self):
        guard = '        guard target.path.hasPrefix(base.path + "/") else { return nil }'
        self.assertEqual(MODEL.count(guard), 1)
        bypassed = MODEL.replace(guard, '', 1)
        self.compile_and_run(bypassed + "\n" + SWIFT_FIXTURE,
                             expected_failure="native symlink escape rejected")

    def compile_and_run(self, body, expected_failure=None):
        with tempfile.TemporaryDirectory(prefix="minis-re-swift-") as temp:
            source = Path(temp) / "main.swift"
            binary = Path(temp) / "re-status-fixture"
            source.write_text("import Foundation\n" + body)
            compiler = shutil.which("swiftc")
            checked = subprocess.run([compiler, "-swift-version", "5", "-typecheck", str(source)], capture_output=True, text=True, timeout=120)
            self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)
            compiled = subprocess.run([compiler, "-swift-version", "5", str(source), "-o", str(binary)], capture_output=True, text=True, timeout=120)
            self.assertEqual(compiled.returncode, 0, compiled.stdout + compiled.stderr)
            tested = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            if expected_failure is not None:
                self.assertNotEqual(tested.returncode, 0, "Unsafe model mutation was accepted")
                self.assertIn(expected_failure, tested.stdout + tested.stderr)
                print("PASS: confinement bypass mutation rejected by real Swift fixture")
            else:
                self.assertEqual(tested.returncode, 0, tested.stdout + tested.stderr)
                print(tested.stdout.strip())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-swift", action="store_true", help="fail instead of skipping Swift metadata/typecheck fixtures when swiftc is unavailable")
    args, remaining = parser.parse_known_args()
    if args.require_swift and not shutil.which("swiftc"):
        parser.error("swiftc is required but unavailable; no Swift or App validation can be claimed")
    unittest.main(argv=[__file__] + remaining, verbosity=2)
