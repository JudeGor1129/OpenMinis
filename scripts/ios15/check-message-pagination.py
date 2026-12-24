#!/usr/bin/env python3
"""Source contracts for UI-only transcript windowing on the iOS 15 path."""
from pathlib import Path
root = Path(__file__).resolve().parents[2]
store = (root / "src/ios/Agent/Chat/ChatStore.swift").read_text()
persist = (root / "src/ios/Agent/Chat/AIChatViewModel+Persistence.swift").read_text()
vm = (root / "src/ios/Agent/Chat/AIChatViewModel.swift").read_text()
compact = (root / "src/ios/Agent/Chat/AIChatViewModel+Compaction.swift").read_text()
view = (root / "src/ios/Agent/MessageList/CollectionViewMessageListV3.swift").read_text()
chat = (root / "src/ios/Views/Chat/AIChatView.swift").read_text()

# Model request context remains full and is never assigned from a UI page.
assert "rawMessages = await ChatStore.shared.loadMessages(sessionId: sessionId)" in persist
assert "loadedHistory.append(agentMsg)" in persist
assert "agentHistory = loadedHistory" in persist
assert "agentHistory = display" not in persist and "agentHistory = page" not in persist
assert "messages = loadedUIMessages" in persist  # full source retained in VM
assert "func restoreHistoryThen(" in vm
assert "prefetchHistoryForFirstSend" not in vm
assert "let submittedText = composerTextSnapshot ?? inputText" in vm
assert "composerTextSnapshot: submittedText" in vm
assert "inputText == composerTextSnapshot" in vm
assert "attachments.removeAll { submittedAttachmentIDs.contains($0.id) }" in vm
assert "clearAttachments()" not in vm
assert "composerTextSnapshot: submittedText" in chat
assert "composerAttachmentsSnapshot: submittedAttachments" in chat
assert "let stillPresent = submittedAttachments.filter { readyIDs.contains($0.id) }" in vm
assert "func verifiedTranscript(sessionId: String) -> VerifiedTranscript?" in store
assert "ChatStore.shared.verifiedTranscript(sessionId: sessionId)" in persist
assert "decodeTranscriptRow(statement, decoder: decoder, strict: true)" in store
assert "guard agentHistoryLoaded, !isRestoringFullHistory else {" in vm
assert "restoreAgentHistoryForModelRequest()" in persist
assert "cachedEffectiveHistoryTokenEstimate()" in compact
assert "errorMessage = \"完整会话历史仍在恢复，请稍后重试。\"" not in vm
assert vm.count("guard agentHistoryLoaded, !isRestoringFullHistory else {") >= 5
assert "guard historyReady else" in vm and "runAgentLoopCore(resumingAt:" in vm
assert compact.count("restoreHistoryThen { [weak self] in") >= 3
assert "self.compactAll()" in compact and "self.compactAndSend()" in compact
assert "self.retryFailedCompact()" in compact
assert compact.count("await ensureAgentHistoryLoaded()") >= 2
assert "func cancelPendingHistoryRestores()" in vm
assert "cancelPendingHistoryRestores()" in vm and "cancelPendingHistoryRestores()" in (root / "src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift").read_text()
assert "var isReady: Bool" in vm and "!isRestoringFullHistory" in vm.split("var isReady: Bool", 1)[1].split("// MARK: - Send Message", 1)[0]
programmatic = (root / "src/ios/Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift").read_text()
assert "session_history_restoring" in programmatic and "guard agentHistoryLoaded, !isRestoringFullHistory" in programmatic
assert "if loadGeneration == historyLoadGeneration" in persist
assert "guard self.sessionId == sessionId, loadGeneration == historyLoadGeneration else { return }" in persist
assert "func loadInitialDisplayPageIfNeeded(expectedGeneration: UInt64? = nil) async -> Bool" in persist
initial_display = persist.split("func loadInitialSessionForDisplay() async {", 1)[1].split("func ensureAgentHistoryLoaded()", 1)[0]
assert "initialDisplayLoadState = .loading" in initial_display
assert "initialDisplayLoadState = .failed" in initial_display
assert "initialDisplayLoadState = messages.isEmpty ? .loadedEmpty : .loaded" in initial_display
assert "hasCompletedInitialLoad = displayLoadCompleted" in initial_display
assert "hasCompletedInitialLoad = true" not in initial_display
assert "initialDisplayLoadState = .cancelled" in initial_display and "Task.isCancelled" in initial_display
assert "initialDisplayLoadState = .idle" not in initial_display
assert "agentHistoryLoaded = false" in initial_display
assert "if loaded {\n            displayLoadCompleted = true\n        } else if !messages.isEmpty" in initial_display
assert "if let stamp, stamp.count == 0" in initial_display
full_load = persist.split("func loadSession() async {", 1)[1].split("func recheckCanResumeFromHistory", 1)[0]
assert "hasCompletedInitialLoad = fullHistoryRestored" in full_load
assert "initialDisplayLoadState = .failed" in full_load
assert "hasCompletedInitialLoad = true" not in full_load
assert "guard loadGeneration == historyLoadGeneration else { return }" not in persist
assert "guard self.sessionId == sessionId, loadGeneration == historyLoadGeneration else { return }" in persist
assert "case loadedEmpty" in vm and "case failed" in vm
assert "initialDisplayLoadState = .idle" in vm and "if initialDisplayLoadState == .loading" in vm
assert "initialDisplayLoadState = .cancelled" in full_load and "initialDisplayLoadState = .cancelled" in vm
assert "self == .failed || self == .cancelled" in vm
clear = (root / 'src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift').read_text().split('func clearChat()', 1)[1]
assert 'initialDisplayLoadState = .loadedEmpty' in clear and 'hasCompletedInitialLoad = true' in clear
assert "guard !isRestoringFullHistory" in vm
assert "oldValue != sessionId && !isActiveDraftPromotion" in vm
assert "cancelPendingHistoryRestores()" in vm.split("func cancel()", 1)[1].split("// MARK: -", 1)[0]
assert "sessionLoadRetryButton" in chat
assert "Task { await vm.loadInitialSessionForDisplay() }" in chat
assert "vm.initialDisplayLoadState.canRetry" in chat

