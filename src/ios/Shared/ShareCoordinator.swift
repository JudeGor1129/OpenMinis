import Foundation
import UIKit
import SwiftUI

private let shareLog = AppLogger(category: "Share")

/// [T-share-buffer-merge] Minimal key-window toast for share-pipeline user
/// feedback. The app has no global toast infrastructure; this is deliberately
/// tiny and UIKit-level so it works regardless of which SwiftUI screen is
/// frontmost when a share is discarded.
@MainActor
enum ShareFeedbackToast {
    static func show(_ message: String, duration: TimeInterval = 3.0) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow })
            .first else { return }

        let label = UILabel()
        label.text = message
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center

        let container = UIView()
        container.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        container.layer.cornerRadius = 12
        container.alpha = 0
        container.addSubview(label)
        window.addSubview(container)

        label.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            container.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            container.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -80),
            container.widthAnchor.constraint(lessThanOrEqualTo: window.widthAnchor, constant: -48),
        ])

        UIView.animate(withDuration: 0.25) { container.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            UIView.animate(withDuration: 0.25, animations: { container.alpha = 0 }) { _ in
                container.removeFromSuperview()
            }
        }
    }
}

/// Wait only while a real incoming batch is outstanding. Never treat a failed
/// presentation as a user cancellation. A pushed chat or a dismiss animation
/// can temporarily own the presenter even after its SwiftUI flag became false.
@MainActor
final class SharePickerGate: ObservableObject {
    private var job: Task<Void, Never>?
    private(set) var appeared = false
    func shown() { appeared = true; job?.cancel(); job = nil }
    func reset() { appeared = false; job?.cancel(); job = nil }

    func request(_ binding: Binding<Bool>, ready: @escaping @MainActor () -> Bool) {
        guard job == nil, !appeared else { return }
        job = Task { @MainActor [weak self] in
            var attempts = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: attempts == 0 ? 100_000_000 : 400_000_000)
                guard !Task.isCancelled, self?.appeared == false else { return }
                guard ready() else { self?.job = nil; return }
                let locks = SessionLockStore.shared
                guard !locks.appIsLocked, !locks.showPrivacyScreen,
                      let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                        .first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil })?.keyWindow,
                      let root = window.rootViewController, root.viewIfLoaded?.window != nil,
                      root.presentedViewController == nil, root.transitionCoordinator == nil else {
                    attempts += 1
                    continue
                }
                if binding.wrappedValue {
                    // UIKit rejected a prior request before onAppear. Give the
                    // transition time to settle, then re-arm on a distinct tick.
                    if attempts >= 3 { binding.wrappedValue = false; attempts = 0 }
                } else { binding.wrappedValue = true }
                attempts += 1
            }
        }
    }
    deinit { job?.cancel() }
}

/// Singleton that bridges the Share Extension's pending content into the main app.
final class ShareCoordinator: ObservableObject {
    static let shared = ShareCoordinator()

    /// How long a buffered share remains consumable (seconds).
    /// Must be long enough for the launch session (new or last) to finish loading.
    /// [T-share-buffer-merge] Raised 30 → 300: consumption happens on
    /// AIChatView.onAppear, so the old 30s window silently dropped the share
    /// whenever the user lingered on the session list (or a slow cold start)
    /// before entering a chat. 300s matches checkForPendingShare's staleness
    /// cutoff — within that window the user's intent to inject clearly stands.
    private static let bufferTTL: TimeInterval = 300

    /// Set to true when a `minis://share` URL is received.
    @Published var hasPendingShare = false {
        didSet {
            shareLog.info("[Share] hasPendingShare changed: \(oldValue) → \(self.hasPendingShare)")
        }
    }

    /// True from the moment a raise is accepted until the flag is actually
    /// flipped 350ms later.
    ///
    /// [T-share-double-raise] `hasPendingShare` alone cannot coalesce
    /// concurrent raises: it stays false for the whole sleep, so a second call
    /// inside that window passed the guard and scheduled a SECOND flip. The URL
    /// genuinely arrives twice on every share — MinisApp.onOpenURL and
    /// AppDelegate's scene openURLContexts both route it to DeepLinkRouter —
    /// so this is the normal path, not an edge case.
    private var raiseInFlight = false

