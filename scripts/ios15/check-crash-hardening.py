#!/usr/bin/env python3
"""Source contracts for the crash clusters in the 2026-12-20 report."""
from pathlib import Path
import ast
ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / "src/ios"
def between(text, start, end):
    assert start in text, start
    return text.split(start, 1)[1].split(end, 1)[0]
def main():
    content = (IOS / "Views/ContentView.swift").read_text()
    split = between(content, "private var splitLayout: some View", "// MARK: - Stack Layout")
    assert "detailView\n                .environmentObject(shareCoordinator)\n                .appFontScale()" in split
    chat = (IOS / "Views/Chat/AIChatView.swift").read_text()
    monitor = between(chat, "class SystemResourceMonitor", "// MARK: - Main View")
    assert "guard timer == nil else { return }" in monitor
    assert "DispatchQueue.main.async" not in monitor
    assert "timer?.invalidate()" in monitor
    live = (IOS / "Views/Chat/ToolLiveSheet.swift").read_text()
    assert live.count("@Environment(\\.scenePhase) private var scenePhase") == 2
    assert live.count("guard snapshotTimer == nil, scenePhase == .active else { return }") == 2
    assert live.count(".onChange(of: scenePhase)") == 2
    assert "if live && isCurrentShell && scenePhase == .active" in live
    assert "if live && isShell { resourceMonitor.start() }" not in live
    assert live.count("stopBrowserTimer()") >= 4
    for relative in ("Views/Sync/CloudSyncSettingsV2View.swift", "Views/Sync/SyncMigrationDetailView.swift"):
        source = (IOS / relative).read_text()
        code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("//"))
        assert ".task { await refreshLoop() }" in code, relative
        assert ".onReceive(timer" not in code
    editor = (IOS / "Views/Settings/NetworkMountEditorView.swift").read_text()
    assert "private enum NetworkMountEditorAlert: String, Identifiable" in editor
    assert editor.count(".alert(item: $activeAlert)") == 1
    assert "confirmSaveUntested" not in editor and "confirmDelete" not in editor
    assert "@State private var testGeneration: UInt64 = 0" in editor
    assert "editorIsActive = false\n            testGeneration &+= 1\n            isTesting = false\n            activeAlert = nil" in editor
    assert "guard editorIsActive, generation == testGeneration else { return }" in editor
    assert "if let testedConfig, testedConfig != formSignature { return }" in editor
    assert "if let r = testResult, currentConfigTested, r.cert != nil" in editor

    math = (IOS / "Agent/Markdown/SwiftMathRenderer.swift").read_text()
    assert "cache.countLimit = 128" in math
    assert "cache.totalCostLimit = 24 * 1024 * 1024" in math
    assert "cache.removeAllObjects()" in math
    assert "maximumCachedImageBytes = 8 * 1024 * 1024" in math
    assert "guard isSupportedRasterSize(size) else { return nil }" in math
    assert math.count("guard Thread.isMainThread else { return nil }") == 2
    assert math.count("cache.setObject(result, forKey: key, cost: cost)") == 2
    assert math.count("guard cost <= maximumCachedImageBytes else { return result }") == 2
    assert "guard isSupportedRasterSize(pixelSize) else { return nil }" in math

    ast.parse(Path(__file__).read_text(), filename=__file__)
    print("PASS: split bridge, timer lifecycle, async alert invalidation, single alert state and bounded main-thread math cache")
if __name__ == "__main__": main()