# All rendered items and layout lookups use the bounded display window.
assert "let displaySource = boundedDisplayMessages(from: rawMessages)" in view
assert "let messages = displaySource.contains(where: { $0.isInternalBridge })" in view
assert "let displaySource = boundedDisplayMessages(from: allMessages)" not in view
assert "private let displayWindowSize = 64" in view
assert "return Array(all[start...])" in view
assert "messageIndex.removeAll(keepingCapacity: true)" in view
assert "for (i, msg) in messages.enumerated()" in view
assert "snapshot.appendItems(newItems, toSection: .main)" in view

# Paging is demand-driven, turn-aligned, and never mutates the list under touch/decel.
assert "private func requestDisplayWindowExpansionIfNeeded()" in view
assert "!cv.isTracking, !cv.isDragging, !cv.isDecelerating" in view
assert "all[$0].isUserTurnAnchor" in view
assert "displayWindowStep = 32" in view
assert 'caller: "display-page-older"' in view
assert "visibleDisplayAnchor()" in view and "restoreDisplayAnchor(browseAnchor, in: cv)" in view
assert "attrs.frame.minY - anchor.screenY" in view
assert "scrollMode == .userBrowsing" in view
assert "vm?.setStreamingUIUpdatesSuspended(true)" in view
scrolling = view.split('func scrollViewDidScroll(_ scrollView:', 1)[1].split('func scrollViewDidScrollToTop', 1)[0]
assert 'scheduleDisplayWindowExpansion()' not in scrolling  # never apply a structural diff per finger frame
assert 'private func scheduleDisplayWindowExpansion()' in view
assert 'private func requestDisplayWindowExpansionIfNeeded()' in view

# iOS15 uses a different inverted LazyVStack route and must also stay windowed.
assert "ForEach(rows.reversed())" in chat
assert "private let displayPageSize = 64" in chat
assert "private func loadOlderDisplayPageIfNeeded(isAtOldestEdge: Bool)" in chat
assert "onOlderEdge: { atOlderEdge in loadOlderDisplayPageIfNeeded(isAtOldestEdge: atOlderEdge) }" in chat
assert "resetDisplayWindowToLatest()" in chat
assert "onInteractionChanged: { active in" not in chat
assert "vm.setStreamingUIUpdatesSuspended(active)" not in chat
assert "browseEndIndex = vm.messages.count - 1" in chat
assert "if isAtOldestEdge, !olderEdgePending" in chat
assert "scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom" in chat
assert "if legacyFollowing" in chat and "Array(vm.messages[lower..<count])" in chat
assert "previousSnapshotIds.count > displayWindowMaximum" not in view
assert "private func loadOlderDisplayPageIfNeeded(isAtOldestEdge: Bool)" in chat

# No OFFSET pagination in production UI. Existing export API remains unchanged.
assert "LIMIT ? OFFSET ?" in store
assert store.count("loadMessagePage(sessionId:") == 1
assert "tailLimit: 48" in persist
# Native pan is authoritative; no second DragGesture or stale correction.
legacy = chat.split("struct MinisLegacyTranscript:", 1)[1].split("private struct MinisLegacyTranscriptRow:", 1)[0]
probe = legacy.split("private struct MinisLegacyScrollFollow:", 1)[1]
assert "DragGesture(" not in legacy
assert 'pan.translation(in: window).y > 3' in probe
assert 'nativeAlwaysBounce || canRevealOlder' in probe
assert 'if onOlderEdge?(true) != true { pendingPageAnchor = nil }' in probe
assert probe.count('self.anchors?.userOwnsScroll == false') == 2
assert 'pageAnchors.cancelPageCorrection?()' in legacy
assert 'struct MinisLegacyTranscript: View, Equatable' in chat
assert '@ObservedObject var message: ChatMessage' in chat.split('private struct MinisLegacyTranscriptRow:', 1)[1]
assert 'lhs.messageIdentity == rhs.messageIdentity' in chat
assert 'if vm.messages.isEmpty || vm.isLoadingSession {\n                Color.clear' not in chat

print("PASS: iOS15 and UIKit message lists start with paged display windows;")
print("      complete agentHistory is preserved and older pages are turn-aligned.")
print("NOTE: source contract is not Swift type-check or UIKit runtime evidence.")
