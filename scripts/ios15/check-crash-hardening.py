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
    context = between(chat, "private struct ChatContextCapacityPresenter", "private struct ChatContextCapacitySheet")
    assert ".sheet(item: $prompt, onDismiss: handleDismiss)" in context
    assert ".interactiveDismissDisabled()" in context
    assert "vm.cancelCompactBeforeSend()" in context and "vm.showContextExhaustedPrompt = false" in context
    assert "vm.compactAndSend()" in context and "vm.autoCompactEnabled = true" in context
    assert ".confirmationDialog(\n            AppLocalized(vm.showContextExhaustedPrompt" not in chat
    assert ".sheet(isPresented: $showAttachmentMenu, onDismiss: presentPendingAttachmentDestination)" in chat
    assert "private struct AttachmentChoiceSheet: View" in chat
    chooser = between(chat, "private var attachmentChoices:", "/// Opens the current chat workspace")
    for dest in ("camera", "photos", "file"):
        assert f"pendingAttachmentDestination = .{dest}\n                showAttachmentMenu = false" in chooser
    assert "onCancel: { showAttachmentMenu = false }" in chooser
    assert "onDismiss: presentPendingAttachmentDestination" in between(chat, "CompactAttachmentPresenter(isPresented:", ".frame(width: 0, height: 0)")
    panel = between(chat, "private struct CompactAttachmentPresenter:", "// MARK: - Provider Import Bottom Sheet")
    assert "host.dismiss(animated: true)" in panel and panel.index("host.dismiss(animated: true)") < panel.index("owner?.onDismiss()")
    assert ".medium()" not in panel and ".presentationDetents([.height(height)])" in panel
    assert "MinisFittingScroll(" in panel and "action: onCancel" in panel
    slash = between(chat, "private var slashCommandMenu:", "private var mentionMenu:")
    assert "MinisFittingScroll(" in slash and ".frame(height: Self.slashPickerFixedHeight)" not in slash
    card = (IOS / "Agent/Plugins/PluginChat.swift").read_text()
    assert "MinisFittingScroll(" in card and "vm.pluginNotice = nil" in card
    events = between(card, "func emitPluginEvent(", "@MainActor\nstruct PluginChatAccessory")
    assert 'kind == "card", !result.isEmpty' in events
    feedback = (IOS / "Agent/Plugins/PluginViews.swift").read_text()
    assert "MinisFittingScroll(" in feedback and "feedback?.id == item.id" in feedback
    assert "guard item.kind == .saved" in feedback and "UIAccessibility.isVoiceOverRunning" in feedback
    assert "private enum ChatStopConfirmation: String, Identifiable" in chat
    assert ".sheet(item: $activeStopConfirmation) { confirmation in" in chat
    assert ".confirmationDialog(" not in chat
    assert "showScheduledStopConfirm" not in chat and "showStopChoice" not in chat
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
    assert editor.count(".sheet(item: $activeAlert)") == 1
    assert ".alert(item: $activeAlert)" not in editor
    assert ".interactiveDismissDisabled()" in editor and "private func confirm(_ alert:" in editor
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

    # 12/23: avoid retaining a terminal prefill on the subscribed chat value.
    links = (IOS / "Shared/DeepLinkCoordinator.swift").read_text()
    router = (IOS / "Shared/DeepLinkRouter.swift").read_text()
    assert "weak var terminalPresenter:" in links
    assert "coord.terminalPresenter?.showTerminal(prefill: prefill)" in router
    assert all(name not in chat + links + router for name in
               ("terminalInitCommand", "pendingTerminalID", "consumeTerminalRequest"))
    assert ".fullScreenCover(item: $pageEvents.terminal)" in chat
    assert "showTerminal(prefill: nil)" in chat and "initCommand: item.prefill" in chat
    events = between(chat, "class ChatPageEvents:", "struct ChatPreviewSignals:")
    assert "terminalPresenter === self" in events and "terminalPresenter = nil" in events
    assert "pageEvents.disconnect()" in chat and "observers.removeAll()" in events
    assert "self.generation == ticket" in events and "titleTask?.cancel()" in events
    assert "composerActions.handler = nil" in chat

    md = (IOS / "Views/Chat/SelectableMarkdownView.swift").read_text()
    assert "cache.totalCostLimit = 32 * 1024 * 1024" in md
    assert "cost: bytes" in md and "dropDecodedImages()" in md
    teardown = between(md, "static func dismantleUIView(_ textView: SelectableMarkdownTextView", "func updateUIView(")
    assert "cancelDeferredRender()" in teardown and "activeFade?.cancelAll()" in teardown
    update = between(md, "func updateUIView(_ textView: SelectableMarkdownTextView", "private func render(")
    assert "coordinator.openURL = openURL" in update and "bindSearch(" in update
    replay = between(md, "coordinator.deferRender {", "let oldMarkdown = coordinator.lastMarkdown")
    assert "[weak textView, weak coordinator]" in replay and "context" not in replay
    assert "replayDeferredRender = nil\n            replay()" in md
    assert "guard container.size.height < layoutExtent" in md
    logger = (IOS / "Debug/StreamingHangLogger.swift").read_text()
    assert "inventoryGeneration == ticket" in logger and "guard !sampling" in logger
    assert "markdownBytes: Int" in logger and "markdownBytes: markdown.utf8.count" in md
    print("PASS: chat presentation, single deferred frame, fade cleanup and bounded cache source contracts")
    ast.parse(Path(__file__).read_text(), filename=__file__)
    print("PASS: split bridge, timer lifecycle, async alert invalidation, single alert state and bounded main-thread math cache")
if __name__ == "__main__": main()