    /// Single funnel for raising `hasPendingShare`. Before flipping the
    /// flag we ask every fullScreenCover host to dismiss, then wait one
    /// dismiss-animation duration so SwiftUI has actually torn the prior
    /// cover down. Otherwise the share UI tries to surface while a stale
    /// gallery / WebApp / camera cover is still on top and the user sees
    /// nothing happen.
    @MainActor
    func raisePendingShare() {
        guard !hasPendingShare, !raiseInFlight else {
            shareLog.info("[Share] raisePendingShare: already pending (flag=\(self.hasPendingShare) inFlight=\(self.raiseInFlight)) — coalescing")
            return
        }
        raiseInFlight = true
        shareLog.info("[Share] raisePendingShare: dismissing immersive covers, then setting flag")
        NotificationCenter.default.post(name: .dismissAllImmersivePresentations, object: nil)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            self.raiseInFlight = false
            self.hasPendingShare = true
        }
    }

    // MARK: - In-memory buffer (replaces pendingInjection)

    struct PendingShareBuffer {
        let share: PendingShare
        let bufferedAt: Date
        /// [T-share-routes-to-background-session] The session this share is
        /// FOR. Set by ContentView the moment it decides where the share goes
        /// (always a freshly minted draft id today). `nil` only for a buffer
        /// stored before any routing decision — the cold-launch path, where
        /// the launch flow picks the destination.
        ///
        /// Without it, `AIChatView.onChange(bufferVersion)` injected into
        /// whatever chat happened to be mounted: on 2026-08-18 23:55:42 a
        /// second share landed in session 87B79110, a DIFFERENT conversation
        /// that was mid-agent-run in the background, because that view was
        /// simply the one on screen. The attachment appeared in a busy
        /// session's composer with no way for the user to tell why.
        var targetSessionId: String?
    }

    /// Payloads stay separately addressed so a later share cannot retarget a
    /// pending draft that belongs to an earlier user choice.
    private var pendingShareBuffers: [PendingShareBuffer] = []
    var pendingShareBuffer: PendingShareBuffer? { pendingShareBuffers.first }

    /// Incremented each time a new buffer is stored. AIChatView observes this to
    /// trigger injection when the user is already inside a session (warm start).
    @Published private(set) var bufferVersion: Int = 0

    /// Merge shares only when they have the same destination.
    func storeBuffer(_ share: PendingShare, targetSessionId: String? = nil) {
        if let index = pendingShareBuffers.firstIndex(where: { $0.targetSessionId == targetSessionId }) {
            let existing = pendingShareBuffers[index]
            var items = existing.share.items
            for item in share.items where !items.contains(where: { $0.kind == item.kind && $0.value == item.value }) {
                items.append(item)
            }
            pendingShareBuffers[index] = PendingShareBuffer(
                share: PendingShare(items: items, timestamp: share.timestamp),
                bufferedAt: Date(), targetSessionId: targetSessionId)
        } else {
            pendingShareBuffers.append(PendingShareBuffer(share: share, bufferedAt: Date(), targetSessionId: targetSessionId))
        }
        bufferVersion += 1
    }

    /// Stamp an unaddressed cold-launch buffer once its destination is known.
    func setBufferTarget(_ sessionId: String) {
        guard let index = pendingShareBuffers.firstIndex(where: { $0.targetSessionId == nil }) else { return }
        let old = pendingShareBuffers[index]
        pendingShareBuffers[index] = PendingShareBuffer(share: old.share, bufferedAt: old.bufferedAt, targetSessionId: sessionId)
    }

    func bufferTargets(_ sessionId: String?, draftId: String?) -> Bool {
        pendingShareBuffers.contains { buffer in
            guard let target = buffer.targetSessionId else { return true }
            return target == sessionId || target == draftId
        }
    }

    /// Consume only content addressed to this session or draft.
    func consumeBuffer(forSessionId sessionId: String?, draftId: String?) -> PendingShare? {
        let index = pendingShareBuffers.firstIndex { buffer in
            guard let target = buffer.targetSessionId else { return true }
            return target == sessionId || target == draftId
        }
        guard let index else { return nil }
        let buffer = pendingShareBuffers.remove(at: index)
        guard Date().timeIntervalSince(buffer.bufferedAt) < Self.bufferTTL else {
            SharedContainerStore.cleanSharedFiles(for: buffer.share)
            Task { @MainActor in ShareFeedbackToast.show(AppLocalized("Shared content expired. Please share again.")) }
            return nil
        }
        return buffer.share
    }

    /// Compatibility helper for tests and unscoped callers.
    func consumeBuffer() -> PendingShare? {
        guard let first = pendingShareBuffers.first else { return nil }
        return consumeBuffer(forSessionId: first.targetSessionId, draftId: first.targetSessionId)
    }

    /// Discard expired queue entries without deleting another share's files.
    func clearBufferIfStale() {
        let now = Date()
        let stale = pendingShareBuffers.filter { now.timeIntervalSince($0.bufferedAt) >= Self.bufferTTL }
        guard !stale.isEmpty else { return }
        pendingShareBuffers.removeAll { now.timeIntervalSince($0.bufferedAt) >= Self.bufferTTL }
        stale.forEach { SharedContainerStore.cleanSharedFiles(for: $0.share) }
    }

    // MARK: - Launch check

    /// Check for stale pending shares on app launch (e.g. if the extension wrote one but the URL didn't fire).
    func checkForPendingShare() {
        guard !hasPendingShare, !raiseInFlight else { return }
        if let pending = SharedContainerStore.loadPendingShare() {
            let age = Date().timeIntervalSince(pending.timestamp)
            shareLog.info("[Share] Found pending share: \(pending.items.count) items, age=\(String(format: "%.1f", age))s")
            if age < 300 {
                Task { @MainActor in raisePendingShare() }
            } else {
                shareLog.info("[Share] Pending share too old (\(String(format: "%.0f", age))s), discarding")
                SharedContainerStore.clearPendingShare()
                SharedContainerStore.cleanSharedFiles()
            }
        }
    }
}
