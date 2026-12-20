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
    ast.parse(Path(__file__).read_text(), filename=__file__)
    print("PASS: split EnvironmentObject bridge, idempotent timer, scene-phase suspension, cancellable sync refresh")
if __name__ == "__main__": main()
