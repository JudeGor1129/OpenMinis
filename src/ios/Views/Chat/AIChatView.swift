import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

private let minisLogger = AppLogger(category: "MinisURL")

/// Wrapper that resolves an AIChatViewModel from the cache.
/// Used as @StateObject so SwiftUI creates it once per AIChatView lifetime,
/// but the underlying `vm` is the cached (possibly still-running) instance.
@MainActor
private final class CachedViewModel: ObservableObject {
    let vm: AIChatViewModel
    /// True if this ViewModel was freshly created (not found in cache).
    let isNew: Bool
    private var cancellable: AnyCancellable?
    private var legacyEntryRunGeneration: UInt?

    var legacyPinsReplyStart: Bool {
        guard let legacyEntryRunGeneration else { return false }
        return legacyEntryRunGeneration != vm.processingRunGeneration
    }

    private func observeModel() {
        cancellable = vm.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    // Only the legacy destination detaches its root observer while offscreen.
    // This leaves the cached VM, child observers and persistence untouched.
    func setLegacyViewVisible(_ visible: Bool) {
        if #available(iOS 16.0, *) { return }
        if visible {
            guard cancellable == nil else { return }
            // Open at the newest edge even if this run has not made a reply
            // row yet. Only a run started after entry can pin its reply start.
            legacyEntryRunGeneration = vm.processingRunGeneration
            observeModel()
            objectWillChange.send()
        } else {
            legacyEntryRunGeneration = nil
            cancellable?.cancel()
            cancellable = nil
        }
    }

    init(sessionId: String?) {
        if let sessionId {
            let (cached, isNew) = ViewModelCache.shared.getOrCreate(for: sessionId)
            self.vm = cached
            self.isNew = isNew
            // If the cached VM is stale (iCloud merged new MessageV2 rows
            // for this session while we were on a DIFFERENT session and
            // the foreground reload signal never reached us), trigger a
            // fresh loadSession so the bubble list matches SQLite
            // (T-inbound-message-cached-vm-stale). Cache HIT only —
            // `isNew` already loads from scratch.
            if !isNew, ViewModelCache.shared.consumeStaleFlag(sessionId: sessionId) {
                minisLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) — STALE flag consumed, scheduling reload")
                Task { @MainActor [weak vm = cached] in
                    await vm?.loadSession()
                }
            }
            minisLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) vm=\(cached.vmInstanceId) isNew=\(isNew)")
        } else {
            let draft = ViewModelCache.shared.createDraft()
            self.vm = draft
            self.isNew = true
            minisLogger.info("🔑DRAFT CachedViewModel.init DRAFT vm=\(draft.vmInstanceId)")
        }
        if #available(iOS 16.0, *) {
            observeModel()
            // A recreated NavigationStack destination can miss updates
            // posted before the new wrapper subscribed.
            if !isNew {
                DispatchQueue.main.async { [weak self] in
                    self?.objectWillChange.send()
                }
            }
        }
    }
}

/// Mutable geometry cache for the composer. Its fields intentionally are not
/// @Published: keyboard layout callbacks can arrive every display frame, and
/// publishing each sample would re-evaluate the entire chat hierarchy.
@MainActor
private final class InputBarGeometryState: ObservableObject {
    var heightDebounce: Task<Void, Never>?
    var latestInputBarFrameH: CGFloat = 0
    var inputBarGeometryTick: Int = 0
    var inputBarLastGeometryAt: CFAbsoluteTime?
    var latestInputBarAtBottom = false
    var healthProbe: Task<Void, Never>?
}

// MARK: - Color Palette (clean light theme)

enum ChatColors {
    static let background = Color(UIColor.systemBackground)
    static let secondaryBg = Color(UIColor.secondarySystemBackground)
    static let inputIconBg = Color(UIColor.secondarySystemBackground)
    static let inputIconBorder = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.35, alpha: 1) : UIColor(white: 0, alpha: 0) })
    static let inputBg = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.12, alpha: 1) : .white })
    static let inputBorder = Color(UIColor.separator)
    static let primaryText = Color(UIColor.label)
    static let secondaryText = Color(UIColor.secondaryLabel)
    static let tertiaryText = Color(UIColor.tertiaryLabel)
    static let userBubble = Color(UIColor.tertiarySystemFill)
    static let toolBg = Color(UIColor.tertiarySystemGroupedBackground)
    static let toolBorder = Color(UIColor.separator).opacity(0.5)
    static let accent = Color(UIColor.label)
    static let sendButton = Color(UIColor.label)
    static let sendButtonDisabled = Color(UIColor.quaternaryLabel)
}

// MARK: - System Resource Monitor

class SystemResourceMonitor: ObservableObject {
    @Published var cpuUsage: Double = 0     // 0-100
    @Published var memUsed: UInt64 = 0      // bytes
    @Published var memTotal: UInt64 = 0     // bytes
    private var timer: Timer?
    private var prevCPUTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    func start() {
        // ToolLiveSheet can re-evaluate onAppear and isLive repeatedly while
        // SwiftUI rebuilds its graph. Never stack another 2-second timer on
        // the same monitor; duplicate timers were a direct wakeup multiplier.
        guard timer == nil else { return }
        sampleCPU() // prime the previous ticks
        updateMemory()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            // Timer callbacks run on the main run loop. Do not enqueue a
            // second main-queue hop for every sample.
            self?.sampleCPU()
            self?.updateMemory()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        prevCPUTicks = nil
    }

    private func sampleCPU() {
        var loadInfo = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &loadInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }

        let cur = (user: loadInfo.cpu_ticks.0, system: loadInfo.cpu_ticks.1, idle: loadInfo.cpu_ticks.2, nice: loadInfo.cpu_ticks.3)
        if let prev = prevCPUTicks {
            let userD = Double(cur.user &- prev.user)
            let sysD = Double(cur.system &- prev.system)
            let idleD = Double(cur.idle &- prev.idle)
            let niceD = Double(cur.nice &- prev.nice)
            let total = userD + sysD + idleD + niceD
            if total > 0 {
                cpuUsage = ((userD + sysD + niceD) / total) * 100
            }
        }
        prevCPUTicks = cur
    }

    private func updateMemory() {
        // App memory: internal + compressed (excludes external mappings like mmap/IOKit)
        // This matches Xcode's Memory Gauge more closely than phys_footprint
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if result == KERN_SUCCESS {
            memUsed = UInt64(info.internal) + UInt64(info.compressed)
        }
        memTotal = ProcessInfo.processInfo.physicalMemory
    }

    var formattedCPU: String {
        String(format: "CPU %2.0f%%", cpuUsage)
    }

    func formattedMem(compact: Bool = false) -> String {
        let usedGB = Double(memUsed) / 1_073_741_824
        if compact {
            return String(format: "MEM %.1fG", usedGB)
        }
        let totalGB = Double(memTotal) / 1_073_741_824
        return String(format: "MEM %.1f/%.1f GB", usedGB, totalGB)
    }
}

// MARK: - Main View

private struct MinisHomeQueryKey: EnvironmentKey {
    static let defaultValue: String? = nil
}
extension EnvironmentValues {
    var minisHomeQuery: String? {
        get { self[MinisHomeQueryKey.self] }
        set { self[MinisHomeQueryKey.self] = newValue }
    }
}

/// A cover is one immutable presentation, never a Bool and a separately
/// retained prefill. A fresh menu opening cannot inherit a dismissed request.
private struct ChatTerminalItem: Identifiable {
    let id = UUID()
    let sessionID: String?
    let prefill: String?
}

/// Do not put the whole AIChatView value in a SwiftUI SubscriptionView action.
/// There is one owner per destination, not per streaming render or cached VM.
@MainActor
private final class ChatPageEvents: ObservableObject, DeepLinkCoordinator.TerminalPresenter {
    @Published var terminal: ChatTerminalItem?
    @Published var helperSheetTarget: HelperSheetTarget?
    @Published var agentCallbackDetail: AgentCallbackDetailTarget?
    @Published private(set) var titlePillSession: ChatSession?
    @Published private(set) var groupSoul = GroupSoulIdentity()
    @Published private(set) var globalSoulName = GroupSoulIdentity.nonBlank(SoulStore.cachedMetadata.name) ?? "Minis"

    private weak var model: AIChatViewModel?
    private var observers = Set<AnyCancellable>()
    private var generation: UInt64 = 0
    private var titleTask: Task<Void, Never>?
    private var refreshAgain = false

    func connect(_ vm: AIChatViewModel) {
        guard model !== vm else { return }
        disconnect()
        model = vm
        let ticket = generation
        let center = NotificationCenter.default
        func listen(_ name: Notification.Name, _ action: @escaping @MainActor (ChatPageEvents, AIChatViewModel, Notification) -> Void) {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] note in
                    guard let self, self.generation == ticket, let vm = self.model else { return }
                    action(self, vm, note)
                }
                .store(in: &observers)
        }
        listen(.openAgentCallback) { page, vm, note in
            // Both real blocks and synthetic callbacks must be
            // scoped before touching presentation state.
            if let sid = note.userInfo?["sessionId"] as? String, !sid.isEmpty,
               sid != vm.sessionId { return }
            if let block = note.userInfo?["block"] as? AssistantBlock {
                page.agentCallbackDetail = AgentCallbackDetailTarget(block: block)
                return
            }
            guard let cb = note.userInfo?["callback"] as? AgentCallback else { return }
            page.agentCallbackDetail = AgentCallbackDetailTarget(callback: cb)
        }
        listen(.openHelperSheet) { page, vm, note in
            guard let childId = note.userInfo?["childSessionId"] as? String else { return }
            if let parent = note.userInfo?["parentSessionId"] as? String, !parent.isEmpty,
               let mine = vm.sessionId, parent != mine { return }
            let title = (note.userInfo?["title"] as? String) ?? ""
            page.helperSheetTarget = HelperSheetTarget(id: childId, title: title)
        }
        listen(.sessionDidUpdate) { page, vm, note in
            guard let sid = vm.sessionId, note.object as? String == sid else { return }
            page.requestTitleRefresh()
        }
        listen(.minisGroupConfigurationDidChange) { page, _, note in
            guard let folderID = note.object as? String, page.titlePillSession?.folderId == folderID else { return }
            page.requestTitleRefresh()
        }
        listen(.soulMdChanged) { page, _, _ in page.refreshSoulName() }
        DeepLinkCoordinator.shared.terminalPresenter = self
        refreshSoulName()
        requestTitleRefresh()
    }

    func disconnect() {
        if DeepLinkCoordinator.shared.terminalPresenter === self {
            DeepLinkCoordinator.shared.terminalPresenter = nil
        }
        generation &+= 1
        model = nil
        observers.removeAll()
        titleTask?.cancel()
        titleTask = nil
        refreshAgain = false
        // A full-screen presentation itself hides the chat. Do not clear the
        // active item here: SwiftUI writes nil through the cover binding.
    }

    func showTerminal(prefill: String?) {
        guard DeepLinkCoordinator.shared.terminalPresenter === self,
              let model, terminal == nil else { return }
        terminal = ChatTerminalItem(sessionID: model.sessionId, prefill: prefill)
    }

    private func refreshSoulName() {
        let name = GroupSoulIdentity.nonBlank(SoulStore.cachedMetadata.name) ?? "Minis"
        if globalSoulName != name { globalSoulName = name }
    }

    // One read plus at most one trailing refresh, even during a burst of
    // message writes. A result from an older appearance must never publish.
    func requestTitleRefresh() {
        guard let model else { return }
        guard let sid = model.sessionId else {
            if titlePillSession != nil { titlePillSession = nil }
            if groupSoul != GroupSoulIdentity() { groupSoul = GroupSoulIdentity() }
            return
        }
        guard titleTask == nil else { refreshAgain = true; return }
        let ticket = generation
        titleTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let next = await ChatStore.shared.getSession(sid)
            guard !Task.isCancelled, let self, self.generation == ticket,
                  let current = self.model else { return }
            self.titleTask = nil
            let again = self.refreshAgain
            self.refreshAgain = false
            if sid == current.sessionId { self.applyTitle(next) }
            if again || sid != current.sessionId { self.requestTitleRefresh() }
        }
    }

    private func applyTitle(_ next: ChatSession?) {
        let identity = (next?.folderId).map { MinisGroupConfigurationStore.soulIdentity(for: $0) } ?? GroupSoulIdentity()
        if groupSoul != identity { groupSoul = identity }
        if next?.id != titlePillSession?.id
            || next?.title != titlePillSession?.title
            || next?.category != titlePillSession?.category
            || next?.folderId != titlePillSession?.folderId {
            // Direct replace — animating the toolbar title makes the
            // old "Minis" string slide before the real title swaps
            // in, which looks broken. SwiftUI's default crossfade
            // for non-animated text changes is what we want.
            titlePillSession = next
        }
    }
}

/// SwiftUI can replace a subscriber on every render. Keep these actions
/// independent of the parent value, and read visibility through a live binding.
private struct ChatPreviewSignals: ViewModifier {
    let vm: AIChatViewModel
    @Binding var visible: Bool
    @Binding var gallery: GalleryPresentation?
    @Binding var image: URL?
    @Binding var video: URL?
    @Binding var browser: URL?
    @Binding var camera: Bool
    @Binding var focus: Bool
    @Binding var terminal: ChatTerminalItem?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: MarkdownImageTapRouter.tappedNotification)
                .receive(on: DispatchQueue.main)) { note in
                guard visible else { return }
                handleMarkdownImageTap(note)
            }
            .onReceive(vm.requestComposerFocusSignal) {
                if visible { focus = true }
            }
            .modifier(DismissImmersiveCoversListener(onDismiss: dismissCovers))
    }

    // Dismiss even when the full-screen cover itself obscures the chat.
    private func dismissCovers() {
        if image != nil { image = nil }
        if gallery != nil { gallery = nil }
        if video != nil { video = nil }
        if browser != nil { browser = nil }
        if terminal != nil { terminal = nil }
        if camera { camera = false }
    }

    private func handleMarkdownImageTap(_ note: Notification) {
        guard let info = note.userInfo,
              let tappedMessageId = info[MarkdownImageTapRouter.messageIdKey] as? UUID,
              let tappedSource = info[MarkdownImageTapRouter.sourceURLKey] as? String
        else { return }

        // Collect every `![alt](src)` occurrence from every assistant
        // message's text blocks, in chronological order. Tool-call blocks
        // are skipped. Video/audio extensions are filtered out so the
        // gallery only contains still images.
        let imagePattern = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^)\s]+)\)"#)
        struct MarkdownImageRef {
            let messageId: UUID
            let source: String
            let title: String
        }
        var refs: [MarkdownImageRef] = []
        for message in vm.messages {
            guard message.role == .assistant else { continue }
            for block in message.blocks {
                guard case .text = block.kind else { continue }
                let content = block.content as NSString
                let range = NSRange(location: 0, length: content.length)
                imagePattern?.enumerateMatches(in: block.content, options: [], range: range) { match, _, _ in
                    guard let match, match.numberOfRanges >= 3 else { return }
                    let src = content.substring(with: match.range(at: 2))
                    let alt = content.substring(with: match.range(at: 1))
                    let ext = (URL(string: src)?.pathExtension ?? (src as NSString).pathExtension).lowercased()
                    if minisVideoExtensions.contains(ext) || minisAudioExtensions.contains(ext) { return }
                    let title = alt.isEmpty ? ((src as NSString).lastPathComponent) : alt
                    refs.append(MarkdownImageRef(messageId: message.id, source: src, title: title))
                }
            }
        }
        guard !refs.isEmpty else { return }

        // Prefer an exact `(messageId, source)` match so duplicate src values
        // across different messages resolve correctly. Fall back to the first
        // source match, then to 0.
        let startIndex: Int = {
            if let i = refs.firstIndex(where: { $0.messageId == tappedMessageId && $0.source == tappedSource }) {
                return i
            }
            if let i = refs.firstIndex(where: { $0.source == tappedSource }) {
                return i
            }
            return 0
        }()

        let items: [GalleryItem] = refs.enumerated().map { (index, ref) in
            // Include index + messageId + fingerprinted canonical source
            // in the id so:
            //   - duplicate sources across messages stay distinct pages in
            //     TabView's ForEach identity, and
            //   - a rewrite of the underlying file (size/mtime change)
            //     produces a new id and invalidates the cached TabView page.
            // Canonicalize here so relative-path `src` values from the
            // regex scan are resolved the same way the inline markdown
            // renderer resolves them.
            let canonical = ImageAttachment.canonicalizeMarkdownImageSource(ref.source)
            let fpKey = minisMediaCacheKey(for: canonical)
            return GalleryItem(
                id: "\(index)|\(ref.messageId)|\(fpKey)",
                title: ref.title,
                load: { await Self.loadMarkdownImage(source: canonical, fingerprintKey: fpKey) }
            )
        }
        gallery = GalleryPresentation(items: items, startIndex: startIndex)
    }

    /// Load a markdown image source (already canonicalized to minis:// or
    /// http(s)://) off the main thread. Caches in the shared
    /// `NativeMediaImageCache` using a fingerprint-derived key so
    /// in-place rewrites of local files are picked up on the next render.
    private static func loadMarkdownImage(source: String, fingerprintKey: String) async -> UIImage? {
        let cacheKey = "gallery:\(fingerprintKey)"
        if let cached = NativeMediaImageCache.shared.image(for: cacheKey) {
            return cached
        }
        guard let url = URL(string: source) else { return nil }
        let img: UIImage?
        if url.scheme == "minis" {
            guard let fileURL = resolveMinisFileURLCached(url: url),
                  let data = try? Data(contentsOf: fileURL) else { return nil }
            img = downsampleImageData(data, maxPixelSize: 2048)
        } else {
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            img = downsampleImageData(data, maxPixelSize: 2048)
        }
        if let img { NativeMediaImageCache.shared.set(img, for: cacheKey) }
        return img
    }

}

private struct ChatURLSignals: ViewModifier {
    let vm: AIChatViewModel
    let shareCoordinator: ShareCoordinator
    let pageEvents: ChatPageEvents
    @Binding var visible: Bool
    @Binding var safariURL: URL?
    @Binding var previewImageFile: URL?
    @Binding var previewVideoFile: URL?
    @Binding var previewAudioFile: URL?
    @Binding var previewMarkdownFile: URL?
    @Binding var previewTextFile: URL?
    @Binding var previewHTMLFile: URL?
    @Binding var previewDocumentFile: URL?
    let shareFile: Binding<URL?>
    let onMissingFile: (String) -> Void

    func body(content: Content) -> some View {
        // Auto-present the in-app preview when a shell tool's stdout emits
        // an OSC MinisOpenURL marker (via /usr/local/bin/minis-open).
        //
        // Dispatch by scheme:
        //  - http/https/about: in-chat WKWebView preview. ToolLiveSheet
        //    observes the same broker and takes priority for web URLs when
        //    it is on top (broker.toolSheetVisible).
        //  - minis://...: chat-resource file preview (image/markdown/html/
        //    pdf/...). Routed through handleMinisURLTap which already
        //    picks the right sheet by extension. Always dispatched here
        //    because ToolLiveSheet cannot host fullscreen file previews.
        //
        // `.dropFirst()` skips the current value that `@Published` delivers
        // to new subscribers on first attach — without it, a chat view
        // created after a previous OSC capture would re-present a stale URL.
        content.onReceive(MinisOpenURLBroker.shared.$pendingURL.dropFirst().compactMap { $0 }) { url in
            guard visible else { return }
            if MinisOpenURLBroker.isWebScheme(url.scheme) {
                // Skip when a topmost host wants to present the web preview
                // itself: ToolLiveSheet (`toolSheetVisible`) or the
                // full-screen iSH terminal (`terminalVisible`). Otherwise
                // our sheet fights their presentation and the terminal's
                // fullScreenCover gets dismissed mid-animation.
                guard !MinisOpenURLBroker.shared.toolSheetVisible,
                      !MinisOpenURLBroker.shared.terminalVisible else { return }
                safariURL = url
            } else {
                _ = handleMinisURLTap(url)
            }
            MinisOpenURLBroker.shared.consume()
        }
    }

    func handleMinisURLTap(_ url: URL) -> OpenURLAction.Result {
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            safariURL = url
            return .handled
        }
        guard url.scheme == "minis" else { return .systemAction }

        // Terminal deep link: minis://open_terminal?init_command=...
        if url.host == "open_terminal" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let initCmd = comps?.queryItems?.first(where: { $0.name == "init_command" })?.value
            pageEvents.showTerminal(prefill: initCmd)
            return .handled
        }
        // View deep links: minis://views/alarm
        if url.host == "views" && url.path == "/alarm" {
            DeepLinkCoordinator.shared.showAlarmList = true
            return .handled
        }
        // Any minis://settings/<path> goes through DeepLinkRouter so all
        // supported settings sub-paths (logs, providers, model-groups,
        // usage, skills, memory, storage, mounts, shared-folders,
        // appearance, background, about, permissions, environments,
        // rootfs, …) reach Settings instead of falling through to the
        // file-resource resolver below — which would treat e.g. `logs`
        // as a missing chat file and surface the "file not found" alert.
        if url.host == "settings" {
            DeepLinkRouter.handle(url: url, shareCoordinator: shareCoordinator)
            return .handled
        }
        // [T-minisurl-wrong-active-session] Scope to THIS chat's session: the
        // tapped link lives in this view's message list, so its owner is
        // vm.sessionId regardless of what any concurrent background session
        // did to the frontmost pointer.
        if let fileURL = resolveMinisFileURL(url: url, sessionId: vm.sessionId) {
            let ext = url.pathExtension.lowercased()
            if minisImageExtensions.contains(ext) {
                previewImageFile = fileURL
            } else if minisVideoExtensions.contains(ext) {
                previewVideoFile = fileURL
            } else if minisAudioExtensions.contains(ext) {
                previewAudioFile = fileURL
            } else if minisMarkdownExtensions.contains(ext) {
                previewMarkdownFile = fileURL
            } else if minisTextExtensions.contains(ext) {
                previewTextFile = fileURL
            } else if minisHTMLExtensions.contains(ext) {
                previewHTMLFile = fileURL
            } else if minisDocumentExtensions.contains(ext) {
                previewDocumentFile = fileURL
            } else {
                shareFile.wrappedValue = fileURL
            }
        } else {
            // File doesn't exist on disk — likely deleted, from a pruned
            // session, or iCloud sync hasn't brought it down yet. Surface
            // a dismissable alert so the tap isn't silently ignored.
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            onMissingFile(name.isEmpty ? url.absoluteString : name)
        }
        return .handled
    }
}

private struct ChatVoiceIntentSignals: ViewModifier {
    let vm: AIChatViewModel
    let sessionId: String?
    let isRemote: Bool
    @Binding var visible: Bool
    @Environment(\.scenePhase) private var phase
    private let voiceLaunch = VoiceLaunchIntent.shared

    func body(content: Content) -> some View {
        content.onReceive(voiceLaunch.$pending) { request in
            guard let request else { return }
            DispatchQueue.main.async {
                guard visible, phase == .active, !isRemote,
                      vm.sessionId == sessionId, AIChatViewModel.activeSessionId == sessionId,
                      voiceLaunch.pending?.id == request.id,
                      voiceLaunch.wantsStart(sessionId: sessionId) else { return }
                vm.voiceUsedInComposition = true
                VoiceModePreference.shared.enteredFromText = true
                VoiceModePreference.shared.isVoiceActive = true
            }
        }
    }
}

private enum ChatContextCapacityPrompt: String, Identifiable {
    case nearCapacity, full
    var id: String { rawValue }
}

/// Keeps context-capacity choices out of the root alert/action-sheet storage.
/// The sheet owns only its small prompt enum; the ViewModel remains the source
/// of truth for the pending message and cancellation restores composer state.
private struct ChatContextCapacityPresenter: ViewModifier {
    @ObservedObject var vm: AIChatViewModel
    @State private var prompt: ChatContextCapacityPrompt?
    @State private var cancelWhenDismissed = true

    func body(content: Content) -> some View {
        content
            .onAppear { synchronizePrompt() }
            .onChange(of: vm.showCompactBeforeSendPrompt) { _ in synchronizePrompt() }
            .onChange(of: vm.showContextExhaustedPrompt) { _ in synchronizePrompt() }
            .sheet(item: $prompt, onDismiss: handleDismiss) { current in
                ChatContextCapacitySheet(
                    prompt: current,
                    onCompactAndSend: {
                        finishPrompt {
                            vm.showCompactBeforeSendPrompt = false
                            vm.compactAndSend()
                        }
                    },
                    onAutoCompactAndSend: {
                        finishPrompt {
                            vm.autoCompactEnabled = true
                            vm.showCompactBeforeSendPrompt = false
                            vm.compactAndSend()
                        }
                    },
                    onNewSession: {
                        finishPrompt {
                            cancelPendingSend()
                            NotificationCenter.default.post(name: .newChatRequested, object: nil)
                        }
                    },
                    onClearChat: {
                        finishPrompt {
                            cancelPendingSend()
                            vm.clearChat()
                        }
                    },
                    onCancel: {
                        finishPrompt { cancelPendingSend() }
                    }
                )
                .interactiveDismissDisabled()
            }
    }

    private func synchronizePrompt() {
        if vm.showContextExhaustedPrompt {
            prompt = .full
        } else if vm.showCompactBeforeSendPrompt {
            prompt = .nearCapacity
        } else {
            prompt = nil
        }
    }

    private func finishPrompt(_ action: () -> Void) {
        cancelWhenDismissed = false
        action()
        prompt = nil
    }

    private func cancelPendingSend() {
        vm.showCompactBeforeSendPrompt = false
        vm.showContextExhaustedPrompt = false
        vm.cancelCompactBeforeSend()
    }

    private func handleDismiss() {
        if cancelWhenDismissed && (vm.showCompactBeforeSendPrompt || vm.showContextExhaustedPrompt) {
            cancelPendingSend()
        }
        cancelWhenDismissed = true
    }
}

private struct ChatContextCapacitySheet: View {
    let prompt: ChatContextCapacityPrompt
    let onCompactAndSend: () -> Void
    let onAutoCompactAndSend: () -> Void
    let onNewSession: () -> Void
    let onClearChat: () -> Void
    let onCancel: () -> Void

    private var isFull: Bool { prompt == .full }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AppLocalized(isFull ? "Context Full" : "Context Near Capacity"))
                .font(.title2.weight(.semibold))
            Text(AppLocalized(isFull
                ? "The conversation context has reached its limit. Start a new session or clear the chat to continue."
                : "Conversation context is nearly full. Compact the history to free up space before sending. Enabling auto-compact will do this automatically from now on."))
                .font(.body)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isFull {
                actionButton("New Session", action: onNewSession)
                actionButton("Clear Chat", destructive: true, action: onClearChat)
            } else {
                actionButton("Compact & Send", action: onCompactAndSend)
                actionButton("Compact & Enable Auto-Compact", action: onAutoCompactAndSend)
            }
            Button(AppLocalized("Cancel"), action: onCancel)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actionButton(_ title: String, destructive: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(AppLocalized(String.LocalizationValue(title)))
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .foregroundColor(destructive ? .red : .accentColor)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }
}

private enum ChatRootAlert: Identifiable {
    case forcePull, enhancedCache, taskRunning, clearChat
    case compactAbove(UUID), missingFile(String)

    var id: String {
        switch self {
        case .forcePull: return "force-pull"
        case .enhancedCache: return "enhanced-cache"
        case .taskRunning: return "task-running"
        case .clearChat: return "clear-chat"
        case .compactAbove(let id): return "compact-\(id.uuidString)"
        case .missingFile(let name): return "missing-file-\(name)"
        }
    }
}

struct AIChatView: View {
    var sessionId: String? = nil
    /// The draft ID from the parent (e.g. "__new__<UUID>") for notification correlation.
    var draftId: String? = nil
    /// If non-nil, this is a read-only view of a remote device's session.
    var remoteDeviceId: String? = nil
    /// Model group to bind when creating a new session (from long-press FAB).
    var initialGroupId: String? = nil
    @EnvironmentObject var shareCoordinator: ShareCoordinator
    @StateObject private var cached: CachedViewModel
    @ObservedObject private var sessionAccessStore = SessionSystemAccessStore.shared
    /// [T-ios-crash-objectdestroy-composer-uaf] Relay for the composer's key
    /// callbacks. See `ComposerActionChannel`.
    @State private var composerActions = ComposerActionChannel()
    @State private var showingSessionSearch = false
    @Environment(\.minisHomeQuery) private var homeQuery
    @State private var didApplyHomeQuery = false
    @StateObject private var chatSearch = ChatSearchController()
    @State private var showsChatShare = false
    @State private var chatQuotaTarget: QuotaSheetTarget?
    @State private var chatShareInitialMessageIds: Set<UUID> = []
    @State private var sessionSystemAccessTarget: SessionSystemAccessTarget?
    @State private var sessionExportURL: URL?
    @State private var sessionExportError: String?
    @State private var manualScreenAwake = false
    @State private var alwaysOnDraftKey = "draft:\(UUID().uuidString)"
    @State private var screenSaverNowForChat = false

    /// The actual ViewModel — always derived from the @StateObject to avoid
    /// the @ObservedObject re-init-on-body-recompute problem.
    /// The legacy destination resumes the root observer and republishes
    /// current state on re-entry. Modern navigation keeps its existing relay.
    private var vm: AIChatViewModel { cached.vm }

    /// Whether this view is in read-only mode (remote session).
    private var isReadOnly: Bool { remoteDeviceId != nil }

    /// Binding to vm.inputText, routed through the stable @StateObject.
    private var inputTextBinding: Binding<String> {
        Binding(
            get: { cached.vm.inputText },
            set: { cached.vm.inputText = $0 }
        )
    }

    private let legacyBackLink: MinisChatBackLink?

    init(sessionId: String? = nil, draftId: String? = nil, remoteDeviceId: String? = nil,
         initialGroupId: String? = nil, legacyBackLink: MinisChatBackLink? = nil) {
        self.legacyBackLink = legacyBackLink
        self.sessionId = sessionId
        self.draftId = draftId
        self.remoteDeviceId = remoteDeviceId
        self.initialGroupId = initialGroupId
        // [T-ios-aichatview-eager-cachedvm] Build the CachedViewModel INSIDE the
        // StateObject autoclosure so SwiftUI only constructs it the first time
        // this view's StateObject is created — NOT on every struct re-init.
        // ContentView re-evaluates its body (and thus re-inits AIChatView)
        // whenever ANYTHING it observes changes — a sync recentFetchTimer fire,
        // a scenePhase.active transition, an unrelated @Published — none of
        // which should rebuild the view model. The previous `let c =
        // CachedViewModel(...)` ran eagerly before the autoclosure, so every
        // such re-init did a ViewModelCache lookup + Combine sink + an
        // objectWillChange.send (which itself re-triggered updateUIViewController
        // / applySubViewportCompensation). The MLTRACE idle-window capture showed
        // AIChatView.init firing 8× with no user navigation, each tracking a
        // recentFetchTimer / scenePhase event. Deferring construction makes the
        // re-init a no-op when the StateObject already exists. CachedViewModel.init
        // logs its own creation (🔑DRAFT), so the redundant per-init [SessionLoad]
        // line is dropped.
        _cached = StateObject(wrappedValue: CachedViewModel(sessionId: sessionId))
        AIChatViewModel.onAppearTimestamp = CFAbsoluteTimeGetCurrent()
    }
    @StateObject private var oauth = ClaudeOAuthManager.shared
    @StateObject private var geminiOAuth = GeminiOAuthManager.shared
    // Face ID lock state moved into `SessionLockGateOverlay` (separate
    // struct) — keeping the @State / @ObservedObject here pushed the
    // body's generic-type depth past iOS 26's runtime metadata budget
    // and triggered an EXC_BAD_ACCESS stack-overflow during
    // `__swift_instantiateConcreteTypeFromMangledNameV2`.
    @StateObject private var speechManager = SpeechRecognitionManager.shared
    @ObservedObject private var mentionIndex = FileMentionIndex.shared
    @ObservedObject private var configStore = ProviderConfigStore.shared
    @ObservedObject private var fontSettings = FontSettings.shared
    @StateObject private var pageEvents = ChatPageEvents()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var inputFocused: Bool = false
    @State private var inputHasSelection: Bool = false
    @State private var inputIsScrollable: Bool = false
    /// [T-ios-composer-swipe-send-at-bottom] True when the composer's text is
    /// scrolled to its end (or is short enough not to scroll). Combined with
    /// `inputIsScrollable` to decide whether a vertical drag belongs to the
    /// text's inner scroll or to swipe-to-send. Starts `true` because an empty
    /// composer has nothing to scroll.
    @State private var inputAtScrollBottom: Bool = true
    @State private var inputBarHeight: CGFloat = 0
    @StateObject private var inputBarGeometry = InputBarGeometryState()
    /// The Siri glow is disarmed by send and re-armed only after the
    /// composer reports a settled bottom position for a short quiet window.
    @State private var siriFlowArmed = true
    @State private var siriFlowPending = false
    @State private var siriFlowArmTask: Task<Void, Never>?
    /// [T-ios-composer-swipe-send-at-bottom] True when the composer's text is
    /// [T-voice-inputbar-stale-height] False until the FIRST non-zero
    /// inputBarHeight lands. The first write (session open / initial composer
    /// layout) is applied IMMEDIATELY (leading edge) so the message list computes
    /// the correct bottom inset on its very first pass and snaps straight to the
    /// bottom — no visible "scroll, pause, scroll" from a late debounced correction
    /// (regression from pure trailing-edge debounce). Only SUBSEQUENT height
    /// changes (voice compact↔expanded transitions that sample mid-animation
    /// frames) go through the 300ms trailing debounce that fixes the stuck
    /// stale-height voice-panel-blank bug.
    @State private var didSeedInputBarHeight = false
    /// Swipe-up-to-send drag progress in 0...1. Drives the floating send-arrow
    /// hint opacity / scale and acts as the threshold check on gesture end.
    /// Only updated while the input field has non-empty text.
    @State private var sendSwipeProgress: CGFloat = 0
    /// Live finger location within the input-bar coordinate space while a
    /// swipe-up-to-send drag is in progress. Drives the floating send-arrow
    /// hint position so it visually follows the user's finger.
    @State private var sendSwipeLocation: CGPoint = .zero
    /// [T-ios-composer-swipe-send-at-bottom] Drag translation at the moment
    /// swipe-to-send took over from the composer's inner scroll, so send
    /// progress is measured from THERE rather than from the drag's origin.
    ///
    /// Without this, one continuous drag that scrolls a long value to its end
    /// would hand off to send with the whole scroll distance already banked in
    /// `value.translation.height` — instantly past the 120pt threshold, sending
    /// a message the user never asked to send. Reset to nil whenever the gesture
    /// ends or the send branch is not active, so each hand-off re-anchors.
    @State private var sendSwipeAnchor: CGFloat?
    /// Vertical drag distance (points) above which a swipe-up release fires
    /// `performSend()`. Below this, the hint animates away with no action.
    private static let kSendSwipeThreshold: CGFloat = 120
    /// Progress fraction (0...1) at which the release-to-send threshold
    /// engages: haptic tick fires, capsule is fully opaque, and lifting the
    /// finger sends. Set below 1.0 so users get earlier confirmation that
    /// they've reached the trigger zone.
    private static let kSendSwipeArmFraction: CGFloat = 0.8

    /// [T-ios-composer-swipe-send-at-bottom] Whether a vertical drag on the
    /// input bar belongs to swipe-to-send rather than the composer text's own
    /// inner scroll.
    ///
    /// Previously this was just `!inputIsScrollable`: the moment the text
    /// overflowed, swipe-to-send was disabled outright and every vertical drag
    /// went to the scroll view — even once the user had already read to the end
    /// and further dragging could not move the content. Now the scroll gets
    /// first claim only while it still has somewhere to go: the user scrolls the
    /// long text through to the bottom, and from there another upward drag
    /// arms the send, matching how a short (non-overflowing) value behaves.
    ///
    /// `inputAtScrollBottom` is trivially true when the text does not overflow,
    /// so the short-text path is unchanged by construction.
    private var swipeToSendAllowed: Bool {
        !inputIsScrollable || inputAtScrollBottom
    }

    @State private var floatingBarHeight: CGFloat = 0
    @State private var showFileBrowser = false
    // [T-browser-download-ux-v2] Downloads panel + "Show in Files" locate target.
    @State private var showDownloadsPanel = false
    @State private var locateDownloadTarget: DownloadLocateTarget?
    /// Total session count snapshot (persisted in DB) — used to decide
    /// whether to show the New-Chat onboarding directory grid. Only the
    /// "first-time, no sessions yet" case shows it; returning users with
    /// any prior chat skip the grid even when starting a new draft.
    /// Populated lazily on first appearance.
    @State private var totalSessionCount: Int? = nil
    @State private var showBrowserSheet = false
    /// In-app compiler console, opened from the "…" menu (编译器). Terminal-free.
    @State private var showBuildConsole = false
    @State private var showAttachmentMenu = false
    @State private var pendingAttachmentDestination: ChatAttachmentDestination?
    @State private var isDropTargeted = false
    @State private var showCamera = false
    @State private var showPhotoPicker = false
    @State private var showDocumentPicker = false
    private struct DraftUndo {
        let id = UUID()
        let transfer: ViewModelCache.PendingTransfer
        let initialText: String
        let mergedText: String
        let mergedIDs: [UUID]
        let deadline = Date().addingTimeInterval(5)
    }
    @State private var draftUndo: DraftUndo?
    @State private var showMoveToSheet = false
    /// One stable root alert item avoids stacking several independent SwiftUI
    /// AlertStorage trees on this frequently-updated chat view.
    @State private var activeRootAlert: ChatRootAlert?
    // [inline-voice] Inline voice input mode: the composer's text area becomes a
    // VAD waveform + live transcript when active. Backed by a shared in-memory
    // preference so the voice/text choice carries across sessions (reset on cold
    // start), like an input method's current state.
    @ObservedObject private var voiceMode = VoiceModePreference.shared
    private var voiceInputActive: Bool {
        get { voiceMode.isVoiceActive }
        nonmutating set { voiceMode.isVoiceActive = newValue }
    }
    @StateObject private var voiceVM = VoiceInputViewModel()
    /// Global read-replies state — observed so the voice-mode "Read replies" toggle
    /// reflects enabled/muted in lockstep with the global voice-output capsule.
    @ObservedObject private var voiceOutput = VoiceOutputState.shared
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    /// [T-codex-fast-mode] Codex Fast Mode toggle ("..." menu, OpenAI OAuth
    /// only). Same key OpenAIProvider reads at request-build time; @AppStorage
    /// so the toolbar (menu checkmark + nav bolt badge) re-renders on flip.
    @AppStorage(OpenAIProvider.fastModeDefaultsKey) private var codexFastModeEnabled: Bool = false
    // Observe the in-app language so the view's body re-runs the moment
    // the user switches it. Without this, parts of the chat surface that
    // hold UIKit-bridged strings (PastableTextView placeholder, etc.)
    // keep their captured-at-makeUIView text until the next unrelated
    // state change forces a re-evaluate. The body re-eval propagates the
    // new `String(localized:)` result through to `updateUIView`, which
    // already syncs the placeholder UILabel via its viewWithTag(999) path.
    @AppStorage("appLanguage") private var observedAppLanguage: String = ""
    @State private var isForcePulling = false
    @State private var forcePullToast: String?
    /// True while unsent share-extension content is in the input bar.
    @State private var hasInjectedShareContent = false
    @State private var showModelPicker = false
    @State private var showThinkingLevelSheet = false
    @State private var showSessionSkills = false
    @State private var scheduledChat: MinisScheduleTarget?
    @State private var showSessionMCPs = false
    @State private var showSessionMemory = false
    @State private var showTokenUsage = false
    // [T-ios-json-open-provider-import-prompt] A shared/opened JSON file that
    // looks like a Provider export (providerType + credentialType + models)
    // prompts the user to choose: import as a provider, or add as a chat
    // attachment. Captured here while the confirmationDialog is up — the JSON
    // string for import + a temp-copied file URL for the attachment path
    // (the original shared file is cleaned up right after ingestion).
    @State private var pendingProviderImport: PendingProviderImport?
    @State private var providerImportResult: String?
    @State private var screenshotPreview: ChatScreenshotPreview?
    @State private var attachmentGridHeight: CGFloat = 0
    @State private var transcriptHeight: CGFloat = 0
    /// Tracks how much of recognizedText has already been appended to inputText.
    @State private var lastRecognizedLength: Int = 0
    /// Intent-based auto-scroll: stays true until the user actively scrolls up
    @State private var topSafeAreaInset: CGFloat = 59
    /// iOS 15 only: actual navigation-bar height used to let the legacy
    /// transcript render behind the page-scoped blur without changing the
    /// shared NavigationView or the composer bottom geometry.
    @State private var legacyNavigationBarHeight: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var hSizeClass

    /// [T-ios-de-voice-toolbar] Measured width of the composer's bottom row,
    /// used to decide whether the read-aloud toggle can afford its text label.
    /// 0 until the first geometry callback; `showReadAloudLabel` treats that
    /// as "assume there is room", so the label is never missing on the first
    /// frame of the common (wide) case.
    @State private var inputBottomRowWidth: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase

    // MARK: - [T-ipad-composer-resize] Draggable composer height (iPad only)

    /// Persisted composer height as a FRACTION of screen height (e.g. 0.5).
    /// 0 = never resized, so the composer keeps its natural content-driven
    /// height. Stored as a fraction rather than points so the preference
    /// survives rotation, Split View resizes and a move to another iPad.
    @AppStorage("chat.composer.heightFraction") private var composerHeightFraction: Double = 0
    /// Live delta while a drag is in flight, in POINTS. Kept separate from the
    /// persisted fraction so an in-progress drag never writes to defaults and a
    /// cancelled gesture leaves no trace.
    @State private var composerDragOffset: CGFloat = 0

    /// The drag handle is iPad-only: on iPhone the composer is already close to
    /// the keyboard and a 50%-height composer would leave no readable
    /// transcript, so the affordance is not offered there.
    private var composerResizeEnabled: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// Upper bound for the composer: half the screen. Beyond this the chat
    /// transcript stops being usable, which is the point of the feature's cap.
    private var composerMaxHeight: CGFloat { UIScreen.main.bounds.height * 0.5 }

    /// The resolved text-view height, or nil to let the composer size itself.
    ///
    /// nil is the untouched default — the composer grows with its content up to
    /// the built-in ~120pt cap, exactly as before this feature. Once the user
    /// drags, the stored fraction becomes a FLOOR that the text view is pinned
    /// to, clamped to [default, 50% of screen].
    private var composerTextHeight: CGFloat? {
        guard composerResizeEnabled else { return nil }
        let base = composerHeightFraction > 0
            ? UIScreen.main.bounds.height * composerHeightFraction
            : 0
        // A drag in flight applies even before anything is persisted, so the
        // very first drag has something to move away from.
        guard base > 0 || composerDragOffset != 0 else { return nil }
        let start = base > 0 ? base : Self.composerDefaultHeight
        return min(max(start + composerDragOffset, Self.composerDefaultHeight), composerMaxHeight)
    }

    /// The composer's natural cap when it has never been resized. Also the
    /// LOWER bound for a drag, per the requirement that the default height is
    /// the minimum.
    static var composerDefaultHeight: CGFloat { PastableUITextView.defaultMaxHeight }
    /// Face ID lock state — observed so the navbar title can blur in
    /// lockstep with the chat-body SessionLockGateOverlay (both read
    /// `lockStore.isVisuallyLocked(sid)` rather than recomputing the
    /// 4-guard expression independently).
    @ObservedObject private var lockStore = SessionLockStore.shared
    /// Opacity for the fallback capsule highlight (animated 3× pulse on model switch).
    @State private var fallbackPulseOpacity: Double = 0

    /// Snapshot of the current session's title + category, refreshed when the
    /// session updates (e.g. auto-generated title arrives). Nil until first load.
    private var titlePillSession: ChatSession? { pageEvents.titlePillSession }
    /// Session being edited via the title-pill tap. Drives the SessionEditSheet.
    @State private var titlePillEditSession: ChatSession?
    private var globalSoulName: String { pageEvents.globalSoulName }

    private var activeGroupSoul: GroupSoulIdentity {
        guard let sid = vm.sessionId, sid == titlePillSession?.id else { return GroupSoulIdentity() }
        return pageEvents.groupSoul
    }

    /// Keep generated/renamed chat titles as-is; this is the assistant's identity.
    private var soulName: String { activeGroupSoul.name ?? globalSoulName }

    /// True when any sheet or fullScreenCover is presented (suppress auto-focus to avoid keyboard bugs).
    private var hasOverlayPresented: Bool {
        showFileBrowser || showBrowserSheet || pageEvents.terminal != nil || showCamera || showAttachmentMenu
            || showPhotoPicker || showDocumentPicker || showModelPicker
    }

    /// Tracks whether this ChatView is the currently visible screen.
    /// Set to false in onDisappear (e.g. when another page is pushed),
    /// used to suppress auto-focus so the keyboard doesn't pop up behind other pages.
    @State private var isChatViewVisible: Bool = false


    // minis:// link preview sheet state — hoisted from MinisOpenURLHandler so
    // sheet presentation originates from a stable window-hierarchy root and
    // plays its slide-up transition correctly. See MinisOpenURLHandler for rationale.
    @State private var previewImageFile: URL?
    @State private var imageGallery: GalleryPresentation?
    @State private var previewVideoFile: URL?
    @State private var previewAudioFile: URL?
    @State private var previewTextFile: URL?
    @State private var previewMarkdownFile: URL?
    @State private var previewHTMLFile: URL?
    @State private var previewDocumentFile: URL?
    @State private var shareFile: URL?
    @State private var safariURL: URL?
    @State private var fullBrowserURL: URL?
    @State private var fullBrowserIsLocal = false
    /// Filename to show in the "file missing" alert. Set by `handleMinisURLTap`
    /// when `resolveMinisFileURL` returns nil for a tapped `minis://` link
    /// (file was deleted, the session was pruned, or iCloud hasn't synced yet).

    private func sessionRoleText(_ role: ChatMessageRole) -> String {
        switch role {
        case .user: return "user"
        case .assistant: return "assistant"
        case .compactDivider: return "context_compaction"
        case .systemInfo: return "system_info"
        }
    }

    private var sessionSearchRows: [MinisSessionSearchRow] {
        return vm.messages.map {
            MinisSessionSearchRow(id: String(describing: $0.id), role: sessionRoleText($0.role), text: $0.content)
        }
    }

    private var activeAlwaysOnKey: String {
        vm.sessionId ?? draftId ?? sessionId ?? alwaysOnDraftKey
    }

    private func syncAlwaysOnMenuState() {
        let controller = AlwaysOnController.shared
        manualScreenAwake = controller.effective(for: activeAlwaysOnKey)
        screenSaverNowForChat = controller.visibleScreenSaverNow
    }

    private func toggleKeepScreenAwakeForChat() {
        let controller = AlwaysOnController.shared
        let enabled = !controller.effective(for: activeAlwaysOnKey)
        controller.setSessionOverride(enabled, for: activeAlwaysOnKey)
        manualScreenAwake = controller.effective(for: activeAlwaysOnKey)
        screenSaverNowForChat = controller.visibleScreenSaverNow
    }

    private func toggleScreenSaverForChat() {
        let controller = AlwaysOnController.shared
        let enabled = !controller.isScreenSaverEnabled(for: activeAlwaysOnKey)
        controller.setScreenSaverNow(enabled, for: activeAlwaysOnKey)
        screenSaverNowForChat = enabled
        manualScreenAwake = controller.effective(for: activeAlwaysOnKey)
    }

    private var sessionActionsMenu: some View {
        MinisSessionActionsMenu(
            keepAwake: manualScreenAwake,
            screenSaverNow: screenSaverNowForChat,
            onShare: { showsChatShare = true },
            onSearch: beginSessionSearch,
            onToggleAwake: toggleKeepScreenAwakeForChat,
            onToggleScreenSaver: toggleScreenSaverForChat
        )
    }

    private func applyHomeQueryIfLoaded() {
        guard !didApplyHomeQuery, let homeQuery, !homeQuery.isEmpty,
              let sessionId, vm.sessionId == sessionId, !vm.isLoadingSession,
              !vm.messages.isEmpty, !SessionLockStore.shared.isLocked(sessionId) else { return }
        didApplyHomeQuery = true
        chatSearch.bind(to: vm)
        chatSearch.activate(prefill: homeQuery)
    }

    private func beginSessionSearch() {
        chatSearch.bind(to: vm)
        chatSearch.activate()
    }

    private func exportSessionMarkdown() {
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("MinisExports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("Conversation-\(UUID().uuidString).md")
            let sections: [String] = vm.messages.map { message in
                "## \(sessionRoleText(message.role))\n\n\(message.content)"
            }
            try sections.joined(separator: "\n\n---\n\n").write(to: url, atomically: true, encoding: .utf8)
            sessionExportURL = url
        } catch {
            sessionExportError = error.localizedDescription
        }
    }

    var body: some View {
        ZStack {
            // Messages — floating tool preview overlaid at bottom
            messagesArea
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let failed = vm.failedCompact, failed.session == vm.sessionId,
                       !vm.isCompacting, !vm.isProcessing, !isReadOnly {
                        HStack {
                            Button(AppLocalized("Retry compaction")) { vm.retryFailedCompact() }
                            Spacer()
                            Button { vm.failedCompact = nil } label: { Image(systemName: "xmark.circle") }
                                .accessibilityLabel(AppLocalized("Dismiss"))
                        }.padding(.horizontal).frame(minHeight: 44)
                    }
                    if chatSearch.isActive { ChatSearchControls(search: chatSearch) }
                    // Error banner
                    if let error = vm.errorMessage {
                        errorBanner(error)
                    }
                    // Transient notice (e.g. request-level image budget
                    // elision). Auto-dismisses after ~4s.
                    if let notice = vm.transientNotice {
                        Text(notice)
                            .font(.system(size: 12))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.75))
                            .onAppear {
                                let captured = notice
                                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                    if vm.transientNotice == captured {
                                        vm.transientNotice = nil
                                    }
                                }
                            }
                    }
                }
                .overlay(alignment: .bottom) {
                    // Tool preview + input bar stacked at the bottom.
                    // Both overlay on top of the message list for immersive scrolling.
                    //
                    // The slash / mention popup is attached to THIS stack as
                    // a `.overlay(alignment: .bottom)` on a placeholder
                    // sitting just above the input bar — that way SwiftUI's
                    // own layout pins the popup's bottom edge to the input
                    // bar's top edge directly, with no `inputBarHeight`
                    // @State round-trip and no screen-bottom math. The
                    // popup follows the input bar automatically when
                    // attachments / waveform expand it, when the keyboard
                    // animates, or when safe-area insets change.
                    //
                    // Popup uses the EXACT same constraint toolbar uses
                    // with inputBar: bottom edge of popup = top edge of
                    // inputBar, with the SAME gap (i.e. whatever VStack
                    // spacing produces between toolbar and inputBar —
                    // which is 0 here, the visual gap toolbar exhibits
                    // comes from its own internal padding).
                    //
                    // To achieve this without re-implementing layout
                    // math: popup is an `.overlay(alignment: .top)` on
                    // the inputBar with `alignmentGuide(.top){$0[.bottom]}`
                    // — this anchors popup's BOTTOM to inputBar's TOP.
                    // The popup card carries its OWN bottom padding
                    // equal to what the toolbar's own internal bottom
                    // spacing produces, so the visual gap is identical
                    // whether toolbar is visible or not. Popup ALWAYS
                    // sits flush with inputBar top, covering the toolbar
                    // when it's also there.
                    // Wrap input stack in a ZStack so the popup can have a
                    // sibling-level frame (full ZStack size) with proper hit
                    // testing — `.overlay(alignment: .top)` on inputBar was
                    // failing to receive touches for the popup card because
                    // SwiftUI doesn't hit-test overlay content drawn outside
                    // the host's own frame.
                    //
                    // Layout structure (z-order bottom→top inside ZStack):
                    //   1. VStack { toolbar; inputBar } — anchored .bottom
                    //   2. Popup with alignmentGuide pinning its BOTTOM
                    //      edge to inputBar's TOP edge — also anchored
                    //      .bottom, but `alignmentGuide(.bottom) { d in
                    //      d[.bottom] + inputBarHeight }` would require
                    //      reading inputBar height again. Instead we use
                    //      `.padding(.bottom, inputBarHeight)` so the
                    //      popup's bottom edge sits exactly at inputBar's
                    //      top edge. inputBarHeight here is just the input
                    //      bar (NOT including toolbar) so popup covers
                    //      toolbar when both visible.
                    ZStack(alignment: .bottom) {
                        // Tap-outside catcher placed UNDER the popup (declared
                        // first → lower z-order). When the popup is visible,
                        // the catcher fills the ZStack and absorbs taps that
                        // land outside the popup card. Taps on the popup
                        // itself naturally fall through to the popup view
                        // because it sits on top in z-order.
                        if vm.showSlashMenu || vm.showMentionMenu {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if vm.showSlashMenu { vm.dismissSlashMenu() }
                                    else if vm.showMentionMenu { vm.dismissMentionMenu() }
                                }
                        }
                        VStack(spacing: 0) {
                            PluginChatAccessory(vm: vm)
                            floatingToolPreview
                                .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.25) : UIColor(white: 0, alpha: 0) }), radius: 6, x: 0, y: 4)
                            #if DEBUG
                            if isReadOnly {
                                forkBanner
                            } else {
                                inputBar
                            }
                            #else
                            inputBar
                            #endif
                        }
                        // Register the composer (tool preview + input bar) as a
                        // region the global speech capsule must not cover.
                        .capsuleProtectedFrame("inputBar")
                        // [T-p1-delegate-task] Hosted on the stable VStack, not on
                        // the capsule itself: the capsule unmounts the moment the
                        // helper finishes, which would yank an open sheet away.
                        // [T-agent-transcript-halfsheet] Same resizable sheet as
                        // the tool-sheet route, so the transcript looks and
                        // behaves the same whichever way it was opened. This
                        // route now serves only openers that have no tool sheet
                        // of their own (notification tap, intent, debug RPC);
                        // opening from a tool sheet stacks on that sheet instead.
                        .sheet(item: $pageEvents.helperSheetTarget) { target in
                            HelperTranscriptPage(target: target)
                                .helperTranscriptSheetStyle()
                        }
                        .sheet(item: $pageEvents.agentCallbackDetail) { target in
                            // [T-agent-result-display] Same frame as any other
                            // tool result (nav bar + bottom status bar), with
                            // HelperDetailCard as the body.
                            ToolLiveSheet(toolBlocks: [target.block], initialIdx: 0, browserPool: nil)
                                .environmentObject(vm)
                                .environment(\.chatSessionId, vm.sessionId)
                        }
                        inputPopupOverlay
                            .padding(.bottom, inputBarHeight)
                    }
                }
                // Collapse the expanded speech player on a tap anywhere in the chat
                // area. Attached as a SIMULTANEOUS TapGesture directly on the content
                // (no full-screen hit-test overlay, which blocked scrolling) so a tap
                // collapses the player while scroll/drag still work normally. The tap
                // only acts when the player is expanded; otherwise it's a no-op.
                .simultaneousGesture(
                    TapGesture().onEnded {
                        if vm.speakEnabled && vm.speechPlayerExpanded {
                            withAnimation(MinisMotion.feedback) {
                                vm.speechPlayerExpanded = false
                            }
                        }
                    }
                )
                .overlay(alignment: .bottomTrailing) {
                    floatingSpeechButton
                }
                .overlay {
                    // A first paint has a distinct retryable failure state; do
                    // not leave the entry spinner up after a bounded DB page fails.
                    ZStack {
                        let enteringUnloaded = sessionId != nil
                            && vm.messages.isEmpty
                            && (vm.initialDisplayLoadState == .idle || vm.initialDisplayLoadState == .loading)
                        if vm.initialDisplayLoadState.canRetry && sessionId != nil && vm.messages.isEmpty {
                            VStack(spacing: 12) {
                                Text("无法加载会话内容")
                                    .font(.headline)
                                Text("请重试加载后再继续。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Button {
                                    Task { await vm.loadInitialSessionForDisplay() }
                                } label: {
                                    Label("重试", systemImage: "arrow.clockwise")
                                }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("sessionLoadRetryButton")
                            }
                            .padding(20)
                            .background(.ultraThinMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .accessibilityIdentifier("sessionLoadFailureCard")
                            .transition(.opacity)
                        } else if (vm.isLoadingSession || enteringUnloaded) && vm.messages.isEmpty {
                            // Entering: nothing rendered yet — show the dots.
                            // In-place reloads with content stay visible and interactive.
                            SessionLoadingCard()
                                .transition(.opacity)
                                .accessibilityIdentifier("sessionLoadingCard")
                        }
                    }
                    .animation(MinisMotion.feedback, value: vm.messages.isEmpty)
                    .animation(MinisMotion.feedback, value: vm.initialDisplayLoadState)
                    .allowsHitTesting(vm.initialDisplayLoadState.canRetry && vm.messages.isEmpty)
                }
                .overlay {
                    SessionLockGateOverlay(sessionId: vm.sessionId)
                }
                .onChange(of: vm.messages.isEmpty) { empty in
                    if !empty { applyHomeQueryIfLoaded() }
                }
                .onChange(of: vm.isLoadingSession) { newValue in
                    if !newValue { applyHomeQueryIfLoaded() }
                    // [SpinnerTrace] Every transition of the
                    // session-loading overlay logged, so we can confirm
                    // whether a center-spinner report corresponds to
                    // this overlay or some other ProgressView in the
                    // chat.
                    minisLogger.warning("[SpinnerTrace] isLoadingSession → \(newValue) sid=\(vm.sessionId?.prefix(8) ?? "nil") msgs=\(vm.messages.count)")
                }

            // Full-screen kernel boot overlay
            kernelBootOverlay
        }
        .background(ChatColors.background)
        .onDrop(of: [.image, .movie, .fileURL, .data], isTargeted: $isDropTargeted) { providers in
            handleDropProviders(providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .background(Color.accentColor.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 16)))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.chatSessionId, vm.sessionId)
        .modifier(NavBarStyleModifier(topSafeAreaInset: $topSafeAreaInset,
                                       legacyNavigationBarHeight: $legacyNavigationBarHeight,
                                       frosted: true))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(horizontalSizeClass == .compact)
        // [T-ios-navbar-toolbar-host] The ENTIRE toolbar now lives inside an
        // equatable-gated host child. Root cause of the mid-streaming "..."
        // menu refresh (4th attempt, this one from instrumentation): with
        // .toolbar attached on this (per-token re-evaluated) chain, the
        // ToolbarContent builder itself re-ran on EVERY streaming tick
        // (NavbarEval toolbarPass=34/stream) and handed the bridge a brand-new
        // ToolbarContent value each time — which it re-pushed to the
        // UINavigationItem, refreshing the OPEN UIMenu, even while both inner
        // Equatable gates provably held (titleEval=3, menuEval=2). Hosting the
        // toolbar in a child whose body is gated on the displayed inputs means
        // the builder simply never re-runs during a stream: no new
        // ToolbarContent, nothing to re-push, and the native SwiftUI Menu
        // (with the system's round Liquid-Glass chrome) can stay.
        // .equatable() is MANDATORY here, not an optimization hint: device
        // instrumentation (2026-07-17 23:53, == FALSE count 0 while
        // hostEval == toolbarPass) proved SwiftUI does NOT consult a plain
        // Equatable conformance for this generic closure-holding view in the
        // .background position — the gate silently never engaged. EquatableView
        // wrapping is the only guaranteed path to ==.
        .background(
            ChatToolbarHost(key: chatToolbarKey, title: {
                chatNavPrincipalContent
            }, leading: {
                if horizontalSizeClass == .compact {
                    Button {
                        if let legacyBackLink { legacyBackLink.close() }
                        else { dismiss() } // NavigationStack owns modern destinations.
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.system(size: 17, weight: .semibold))
                            .modifier(MinisToolbarCircleSurface(edge: .leading))
                    }
                    .accessibilityLabel(AppLocalized("Back"))
                }
            }, trailing: {
                trailingMenu
            })
            .equatable()
        )
        .modifier(MinisSessionPresentationModifier(
            showingSearch: $showingSessionSearch,
            exportURL: $sessionExportURL,
            exportError: $sessionExportError,
            rows: sessionSearchRows
        ))
        .sheet(item: $sessionSystemAccessTarget) { target in
            SessionSystemAccessSheet(sessionID: target.id, sessionTitle: target.title)
                .minisResizableSheet()
                .minisSheetGrabberHidden(false)
        }
        .sheet(item: $titlePillEditSession) { session in
            SessionEditSheet(session: session) { newTitle, newCategory in
                Task {
                    await ChatStore.shared.updateSessionTitle(session.id, title: newTitle, category: newCategory)
                    refreshTitlePillSession()
                }
                titlePillEditSession = nil
            }
        }
        .alert(item: $activeRootAlert) { alert in
            switch alert {
            case .forcePull:
                return Alert(title: Text(AppLocalized("Force Pull Messages")),
                    message: Text(AppLocalized("This will delete all local messages for this chat and re-download them from iCloud. Local changes that haven't synced yet will be lost. Continue?")),
                    primaryButton: .destructive(Text(AppLocalized("Pull from iCloud"))) { runForcePull() },
                    secondaryButton: .cancel(Text(AppLocalized("Cancel"))))
            case .enhancedCache:
                return Alert(title: Text("Enhanced Cache"),
                    message: Text("Enhanced cache extends the cache TTL from 5 minutes to 1 hour. Cache writes cost more (2x vs 1.25x base price), but cache reads remain cheap (0.1x). Recommended for long coding sessions where request gaps may exceed 5 minutes."),
                    primaryButton: .default(Text("Enable")) {
                        UserDefaults.standard.set(true, forKey: "enhancedCacheConfirmed")
                        cached.vm.enhancedCacheEnabled = true
                    }, secondaryButton: .cancel(Text("Cancel")))
            case .taskRunning:
                return Alert(title: Text(AppLocalized("Task Running")),
                    message: Text(AppLocalized("A task is running in this chat. Starting a new chat will stop it.")),
                    primaryButton: .destructive(Text(AppLocalized("Stop & New Chat"))) {
                        vm.cancel()
                        NotificationCenter.default.post(name: .newChatRequested, object: nil)
                    }, secondaryButton: .cancel(Text(AppLocalized("Cancel"))))
            case .clearChat:
                return Alert(title: Text(AppLocalized("Clear Chat")),
                    message: Text(AppLocalized("All messages in this session will be permanently deleted.")),
                    primaryButton: .destructive(Text(AppLocalized("Clear"))) { vm.clearChat() },
                    secondaryButton: .cancel(Text(AppLocalized("Cancel"))))
            case .compactAbove(let id):
                return Alert(title: Text(AppLocalized("Compact Above")),
                    message: Text(AppLocalized("Messages above this point will be compacted into a summary. This cannot be undone.")),
                    primaryButton: .destructive(Text(AppLocalized("Compact"))) {
                        vm.startCompactTask(origin: .longPress) { await vm.compactBefore(id) }
                    }, secondaryButton: .cancel(Text(AppLocalized("Cancel"))))
            case .missingFile(let name):
                return Alert(title: Text(AppLocalized("File Not Found")),
                    message: Text(AppLocalized("\(name) is unavailable. It may have been deleted or not yet synced from iCloud.")),
                    dismissButton: .cancel(Text(AppLocalized("OK"))))
            }
        }
        .modifier(ChatContextCapacityPresenter(vm: vm))
        .offloadPermissionDialog()
        .environment(\.openMinisURL, OpenMinisURLAction { url in
            handleMinisURLTap(url)
        })
        .environment(\.openImageGallery, OpenImageGalleryAction { presentation in
            imageGallery = presentation
        })
        .fullScreenCover(item: $previewImageFile) { fileURL in
            MinisImageFilePreviewView(fileURL: fileURL)
                .environment(\.previewAddToInput, { vm.addFileAttachment(from: fileURL) })
        }
        .fullScreenCover(item: $imageGallery) { presentation in
            MessageImageGallery(items: presentation.items, startIndex: presentation.startIndex)
        }
        .modifier(ChatPreviewSignals(
            vm: vm, visible: $isChatViewVisible, gallery: $imageGallery,
            image: $previewImageFile, video: $previewVideoFile, browser: $fullBrowserURL,
            camera: $showCamera, focus: $inputFocused, terminal: $pageEvents.terminal
        ))
        .modifier(ChatInputAppendListener(vm: vm, inputFocused: $inputFocused))
        .modifier(RerunFromToolBlockListener(vm: vm))
        .fullScreenCover(item: $previewVideoFile) { fileURL in
            MinisVideoFullscreenPlayer(fileURL: fileURL)
                .environment(\.previewAddToInput, { vm.addFileAttachment(from: fileURL) })
        }
        .sheet(item: $previewAudioFile) { fileURL in
            MinisAudioPreviewView(fileURL: fileURL)
                .environment(\.previewAddToInput, { vm.addFileAttachment(from: fileURL) })
                .minisChatSheetSize(.large)
                .minisSheetGrabberHidden(true)
        }
        .sheet(item: $previewTextFile) { fileURL in
            MinisTextPreviewView(fileURL: fileURL)
                .environment(\.previewAddToInput, { vm.addFileAttachment(from: fileURL) })
        }
        .sheet(item: $previewMarkdownFile) { fileURL in
            MinisMarkdownPreviewView(fileURL: fileURL)
                .environment(\.previewAddToInput, { vm.addFileAttachment(from: fileURL) })
        }
        // [T-ios-office-preview-toolbar] Present documents (pdf/docx/xlsx/…)
        // with SwiftUI's native QuickLook presentation instead of embedding a
        // bare QLPreviewController in a .sheet. Inside a sheet QL is a child
        // of the hosting controller, not "the presented controller", so it
        // installs none of its system chrome — users got a page indicator and
        // no Share/Done at all. .quickLookPreview presents the controller
        // itself full-screen, which brings the standard toolbar (Done, share
        // sheet, markup where supported) exactly as in Files.app.
        .quickLookPreview($previewDocumentFile)
        .sheet(item: $shareFile) { fileURL in
            MinisShareSheet(url: fileURL)
        }
        .sheet(item: $safariURL) { url in
            MinisLinkPreviewView(url: url, browserPool: vm.browserTabPool, onExpand: { _ in
                fullBrowserIsLocal = false
                let targetURL = url
                safariURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        .sheet(item: $previewHTMLFile) { fileURL in
            MinisHTMLPreviewView(fileURL: fileURL, onExpand: { _ in
                fullBrowserIsLocal = true
                let targetURL = fileURL
                previewHTMLFile = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
            .environment(\.previewAddToInput, { vm.addFileAttachment(from: fileURL) })
        }
        .fullScreenCover(item: $fullBrowserURL) { url in
            let wasLocal = fullBrowserIsLocal
            MinisSafariView(url: url, localFile: wasLocal, onCollapse: {
                fullBrowserURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if wasLocal {
                        previewHTMLFile = url
                    } else {
                        safariURL = url
                    }
                }
            })
        }
        .sheet(isPresented: $showFileBrowser) {
            MinisNavigationContainer {
                let base = RootfsManager.shared.dataPath
                let workspace = (vm.sessionId != nil || vm.initialGroupId != nil)
                    ? vm.sessionWorkspaceDirectory : nil
                FileBrowserView(rootPath: workspace ?? base,
                                initialPath: workspace ?? base.appendingPathComponent("var/minis"),
                                rootLabel: workspace == nil ? "/" : "/var/minis/workspace")
            }
        }
        .sheet(isPresented: $showBrowserSheet) {
            BrowserSheetView(pool: vm.browserTabPool, isAgentBusy: vm.browserTabPool.isAgentBrowsing, onTakeover: {
                vm.browserTakeoverActive = true
            })
        }
        .sheet(isPresented: $showModelPicker) {
            MinisNavigationContainer {
                SessionModelPicker(sessionId: vm.sessionId) {
                    await vm.ensureSessionReturningId()
                }
            }
            .minisChatSheetSize(.large)
        }
        .sheet(item: $chatQuotaTarget) { target in
            QuotaDetailSheet(instanceId: target.id)
        }
        .sheet(isPresented: $showsChatShare) {
            ChatShareSelectionView(vm: vm, title: "聊天记录", initialMessageIds: chatShareInitialMessageIds)
                .environmentObject(vm)
        }
        .sheet(isPresented: $showTokenUsage) {
            TokenUsageSheet(vm: cached.vm)
                .minisChatSheetSize(.tokenUsage)
        }
        .sheet(item: $screenshotPreview) { preview in
            ChatScreenshotPreviewSheet(image: preview.image)
        }
        .sheet(item: $scheduledChat) { target in
            NavigationView { MinisScheduleForm(sessionID: target.id) }
                .navigationViewStyle(.stack)
        }
        .sheet(isPresented: $showSessionSkills) {
            // Pass the real id (nil for a draft) plus an ensure-session closure
            // so a pre-first-message toggle binds its override to the session
            // the chat will actually persist under, instead of the "" phantom
            // key (T-ios-session-skill-override-init-timing).
            SessionSkillsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId()
            }
        }
        .sheet(isPresented: $showSessionMCPs) {
            SessionMCPsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId()
            }
        }
        .sheet(isPresented: $showSessionMemory) {
            SessionMemoryView(vm: cached.vm)
        }
        .sheet(isPresented: $showMoveToSheet) {
            // [T-ios-moveto-seed] Seed the picker with the last list the
            // sidebar loaded. Read synchronously here because ViewModelCache is
            // @MainActor and so is this body — no actor hop, no await, so the
            // sheet has rows to draw on its very first frame. Its `.task` still
            // runs and replaces them with the authoritative query.
            MoveToSessionSheet(currentSessionId: vm.sessionId,
                               initialSessions: ViewModelCache.recentSessionsSeed) { targetId in
                // [T-ios-moveto-transfer-race] Stash bound to the target, so
                // only that session can consume it.
                guard ViewModelCache.pendingTransfer == nil, targetId != vm.sessionId,
                      targetId != draftId, !SessionLockStore.shared.isLocked(targetId),
                      vm.attachments.allSatisfy({ $0.loadState == .ready }) else { return }
                draftUndo = nil
                let movedText = vm.inputText
                let movedAttachments = vm.attachments
                let stash = ViewModelCache.PendingTransfer(
                    targetId: targetId,
                    inputText: movedText,
                    attachments: movedAttachments, source: vm, sourceID: vm.sessionId ?? draftId
                )
                ViewModelCache.pendingTransfer = stash
                // Clear the source composer optimistically so the move reads as
                // instant, but keep a copy: if the target never consumes the
                // stash (navigation swallowed, wrong session opened), restore it
                // here rather than letting the user's content vanish. Attachment
                // files are NOT deleted on this path — both the stash and this
                // restore reference the same cacheURLs.
                vm.inputText = ""
                vm.attachments.removeAll()
                // The share content is no longer here — reset the flag that
                // gates the "Move to…" pill. Currently `hasMovableShareContent`
                // hides the pill anyway now the composer is empty, so this is
                // not user-visible, but leaving it true is a latent trap for
                // anything else that reads it.
                hasInjectedShareContent = false
                DispatchQueue.main.asyncAfter(deadline: .now() + ViewModelCache.PendingTransfer.staleAfter) {
                    // Match the exact stash we staged, not just its target: a
                    // second move to the same target within the stale window
                    // replaces the slot, and this timer must not restore that
                    // newer content out from under it.
                    guard let stranded = ViewModelCache.pendingTransfer,
                          stranded.targetId == targetId,
                          stranded.createdAt == stash.createdAt else { return }
                    // Still sitting in the slot → nobody consumed it.
                    ViewModelCache.pendingTransfer = nil
                    minisLogger.info("[MoveTo] Transfer to \(targetId) was never consumed — restoring content to source session")
                    ViewModelCache.restoreMovedDraft(stranded)
                }
                // Dismiss keyboard first so it doesn't linger during transition
                inputFocused = false
                // Post navigation after sheet dismiss animation completes
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    NotificationCenter.default.post(
                        name: .moveInputToSession,
                        object: nil,
                        userInfo: ["targetId": targetId]
                    )
                }
            }
        }
        .fullScreenCover(item: $pageEvents.terminal) { [vm] item in
            MinisNavigationContainer {
                ISHTerminalView(sessionId: item.sessionID, showCloseButton: true, initCommand: item.prefill)
                    .onAppear {
                        guard let sid = item.sessionID, sid == vm.sessionId else { return }
                        vm.mountMinis(for: sid)
                    }
            }
        }
        // [T-build-console] Compiler console opened from the "…" menu. The page
        // only mirrors BuildConsoleStore state, so presenting it never starts,
        // replays or re-verifies a build.
        .fullScreenCover(isPresented: $showBuildConsole) {
            MinisNavigationContainer {
                BuildConsoleView(sessionID: vm.sessionId)
            }
        }
        .fullScreenCover(isPresented: $showCamera, onDismiss: {
            minisLogger.info("[QuickAction] fullScreenCover(camera) onDismiss showCamera=\(showCamera)")
        }) {
            // AnyView erases the camera sheet's view tree from the
            // outer body's generic chain. Without it, AIChatView.body's
            // mangled type pushes Swift's runtime type decoder past its
            // recursion limit on cold launch via the share/quick-action
            // path — SIGSEGV in __swift_instantiateConcreteTypeFromMangledNameV2
            // with `attachmentMenuButton.getter` at the stack top (a
            // bystander; whichever leaf the decoder reached when the
            // stack ran out gets named). Same class of crash as the
            // 2026-04-17 `inputBar.getter` blow-up — the
            // `.observingQuickActions(modifier:)` modifier added by
            // T-quick-action-workflow tipped a chain that was already
            // sitting at the threshold. AnyView here is the minimal,
            // surgical cut: it sinks the largest closure in this
            // modifier (CameraPicker + .ignoresSafeArea + .onAppear)
            // into an erased subtree so the outer body type stays
            // demangle-able. Keep until the body is structurally split
            // into separate View structs (v1.10 follow-up).
            AnyView(
                CameraPicker { image in
                    minisLogger.info("[QuickAction] CameraPicker onCapture size=\(Int(image.size.width))x\(Int(image.size.height))")
                    vm.addImageAttachment(image)
                }
                .ignoresSafeArea()
                .onAppear {
                    minisLogger.info("[QuickAction] fullScreenCover(camera) content onAppear — notifying workflow")
                    QuickActionWorkflow.shared.markCoverPresented()
                }
            )
        }
        .sheet(isPresented: $showPhotoPicker) {
            MinisMediaPicker { results in
                showPhotoPicker = false
                let kinds: [InputAttachment.Kind] = results.map {
                    $0.itemProvider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ? .video : .image
                }
                let ids = vm.addLoadingPlaceholders(kinds: kinds)
                for (id, result) in zip(ids, results) {
                    let provider = result.itemProvider
                    var date: Date?
                    // PHPicker itself needs no full-library permission. Only
                    // look up optional metadata when permission already exists.
                    let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                    if authorization == .authorized || authorization == .limited,
                       let assetID = result.assetIdentifier {
                        date = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject?.creationDate
                    }
                    let originalDate = date
                    if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                        provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                            guard let url = url else {
                                DispatchQueue.main.async { vm.markPlaceholderFailed(id: id) }
                                return
                            }
                            // The provider's URL expires when this callback returns.
                            let copy = FileManager.default.temporaryDirectory
                                .appendingPathComponent("minis-picked-\(UUID().uuidString)")
                                .appendingPathExtension(url.pathExtension.isEmpty ? "mov" : url.pathExtension)
                            do {
                                try FileManager.default.copyItem(at: url, to: copy)
                                DispatchQueue.main.async {
                                    defer { try? FileManager.default.removeItem(at: copy) }
                                    vm.finalizeVideoPlaceholder(id: id, from: copy, originalDate: originalDate)
                                }
                            } catch {
                                try? FileManager.default.removeItem(at: copy)
                                DispatchQueue.main.async { vm.markPlaceholderFailed(id: id) }
                            }
                        }
                    } else if let typeID = provider.registeredTypeIdentifiers.first(where: {
                        UTType($0)?.conforms(to: .image) == true
                    }) {
                        let ext = UTType(typeID)?.preferredFilenameExtension
                        provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                            DispatchQueue.main.async {
                                if let data = data {
                                    vm.finalizeImagePlaceholder(id: id, data: data, fileExtension: ext, originalDate: originalDate)
                                } else {
                                    vm.markPlaceholderFailed(id: id)
                                }
                            }
                        }
                    } else {
                        vm.markPlaceholderFailed(id: id)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showDocumentPicker,
            allowedContentTypes: [.image, .pdf, .plainText, .json, .sourceCode, .presentation, .spreadsheet, .data],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                for url in urls {
                    vm.addFileAttachment(from: url)
                }
            case .failure(let error):
                minisLogger.error("File import failed: \(error.localizedDescription)")
            }
        }
        // [T-minisurl-wrong-active-session] A draft opened from the UI has
        // sessionId nil at onAppear; when send() creates the real session,
        // adopt it as the frontmost one here — this view being mounted IS the
        // "user is looking at it" signal that ensureSessionReturningId (also
        // reachable from RPC/share/intents) can no longer provide.
        .onChange(of: vm.sessionId) { newId in
            if let newId {
                AIChatViewModel.activeSessionId = newId
                AlwaysOnController.shared.chatKeyChanged(from: draftId ?? alwaysOnDraftKey, to: newId)
                syncAlwaysOnMenuState()
            }
        }
        .onAppear {
            isChatViewVisible = true
            cached.setLegacyViewVisible(true)
            chatSearch.bind(to: vm)
            DispatchQueue.main.async { applyHomeQueryIfLoaded() }
            wireComposerActions()
            let sinceInit = (CFAbsoluteTimeGetCurrent() - AIChatViewModel.onAppearTimestamp) * 1000
            minisLogger.info("[SessionLoad] onAppear T+\(String(format: "%.0f", sinceInit))ms isNew=\(cached.isNew) msgs=\(vm.messages.count)")
            // [T-inputbar-stale-across-reentry] Re-arm the leading-edge seed on
            // EVERY appear. AIChatView is keyed `.id(sessionId)` in ContentView,
            // so re-entering the SAME session reuses the same SwiftUI identity
            // and its @State survives — `inputBarHeight` keeps whatever (possibly
            // wrong) value it last held, and because `didSeedInputBarHeight` is
            // still true the synchronous seed never re-fires. If the composer's
            // geometry doesn't change on re-entry, onGeometryChange emits no new
            // callback either, so nothing ever reconciles it: a too-tall height
            // survives indefinitely across re-renders. Clearing the flag makes
            // the next (guaranteed) geometry callback re-seed authoritatively.
            didSeedInputBarHeight = false
            inputBarGeometry.heightDebounce?.cancel()
            inputBarGeometry.heightDebounce = nil
            AppLogger(category: "InputBarLayout").info("inputBarHeight re-arm seed on appear (was \(inputBarHeight))")
            vm.sessionId = sessionId
            vm.draftId = draftId
            vm.remoteDeviceId = remoteDeviceId
            vm.initialGroupId = initialGroupId
            AlwaysOnController.shared.chatAppeared(key: vm.sessionId ?? draftId ?? sessionId ?? alwaysOnDraftKey)
            syncAlwaysOnMenuState()
            // Snapshot total session count once so the New-Chat onboarding
            // grid only appears for first-time users (no prior sessions).
            // [T-ios-session-coldload-listsessions-block] Use the bare
            // COUNT(*) query, NOT listSessions().count — the latter ran 4
            // un-indexable parts_json LIKE subqueries per session (~0.5s cold
            // on a 100k-message DB) and, on the serialized ChatStore actor,
            // head-of-line-blocked the loadSession() dispatched below, which
            // was the reported ~3s cold-open stall. The comment used to claim
            // "single SQLite COUNT" — now the code actually does one.
            if totalSessionCount == nil {
                Task.detached(priority: .utility) {
                    let count = await ChatStore.shared.sessionCount()
                    await MainActor.run { totalSessionCount = count }
                }
            }
            // [T-minisurl-wrong-active-session] This view (plus the onChange
            // below) is the ONLY writer of activeSessionId: the global means
            // "session whose chat UI is frontmost", and relative minis://
            // resolution depends on it. Background flows (RPC, share, sync)
            // used to write it from loadSession()/ensureSessionReturningId()
            // and steal resolution out from under the visible session.
            if let sessionId { AIChatViewModel.activeSessionId = sessionId }
            vm.ensureKernelBooted()
            if let sessionId {
                if !vm.hasCompletedInitialLoad && vm.messages.isEmpty && !vm.isLoadingSession {
                    // Load session if: (a) VM is freshly created, or (b) cache hit but messages
                    // are empty — this can happen on iOS 16 where NavigationStack may recreate
                    // @StateObject unexpectedly, causing isNew=false but an empty VM.
                    minisLogger.info("🔄SESSION AIChatView.onAppear loading session \(sessionId) isNew=\(cached.isNew) msgs=\(vm.messages.count)")
                    // [T-ios-session-coldload-listsessions-block] .userInitiated
                    // so the actual session-open work wins the serialized
                    // ChatStore actor queue over background sidebar-refresh
                    // listSessions() scans that would otherwise starve it.
                    Task(priority: .userInitiated) {
                        // Existing sessions paint a bounded tail; full context is loaded only at a model/tool boundary.
                        await vm.loadInitialSessionForDisplay()
                    }
                } else if vm.messages.isEmpty && vm.isLoadingSession {
                    // iOS 16 edge case: a previous view instance started loadSession()
                    // but this view appeared before it completed. Wait for it to finish,
                    // then reload if messages are still empty (objectWillChange may have
                    // fired between old and new CachedViewModel subscriptions).
                    minisLogger.info("🔄SESSION AIChatView.onAppear WAITING for in-flight load session=\(sessionId)")
                    Task {
                        // Wait for the in-flight load to complete (poll at short intervals)
                        for _ in 0..<20 {
                            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                            if !vm.isLoadingSession { break }
                        }
                        // If messages are still empty after the load completed, retry
                        if vm.messages.isEmpty && !vm.isLoadingSession {
                            minisLogger.warning("🔄SESSION AIChatView.onAppear RETRY display load — messages still empty after in-flight load for \(sessionId)")
                            await vm.loadInitialSessionForDisplay()
                        }
                    }
                } else {
                    let reuseStart = CFAbsoluteTimeGetCurrent()
                    minisLogger.info("🔄SESSION AIChatView.onAppear REUSING cached vm for \(sessionId) isProcessing=\(vm.isProcessing) msgs=\(vm.messages.count)")
                    // Remount minis for this session (in case another session took over)
                    vm.mountMinis(for: sessionId)
                    // While the user was off this view, an iCloud / LAN
                    // sync may have landed new messages (or applied a
                    // tombstone). reloadMessagesFromDB internally compares
                    // SQLite count + max(sort_order) + (id, sort_order)
                    // hash against the VM's last-known baseline and only
                    // re-renders on diff. Skip when isProcessing — the
                    // active stream owns messages right now and a reload
                    // would clobber the in-flight assistant turn.
                    // Reuse the visible snapshot immediately. Reload only on
                    // the existing database/sync invalidation signals, not on
                    // every navigation appearance (which rebuilds all history).
                    vm.consumeDeferredSnapshotIfNeeded()
                    let mountElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                    // Cached VM already has messages — snap to the latest
                    // message. Do not animate from the previous/zero offset;
                    // that made re-entry look blank while the list slowly
                    // traversed a long transcript.
                    if !vm.messages.isEmpty {
                        vm.requestLatestSessionAnchor()
                    }
                    let totalElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                    minisLogger.info("[SessionLoad] \(sessionId) — REUSE: \(String(format: "%.1f", totalElapsed))ms [mount: \(String(format: "%.1f", mountElapsed)) | msgs: \(vm.messages.count)]")
                }
            } else {
                minisLogger.info("🔄SESSION AIChatView.onAppear nil sessionId — draft mode")
                // Draft session — auto-focus input for immediate typing
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard !hasOverlayPresented, isChatViewVisible else { return }
                    inputFocused = true
                }
            }
            minisLogger.info("[Share] AIChatView.onAppear: sessionId=\(sessionId ?? "nil") bufferVersion=\(shareCoordinator.bufferVersion) hasBuffer=\(shareCoordinator.pendingShareBuffer != nil)")
            injectPendingShareIfNeeded()
            injectPendingTransferIfNeeded()
            isChatViewVisible = true
            pageEvents.connect(vm)
            enablePetVoiceIfRequested()
            // Notify workflow that THIS view is mounted + visible. If
            // the workflow is waiting for our session id, it will
            // transition to chatReady — our state observer below picks
            // that up and flips `showCamera`. Transient draft views
            // (sessionId=nil) won't match the workflow's target and
            // are correctly skipped.
            tryMarkWorkflowChatReady(reason: "onAppear")
        }
        .modifier(ChatVoiceIntentSignals(vm: vm, sessionId: sessionId,
            isRemote: remoteDeviceId != nil, visible: $isChatViewVisible))
        .observingQuickActions(modifier: quickActionObserver)
        .onChange(of: vm.sessionId) { [weak pageEvents] _ in
            pageEvents?.requestTitleRefresh()
        }
        .task(id: vm.sessionId) {
            if let sid = vm.sessionId {
                await SkillStore.shared.refreshGroupDefaults(sessionId: sid)
            }
        }
        .onChange(of: shareCoordinator.bufferVersion) { newVersion in
            // Warm start: user is already in a session when share arrives
            minisLogger.info("[Share] AIChatView.onChange(bufferVersion)=\(newVersion) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") hasBuffer=\(shareCoordinator.pendingShareBuffer != nil)")
            injectPendingShareIfNeeded()
        }
        .onDisappear {
            AlwaysOnController.shared.chatDisappeared(key: vm.sessionId ?? draftId ?? sessionId ?? alwaysOnDraftKey)
            pageEvents.disconnect()
            composerActions.handler = nil
            cached.setLegacyViewVisible(false)
            chatSearch.deactivate()
            isChatViewVisible = false
            siriFlowArmTask?.cancel()
            siriFlowArmTask = nil
            siriFlowPending = false
            siriFlowArmed = false
            // [T-voice-inputbar-collapse-selfheal] The health probe must not
            // outlive the view — its report would describe a composer that no
            // longer exists.
            inputBarGeometry.healthProbe?.cancel()
            inputBarGeometry.healthProbe = nil
            if speechManager.state == .recording {
                speechManager.stopRecording()
            }
            // [T-inputbar-keyboard-leaks-to-home] Cut the ONLY channel by which
            // chat composer geometry can reach the HOME screen.
            //
            // `inputBarHeight` is per-view @State and only feeds the message
            // list's bottom inset — it cannot touch home. What CAN is a stranded
            // first responder: leaving the chat while the composer (or the voice
            // transcript editor) still holds focus leaves the keyboard's inset
            // reserved on the WINDOW, and SwiftUI's automatic keyboard avoidance
            // applies that window-wide. The home screen's New/Search FAB row is a
            // `.safeAreaInset(edge: .bottom)` (ContentView 1213/1326) with no
            // `.ignoresSafeArea(.keyboard)` opt-out, so it reads that inflated
            // bottom safe area and floats upward — the reported symptom. Same
            // failure class as the offscreen-WebView phantom keyboard (8232308a)
            // and the voice-editor stranded responder (4c530bf4); this closes the
            // remaining door, the chat→home transition itself.
            //
            // Blanket-disabling keyboard avoidance on the home FAB row would be
            // the wrong fix — its inline search field legitimately needs to rise
            // with the keyboard. Releasing the responder at the source is correct
            // and is a no-op when nothing is focused.
            inputFocused = false
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            if let keyWindow, keyWindow.endEditing(true) {
                AppLogger(category: "InputBarLayout").info("chat onDisappear — released a lingering first responder (would have left a phantom keyboard inset on the window)")
            }
            // Capsule auto-shows whenever audio is loaded — no manual activation needed.
            minisLogger.info("🔑DRAFT AIChatView.onDisappear vm=\(vm.vmInstanceId) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") vm.sessionId=\(vm.sessionId ?? "nil") vm.isProcessing=\(vm.isProcessing)")
        }
        // [T-voice-bg-fg-gap] Structural immunity: while the voice panel is up
        // and the transcript editor is NOT open, there is no legitimate keyboard
        // in this subtree — so ignore the keyboard safe-area entirely in that
        // state. Device log 2026-07-17 12:12 showed the panel shifting from
        // y=686…778 to y=638…730 (exactly 48pt, the keyboard-accessory height)
        // during the didEnterBackground layout pass: iOS re-asserted a keyboard
        // inset while snapshotting, the app suspended before the matching hide
        // was processed, and no keyboard event fires on foreground return — the
        // zombie inset persisted and the panel floated (the reported bottom
        // gap). Ignoring the keyboard edge in this state makes ANY such stale
        // inset harmless; edit mode (edges: []) keeps normal avoidance so the
        // panel still lifts above the keyboard while editing, and text mode is
        // untouched.
        .ignoresSafeArea(
            .keyboard,
            edges: (voiceInputActive && !voiceVM.isEditingTranscript) ? .bottom : []
        )
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                // [T-voice-inputbar-fg-stale-debounce] iOS changes safe area
                // insets while backgrounded, causing onGeometryChange to fire
                // with shifted geometry. That measurement spawns a debounce
                // Task carrying stale height. Cancel it so the stale value
                // never lands. The post-foreground onGeometryChange re-fires
                // with the correct geometry and enters a fresh debounce.
                // NOTE: do NOT reset didSeedInputBarHeight here. The seed path
                // is synchronous (no debounce) so it would capture a mid-
                // animation frame if the panel is expanding/collapsing when the
                // app returns to foreground — the debounce path is the correct
                // one for an already-visible view.
                inputBarGeometry.heightDebounce?.cancel()
                inputBarGeometry.heightDebounce = nil
                // [T-voice-inputbar-collapse-selfheal] …EXCEPT when the composer
                // has stopped reporting geometry altogether, which is the one
                // state the note above cannot cover.
                //
                // Device 2026-08-18 01:29 (iPhone 17 Pro, no lock, no manual app
                // switch): a transcript landed and collapsed the panel band in a
                // single frame (transcriptContentHeight 262→42, an intermediate
                // panel frame reaching y=1119 on an 874pt window). The system
                // then drove six inactive↔active cycles in 20s on its own
                // (snapshot / audio-session interruption right after
                // `end(.capture)`), each logging `hadResponder=true`. After
                // `inputBarHeight settled=282.0` at 01:29:15.597 the composer's
                // onGeometryChange NEVER fired again: its SwiftUI host survived
                // with alpha=1 and zero subviews (confirmed live via
                // debug.viewTree — FloatingBarHostingView nkids=0), so the whole
                // bottom of the screen was empty black with no input bar.
                //
                // Nothing could wake it: this subtree deliberately ignores the
                // keyboard safe area while the voice panel is up
                // ([T-voice-bg-fg-gap], see the .ignoresSafeArea above), so the
                // inset churn that would normally force a re-layout is filtered
                // out by design, and onGeometryChange is the ONLY writer of
                // inputBarHeight. The user's own workaround — leave the session
                // and re-enter — worked precisely because `.onAppear` re-arms
                // the seed ([T-inputbar-stale-across-reentry]); this is that
                // same recovery, applied without making the user find it.
                //
                // Re-arm only when the composer is provably not reporting: the
                // last on-screen sample disagrees with the committed height, or
                // no sample was ever recorded. In the healthy case both values
                // match and this is a no-op, so the mid-animation hazard the
                // note above warns about is not reintroduced — a re-seed can
                // only happen where the alternative is a permanently wrong (or
                // missing) bar.
                let committedH = inputBarHeight
                let latestH = inputBarGeometry.latestInputBarFrameH
                let sinceReport = inputBarGeometry.inputBarLastGeometryAt.map { CFAbsoluteTimeGetCurrent() - $0 } ?? -1
                if didSeedInputBarHeight,
                   latestH <= 0 || abs(latestH - committedH) > 0.5 {
                    didSeedInputBarHeight = false
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — composer geometry stale (committed=\(committedH) latest=\(latestH) lastReport=\(String(format: "%.1f", sinceReport))s ago); re-arming seed so the next callback re-measures")
                }

                // [T-voice-inputbar-collapse-selfheal] Re-arming only makes the
                // seed ELIGIBLE to fire; it cannot make a host that has stopped
                // reporting geometry start again. In the observed failure that
                // host had zero subviews and emitted nothing for minutes, so
                // verify the wake-up actually happened and say so loudly when it
                // did not — this is the line that tells the next investigation
                // "the self-heal ran and was not enough" instead of leaving them
                // to re-derive it from a silent log.
                inputBarGeometry.healthProbe?.cancel()
                let probeBaseline = inputBarGeometry.inputBarGeometryTick
                inputBarGeometry.healthProbe = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard !Task.isCancelled else { return }
                    let ticked = inputBarGeometry.inputBarGeometryTick != probeBaseline
                    let age = inputBarGeometry.inputBarLastGeometryAt.map { CFAbsoluteTimeGetCurrent() - $0 } ?? -1
                    if ticked {
                        AppLogger(category: "InputBarLayout").info("[InputBarHealth] OK after foreground — composer re-reported geometry (h=\(inputBarGeometry.latestInputBarFrameH) committed=\(inputBarHeight))")
                    } else {
                        AppLogger(category: "InputBarLayout").error("[InputBarHealth] STALLED — no geometry callback 900ms after foreground. committed=\(inputBarHeight) latest=\(inputBarGeometry.latestInputBarFrameH) lastReport=\(String(format: "%.1f", age))s ago voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript) seeded=\(didSeedInputBarHeight). The composer host is not laying out; expect a blank bottom area. Leaving and re-entering the session rebuilds it.")
                    }
                }
                // [T-voice-bg-fg-gap] Foreground reseal: if we return to a
                // voice-mode-not-editing state, no responder should be armed.
                // Releasing here is a no-op when nothing is focused and clears
                // any responder UIKit resurrected during the background pass.
                if voiceInputActive && !voiceVM.isEditingTranscript {
                    let keyWindow = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap(\.windows)
                        .first(where: \.isKeyWindow)
                    if let keyWindow, keyWindow.endEditing(true) {
                        AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — released a resurrected responder (voice mode, not editing)")
                    }
                }
            }
            if phase != .active, voiceInputActive, !voiceVM.isEditingTranscript {
                // [T-voice-bg-fg-gap] Complete any in-flight keyboard dismissal
                // BEFORE the snapshot/suspend layout pass — but ONLY in the
                // voice-mode-not-editing state, where no responder is ever
                // legitimate (text mode keeps its focused composer across app
                // switches; edit mode keeps its editor keyboard — resigning
                // those would be a visible regression). If the edit→send
                // teardown's dismiss animation is still running when the app
                // backgrounds, iOS can freeze the window mid-dismissal with a
                // partial keyboard inset that survives into the next foreground.
                // Synchronous resign + no-animation layout guarantees the window
                // geometry is final before UIKit snapshots it.
                let keyWindow = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow)
                if let keyWindow {
                    let hadResponder = keyWindow.endEditing(true)
                    UIView.performWithoutAnimation { keyWindow.layoutIfNeeded() }
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene \(phase == .inactive ? "inactive" : "background") — forced keyboard-dismiss completion (hadResponder=\(hadResponder)) voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript)")
                }
            }
            if phase != .active, speechManager.state == .recording {
                speechManager.stopRecording()
            }
        }
        // [T-ios-voiceover-announce] Announce the end of a turn to VoiceOver.
        // Deliberately a SEPARATE observer from the auto-focus handler below:
        // that one returns early when the auto-focus setting is off, and a
        // blind user must still hear that the reply ended regardless of an
        // unrelated keyboard preference. The outcome closure is evaluated at
        // the end edge so it sees the final cancel/error state.
        .announceChatTurnEnd(isProcessing: vm.isProcessing) {
            if vm.userDidCancel { return .stopped }
            if vm.errorMessage != nil { return .failed }
            return .finished
        }
        .onChange(of: vm.contextUsage) { usage in
            guard let usage, !isReadOnly, let sid = vm.sessionId else { return }
            MinisWidgetPublisher.publishUsage(usage, sessionID: sid)
        }
        .onChange(of: vm.isProcessing) { processing in
            if !processing && !isReadOnly { Task { await MinisWidgetPublisher.refresh() } }
            if !processing {
                // Reply reading is handled INCREMENTALLY during streaming (the
                // SSE loop splits into sentences/titles + tool announcements and
                // queues them as they arrive — see speakQueued/extractNewSentences).
                // No whole-reply speak here; that would double-read everything.
                // [T-keyboard-auto-pop default flip] Gate behind a Settings
                // toggle. Default ON — most users want the composer ready
                // for a follow-up immediately. `object(forKey:)` lets us
                // distinguish "never toggled" (nil → use new ON default)
                // from "explicitly set OFF" (NSNumber(false) → respect).
                // Existing length-based skip is still applied so very long
                // replies still don't trigger the auto-focus.
                let autoFocusEnabled = (UserDefaults.standard.object(forKey: "chat.autoFocusAfterReply") as? Bool) ?? true
                guard autoFocusEnabled else { return }
                // [T-ios-retry-keyboard] Don't treat the end of a RETRIED turn
                // as "a reply arrived".
                //
                // Trigger chain being cut: the user taps Retry on a failure from
                // a while back -> retry() sets isProcessing=true -> the re-sent
                // request fails fast (kernel down, no concurrency slot, or an
                // immediate provider error) -> isProcessing flips back to false
                // -> this observer fires. The edge is indistinguishable from a
                // successful reply, and the delayed block's guards now all pass
                // (the user IS looking at the chat, nothing is queued, and the
                // errored message is short so the <600 length check succeeds) —
                // so the keyboard rises seconds after a tap that only meant
                // "try that again".
                //
                // Scoped to the turn's ORIGIN, not its outcome: auto-focus when
                // a fresh send fails is existing, accepted behaviour and is
                // deliberately left alone. Consumed (not just read) so it
                // governs exactly one turn.
                let wasRetry = vm.turnStartedByRetry
                vm.turnStartedByRetry = false
                guard !wasRetry else { return }
                // [T-subagent-callback-no-keyboard] Nor the end of a turn the
                // USER never started. A background sub agent reporting progress
                // (or its final result) arrives as a silent programmatic prompt
                // and drives a full parent turn, so this observer fired and
                // raised the keyboard mid-read — repeatedly, once per report.
                // Consumed like `wasRetry` so it governs exactly one turn.
                let wasSilent = vm.turnWasSilentProgrammatic
                vm.turnWasSilentProgrammatic = false
                guard !wasSilent else { return }
                if GCKeyboard.coalesced != nil {
                    AppLogger(category: "ContextUsageHint").info("[AutoFocus] immediate (hardware keyboard) → inputFocused=true")
                    inputFocused = true
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        guard !hasOverlayPresented, isChatViewVisible else { return }
                        guard !vm.isProcessing, vm.promptQueue.isEmpty else { return }
                        // Re-check: a retry started during the 1.5s window would
                        // otherwise be focused by this older timer.
                        guard !vm.turnStartedByRetry else { return }
                        // Likewise a sub agent callback that landed in the gap.
                        guard !vm.isProcessing, !vm.turnWasSilentProgrammatic else { return }
                        let lastAssistantLength = vm.messages.last.flatMap {
                            $0.role == .assistant ? $0.blocks.reduce(0) { $0 + $1.content.count } : nil
                        } ?? 0
                        if lastAssistantLength < 600 {
                            AppLogger(category: "ContextUsageHint").info("[AutoFocus] +1.5s → inputFocused=true (lastAssistantLength=\(lastAssistantLength))")
                            inputFocused = true
                        }
                    }
                }
            }
        }
        // [T-ios-retry-hide-when-processing] Inject the view model so deep
        // descendants (e.g. ToolCapsuleView's long-press menu) can react to
        // `vm.isProcessing` without threading the vm through every level.
        .environmentObject(vm)
    }

    // MARK: - Home Screen Quick Actions

    /// Stable id this view represents in the navigation stack. For
    /// draft sessions (`__new__…`) this is the draftId; for opened
    /// sessions it's the real sessionId. `vm.sessionId` cannot be used
    /// because it stays nil for drafts until the first message is sent,
    /// which is too late for the workflow handoff.
    private var quickActionMatchId: String? { sessionId ?? draftId }

    private var quickActionObserver: QuickActionObserverModifier {
        QuickActionObserverModifier(
            sessionId: quickActionMatchId,
            isVisible: isChatViewVisible,
            onWaitingMatch: { tryMarkWorkflowChatReady(reason: "modifier-waiting") },
            onChatReady: { action in applyQuickAction(action) }
        )
    }

    /// Tell the workflow this view is alive + showing the right
    /// session, so it can promote `waitingForChatMount → chatReady`.
    /// Idempotent: workflow ignores the call unless its target id
    /// matches and the state is `waitingForChatMount`.
    private func tryMarkWorkflowChatReady(reason: String) {
        guard let sid = quickActionMatchId, isChatViewVisible else { return }
        if case .waitingForChatMount(_, let target) = QuickActionWorkflow.shared.state, target == sid {
            minisLogger.info("[QuickAction] tryMarkWorkflowChatReady reason=\(reason) sid=\(sid)")
            QuickActionWorkflow.shared.markChatReady(sessionId: sid)
        }
    }

    /// Apply a one-shot launch action delivered by the workflow's
    /// `chatReady` state. Flips the relevant @State so SwiftUI mounts
    /// the camera sheet / starts speech recognition.
    private func applyQuickAction(_ action: ChatLaunchAction) {
        minisLogger.info("[QuickAction] applyQuickAction action=\(String(describing: action)) showCamera=\(showCamera) hasOverlay=\(hasOverlayPresented) chatVisible=\(isChatViewVisible)")
        // Guard against late deliveries to a view that already
        // disappeared — workflow re-publishes chatReady on retry and
        // the modifier's onReceive can fire after our onDisappear set
        // isChatViewVisible=false. In that case let the workflow's
        // retry timer re-publish so the next live view picks it up.
        guard isChatViewVisible else {
            minisLogger.info("[QuickAction] applyQuickAction skipped — view not visible")
            return
        }
        switch action {
        case .startVoice:
            // Mirror the mic button's action: ask for speech +
            // microphone permission, then start recording. Drop
            // input-focus so the keyboard doesn't fight the speech
            // session for focus.
            Task { @MainActor in
                guard speechManager.state == .idle else { return }
                let granted = await speechManager.requestPermissions()
                guard granted else { return }
                inputFocused = false
                lastRecognizedLength = 0
                try? speechManager.startRecording()
                // [T-voice-input-mode-preference-ios] Mark the composition as
                // voice-assisted so the send doesn't flip the preference to
                // "text". (No preference write here — the quick action is its
                // own explicit intent, not a mic tap.)
                vm.voiceUsedInComposition = true
            }
            // No cover for voice — close the workflow loop immediately
            // so the retry timer doesn't fire and re-trigger the mic.
            QuickActionWorkflow.shared.markCoverPresented()
        case .openCamera:
            // Drop the keyboard so the system camera UI animates in
            // without fighting the input bar for the screen. The
            // workflow guarantees we're only invoked when the view is
            // visible + the cover binding is attached, so no runloop
            // hop is needed.
            inputFocused = false
            showCamera = true
            minisLogger.info("[QuickAction] openCamera — showCamera=true")
        }
    }

    // MARK: - Share Injection

    /// A shared/opened JSON file detected as a Provider export, pending the
    /// user's import-vs-attach choice. [T-ios-json-open-provider-import-prompt]
    struct PendingProviderImport: Identifiable {
        let id = UUID()
        /// The raw JSON string, fed directly to `importInstanceJSON`.
        let json: String
        /// A temp copy of the file for the "add as attachment" branch (the
        /// shared original is cleaned up right after ingestion).
        let fileURL: URL
    }

    /// Returns the file's JSON string iff it is a Provider export — i.e. its
    /// top-level object carries `providerType` (a valid `ProviderType`),
    /// `credentialType` (String), and `models` (array). Same required fields
    /// `ProviderConfigStore.importInstanceJSON` keys on, so a hit reliably
    /// imports. Returns nil for non-JSON or ordinary JSON. [T-ios-json-open-provider-import-prompt]
    static func providerExportJSON(at url: URL) -> String? {
        guard url.pathExtension.lowercased() == "json",
              let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providerTypeRaw = dict["providerType"] as? String,
              ProviderType(rawValue: providerTypeRaw) != nil,
              dict["credentialType"] is String,
              dict["models"] is [Any] else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func injectPendingShareIfNeeded() {
        // [T-share-routes-to-background-session] Only the session the share was
        // ROUTED TO may consume it. Both entry points (onAppear and the
        // bufferVersion observer) funnel through here, so the check sits at the
        // single place that actually takes the buffer.
        //
        // Previously any mounted chat consumed the buffer on a version bump.
        // Device log 2026-08-18 23:55:42: a share arriving while the user was
        // looking at session 87B79110 — a conversation running an agent loop in
        // the BACKGROUND — was injected straight into its composer, because
        // that view simply happened to be on screen. ContentView now stamps the
        // destination on the buffer before navigating; a nil stamp (cold
        // launch, where the launch flow owns the choice) still passes.
        guard isChatViewVisible else { return }
        guard shareCoordinator.bufferTargets(sessionId ?? vm.sessionId, draftId: draftId) else {
            minisLogger.info("[Share] injectPendingShareIfNeeded — buffer is addressed to another session (mine: sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil")); leaving it")
            return
        }
        guard let pending = shareCoordinator.consumeBuffer(forSessionId: sessionId ?? vm.sessionId, draftId: draftId) else {
            minisLogger.info("[Share] injectPendingShareIfNeeded — no buffer or expired")
            return
        }
        minisLogger.info("[Share] Injecting \(pending.items.count) items into chat")

        for (i, item) in pending.items.enumerated() {
            switch item.kind {
            case .inlineText:
                minisLogger.info("[Share] item[\(i)] inlineText: \(String(item.value.prefix(100)))")
                if !vm.inputText.isEmpty { vm.inputText += "\n" }
                let text = item.value
                // Append a trailing space to URLs so the cursor doesn't stick to the link
                if text.hasPrefix("http://") || text.hasPrefix("https://") {
                    vm.inputText += text + " "
                } else {
                    vm.inputText += text
                }
            case .attachment:
                guard let dir = SharedContainerStore.sharedFileDirectory else {
                    minisLogger.error("[Share] item[\(i)] sharedFileDirectory is nil!")
                    continue
                }
                let fileURL = dir.appendingPathComponent(item.value)
                let exists = FileManager.default.fileExists(atPath: fileURL.path)
                minisLogger.info("[Share] item[\(i)] attachment: \(item.value) exists=\(exists) path=\(fileURL.path)")
                guard exists else { continue }
                // [T-ios-json-open-provider-import-prompt] If this is a JSON
                // Provider export, don't silently attach it — ask the user
                // whether to import it as a provider or add it as an attachment.
                // We only intercept the FIRST such file (the prompt is modal);
                // capture the JSON string (for import) + a temp copy of the file
                // (for the attachment path, since cleanSharedFiles() below will
                // delete the shared original) and defer to the dialog.
                if pendingProviderImport == nil, let json = Self.providerExportJSON(at: fileURL) {
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("provider-share-\(UUID().uuidString).json")
                    try? FileManager.default.copyItem(at: fileURL, to: tempURL)
                    pendingProviderImport = PendingProviderImport(json: json, fileURL: tempURL)
                    minisLogger.info("[Share] item[\(i)] detected Provider export JSON — prompting import vs attachment")
                    continue
                }
                vm.addFileAttachment(from: fileURL)
                minisLogger.info("[Share] item[\(i)] addFileAttachment done, attachments count=\(self.vm.attachments.count)")
            }
        }

        // Clean up shared files after ingestion
        SharedContainerStore.cleanSharedFiles(for: pending)

        minisLogger.info("[Share] Injection complete. inputText='\(String(self.vm.inputText.prefix(100)))' attachments=\(self.vm.attachments.count)")

        hasInjectedShareContent = true

        // Focus input if we injected text
        if !vm.inputText.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard self.isChatViewVisible else { return }
                inputFocused = true
            }
        }
    }

    // MARK: - Pending Transfer Injection

    private func canUndoMove(_ receipt: DraftUndo) -> Bool {
        let transfer = receipt.transfer
        return receipt.deadline > Date() && (transfer.targetId == vm.sessionId || transfer.targetId == draftId)
            && transfer.source != nil && transfer.source !== vm && vm.inputText == receipt.mergedText
            && vm.attachments.map(\.id) == receipt.mergedIDs && !isReadOnly
    }

    private func undoMove(_ receipt: DraftUndo) {
        guard draftUndo?.id == receipt.id, canUndoMove(receipt) else { return }
        let transfer = receipt.transfer
        guard let sourceID = transfer.sourceID else { return }
        draftUndo = nil
        // Route through a new pending transfer so an evicted VM or a not-yet-
        // persisted draft gets its input back when the source appears.
        guard ViewModelCache.pendingTransfer == nil, !SessionLockStore.shared.isLocked(sourceID) else { return }
        let moved = Set(transfer.attachments.map(\.id))
        vm.inputText = receipt.initialText
        vm.attachments.removeAll { moved.contains($0.id) }
        let back = ViewModelCache.PendingTransfer(targetId: sourceID, inputText: transfer.inputText,
            attachments: transfer.attachments, source: vm)
        ViewModelCache.pendingTransfer = back
        NotificationCenter.default.post(name: .moveInputToSession, object: nil, userInfo: ["targetId": sourceID])
        DispatchQueue.main.asyncAfter(deadline: .now() + ViewModelCache.PendingTransfer.staleAfter) {
            if ViewModelCache.pendingTransfer?.createdAt == back.createdAt {
                ViewModelCache.pendingTransfer = nil
                ViewModelCache.restoreMovedDraft(back)
            }
        }
    }

    private func injectPendingTransferIfNeeded() {
        guard let transfer = ViewModelCache.pendingTransfer else { return }

        // [T-ios-moveto-transfer-race] Only the intended target may consume the
        // stash. Previously ANY session that appeared first took it, so a
        // swallowed push meant the content surfaced in whatever session the
        // user opened next. A mismatch is not an error — it just means we are
        // not the target — so leave the stash alone and let the real target
        // claim it. Time-based cleanup is what stops it lingering forever.
        //
        // [T-ios-moveto-new-session] The target may be a NOT-YET-CREATED
        // session. "Move to… → New Chat" stages the synthetic `__new__<UUID>`
        // draft id that ContentView is about to push, but that view is built as
        // `AIChatView(sessionId: nil, draftId: "__new__…")` — the real session
        // row only exists once the user sends. Matching `vm.sessionId` alone
        // therefore NEVER matched for a new-chat target: the stash sat
        // unclaimed until it went stale and was deleted, so the moved text and
        // images vanished with no restore (the source view that owns the
        // restore timer has already been popped by then). Match `draftId` too.
        let isTarget = transfer.targetId == vm.sessionId || transfer.targetId == draftId
        guard isTarget else {
            if transfer.isStale {
                ViewModelCache.discardPendingTransfer(reason: "stale, target \(transfer.targetId) never appeared")
            }
            return
        }
        guard !transfer.isStale else {
            ViewModelCache.discardPendingTransfer(reason: "target \(transfer.targetId) appeared too late")
            return
        }

        ViewModelCache.pendingTransfer = nil
        let initialText = vm.inputText
        if !transfer.inputText.isEmpty {
            if !vm.inputText.isEmpty { vm.inputText += "\n" }
            vm.inputText += transfer.inputText
        }
        vm.attachments.append(contentsOf: transfer.attachments)
        let receipt = DraftUndo(transfer: transfer, initialText: initialText, mergedText: vm.inputText,
                                mergedIDs: vm.attachments.map(\.id))
        draftUndo = receipt
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if draftUndo?.id == receipt.id { draftUndo = nil }
        }
        // Focus input after the view is fully settled and keyboard from
        // the source session has dismissed
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard self.isChatViewVisible else { return }
            inputFocused = true
        }
    }

    // MARK: - Toolbar Trailing Menu

    @ViewBuilder
    private var trailingMenu: some View {
        // Keep the UIKit toolbar anchor stable while the conversation streams.
        // The popover is presented only on tap and never rebuilt per token.
        ChatTrailingMenuButton(
            onShareSession: { showsChatShare = true },
            onSearchSession: beginSessionSearch,
            onScheduleTask: {
                guard let id = vm.sessionId, !id.isEmpty, !SessionLockStore.shared.isLocked(id) else { return }
                scheduledChat = MinisScheduleTarget(id: id)
            },
            onToggleSessionAwake: toggleKeepScreenAwakeForChat,
            onToggleScreenSaver: toggleScreenSaverForChat,
            screenSaverNow: screenSaverNowForChat,
            sessionKey: activeAlwaysOnKey,
            screenAwake: manualScreenAwake,
            messagesEmpty: vm.messages.isEmpty,
            hasSession: vm.sessionId != nil,
            isForcePulling: isForcePulling,
            iCloudSyncEnabled: iCloudSyncEnabled,
            memoryEnabled: vm.memoryEnabled,
            speakEnabled: cached.vm.speakEnabled,
            showEnhancedCacheToggle: cached.vm.showEnhancedCacheToggle,
            enhancedCacheEnabled: cached.vm.enhancedCacheEnabled,
            showFastModeToggle: activeModelSupportsFastMode,
            fastModeEnabled: codexFastModeEnabled,
            sessionAccessMode: sessionAccessStore.mode(for: vm.sessionId),
            sessionAccessAvailable: !isReadOnly && vm.sessionId != nil && OpenMinisPrivilegedHelperPackaged(),
            permissionSessionID: vm.sessionId,
            onNewChat: { requestNewChatFromMenu() },
            // [T-chat-menu-compact-entry] Same effect as the /compact slash
            // command (AIChatViewModel+SlashCommands case "compact").
            onCompact: { vm.compactAll() },
            onClearChat: { activeRootAlert = .clearChat },
            onForceSync: { runForceSync() },
            onForcePull: { activeRootAlert = .forcePull },
            onOpenTerminal: { [weak pageEvents] in pageEvents?.showTerminal(prefill: nil) },
            onOpenCompiler: { showBuildConsole = true },
            onOpenBrowser: { showBrowserSheet = true },
            onBrowseFiles: { showFileBrowser = true },
            onSkills: { showSessionSkills = true },
            onMCPs: { showSessionMCPs = true },
            onMemories: { showSessionMemory = true },
            setSpeakEnabled: { enabled in
                cached.vm.speakEnabled = enabled
                // Keep the persisted "Read replies" preference in lockstep.
                VoiceOutputPreferences.isEnabled = enabled
                if enabled {
                    // Explicit enable from the "…" menu → open expanded.
                    cached.vm.speechPlayerExpanded = true
                } else {
                    cached.vm.stopSpeech()
                }
            },
            setEnhancedCache: { newValue in
                if newValue && !UserDefaults.standard.bool(forKey: "enhancedCacheConfirmed") {
                    activeRootAlert = .enhancedCache
                } else {
                    cached.vm.enhancedCacheEnabled = newValue
                }
            },
            // [T-codex-fast-mode] Persisted via @AppStorage; OpenAIProvider
            // reads the same key at request-build time, so the flip applies
            // to the very next Codex request.
            setFastMode: { enabled in codexFastModeEnabled = enabled },
            onTokenUsage: { showTokenUsage = true },
            // LastAPIRequestBody + copySessionDataToClipboard are DEBUG-only (the
            // menu buttons that invoke these closures are #if DEBUG too); guard the
            // bodies so Release/archive builds — where those symbols are compiled
            // out — still link. Release keeps the closures as no-ops.
            onCopyRequests: {
                #if DEBUG
                let requests = LastAPIRequestBody.shared.getAll()
                if requests.isEmpty {
                    UIPasteboard.general.string = "(no requests captured)"
                } else {
                    let all = requests.enumerated().map { idx, req in
                        req.formatted(index: idx + 1)
                    }.joined(separator: "\n\n")
                    UIPasteboard.general.string = all
                }
                #endif
            },
            onCopySessionData: {
                #if DEBUG
                copySessionDataToClipboard()
                #endif
            },
            onSessionAccess: {
                guard !isReadOnly, let sid = vm.sessionId, OpenMinisPrivilegedHelperPackaged() else { return }
                sessionSystemAccessTarget = SessionSystemAccessTarget(id: sid, title: titlePillSession?.title ?? "当前会话")
            }
        )
    }

    // MARK: - New Chat (menu entry)

    /// [T-new-chat-menu-entry] "New Chat" from the "…" menu. Streaming sessions
    /// get a confirm first (stopping the task is destructive); idle sessions go
    /// straight to the shared `.newChatRequested` path, which replaces the
    /// current chat with a fresh draft. Drafts aren't persisted until the first
    /// message, so leaving an empty/draft session this way leaves no residue,
    /// and a double-tap just re-mints the draft instead of creating two rows.
    private func requestNewChatFromMenu() {
        if vm.isProcessing {
            activeRootAlert = .taskRunning
        } else {
            NotificationCenter.default.post(name: .newChatRequested, object: nil)
        }
    }

    // MARK: - Force Sync / Pull

    private func runForceSync() {
        guard let sid = vm.sessionId, !isForcePulling else { return }
        isForcePulling = true
        forcePullToast = AppLocalized("Marking for upload…")
        Task {
            let n = await ChatStore.shared.forceSyncSession(sid)
            if #available(iOS 17.0, *) {
                await MainActor.run { SyncCore.shared.scheduleSend(delay: 0.5) }
            }
            await MainActor.run {
                isForcePulling = false
                forcePullToast = AppLocalized("Marked \(n) records for sync. iCloud is uploading now.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    forcePullToast = nil
                }
            }
        }
    }

    private func runForcePull() {
        guard let sid = vm.sessionId, !isForcePulling else { return }
        isForcePulling = true
        forcePullToast = AppLocalized("Pulling from iCloud…")
        Task {
            let outcome = await ChatStore.shared.forcePullSession(sessionId: sid)
            // Inbound hydration runs asynchronously after applyPortables
            // hands batches off to MainActor.processInbound, so wait a
            // beat before reloading. Two reloads cover the case where
            // the first one lands mid-batch.
            try? await Task.sleep(nanoseconds: 800_000_000)
            await vm.reloadMessagesFromDB(reason: "forcePull-tick1")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await vm.reloadMessagesFromDB(reason: "forcePull-tick2")
            await MainActor.run {
                isForcePulling = false
                switch outcome {
                case .applied(let pulled, let deleted):
                    forcePullToast = AppLocalized("Pulled \(pulled) records · removed \(deleted) local")
                case .cloudEmpty:
                    forcePullToast = AppLocalized("iCloud has no records for this chat — local messages preserved")
                case .failed(let msg):
                    forcePullToast = AppLocalized("Force Pull failed: \(msg) — local messages preserved")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    forcePullToast = nil
                }
            }
        }
    }

    // MARK: - Navigation Title + Model Selector

    /// [T-ios-navbar-toolbar-host] Principal toolbar content, extracted from
    /// the old inline ToolbarItem so ChatToolbarHost can render it. Layout
    /// preserved verbatim:
    /// [T-navbar-title-centering] iOS 18 and below let the principal toolbar
    /// item shrink to its content width and anchor it left-of-center; iOS 19+
    /// centers natively — wrap in an infinite-width HStack with bookend
    /// Spacers on legacy iOS, and cap the width to (screen − ~140pt chrome)
    /// so long titles truncate instead of pushing through the trailing menu.
    @ViewBuilder
    private var chatNavPrincipalContent: some View {
        // Cap the title width to (screen − chrome) on ALL versions.
        //
        // [NavTitleGestureTruncation 2026-07-24] iOS 19+ previously left the
        // titleView unconstrained, letting the system principal toolbar decide
        // the truncation width from whatever space the left/right bar items
        // leave. During an INTERACTIVE pop (edge-swipe), the system snapshots
        // the nav bar and interpolates bar-item positions; at some drag/cancel
        // frames the principal's available width widens, so lineLimit(1) stops
        // truncating and a long title momentarily "un-truncates" to its full
        // form — a jarring jump when the user cancels the swipe. Pinning an
        // explicit, version-stable cap makes the truncation point identical in
        // the steady state and every transition frame, so the title never
        // pops to full. Does not affect normal-length titles (they're under
        // the cap). This is a MITIGATION of the system snapshot behavior, not
        // a fix of it: the top-crop of the snapshot itself is UIKit-level and
        // out of SwiftUI's reach.
        let cap = max(120, UIScreen.main.bounds.width - 140)
        if #available(iOS 19, *) {
            titleView
                .frame(maxWidth: cap)
        } else {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                titleView
                    .frame(maxWidth: cap)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// [T-ios-navbar-toolbar-host] Inputs displayed by the principal title,
    /// compact-width back button and trailing menu, snapshotted as one Equatable
    /// key gating the whole ToolbarContent rebuild.
    private var chatToolbarKey: ChatToolbarKey {
        ChatToolbarKey(
            navTitle: navTitleKey,
            screenAwake: manualScreenAwake,
            screenSaverNow: screenSaverNowForChat,
            messagesEmpty: vm.messages.isEmpty,
            hasSession: vm.sessionId != nil,
            isForcePulling: isForcePulling,
            iCloudSyncEnabled: iCloudSyncEnabled,
            memoryEnabled: vm.memoryEnabled,
            speakEnabled: cached.vm.speakEnabled,
            showEnhancedCacheToggle: cached.vm.showEnhancedCacheToggle,
            enhancedCacheEnabled: cached.vm.enhancedCacheEnabled,
            showFastModeToggle: activeModelSupportsFastMode,
            fastModeEnabled: codexFastModeEnabled,
            sessionAccessMode: sessionAccessStore.mode(for: vm.sessionId),
            sessionAccessAvailable: !isReadOnly && vm.sessionId != nil && OpenMinisPrivilegedHelperPackaged(),
            permissionSessionID: vm.sessionId,
            backLinkRouteID: legacyBackLink?.routeID,
            showsBackButton: horizontalSizeClass == .compact
        )
    }

    /// [T-codex-fast-mode] True when the session's active model can use Fast
    /// Mode. Broadened from Codex-OAuth-only to: ANY
    /// Responses-API provider + a gpt-family model. Concretely the request
    /// must travel the Responses API path — providerType .openAIResponses
    /// (any credential/base, e.g. sub2api relays, which pass service_tier
    /// through), or the genuine Codex OAuth route (.openAI + OAuth + no
    /// custom base) — and the model id must contain "gpt" (mirrors the
    /// official fast catalog: gpt-5.6-sol/terra/luna, gpt-5.5, gpt-5.4).
    private var activeModelSupportsFastMode: Bool {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
        guard let (instance, modelId) = display.resolvedInstanceAndModel(for: vm.sessionId) else { return false }
        // [T-xai-priority-processing] xAI Priority Processing is the same
        // user-facing feature (pay more, go faster) reached through the same
        // "…" menu switch, so xAI models offer it too. Checked BEFORE the
        // gpt-family guard below: xAI ships grok-*, so requiring "gpt" in the
        // model id would silently never show the switch. Provider-type match
        // rather than a URL sniff, mirroring how the OpenAI branches identify
        // their route; the request-side `isXAI` host check in OpenAIProvider
        // stays as the second gate.
        if instance.providerType == .xAI { return true }
        guard modelId.lowercased().contains("gpt") else { return false }
        if instance.providerType == .openAIResponses { return true }
        return instance.providerType == .openAI
            && instance.credentialType == .oauth
            && (instance.customBaseURL?.isEmpty ?? true)
    }

    /// [T-ios-navbar-principal-streaming-stability] Snapshot of everything
    /// titleView displays — must stay in lockstep with titleView's reads
    /// (see NavTitleKey doc). Cheap to compute per body pass.
    private var navTitleKey: NavTitleKey {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
        let resolved = display.resolvedDetail(for: vm.sessionId)
        let sessionTitle: String? = (titlePillSession?.title?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
        let quotaEntry = vm.resolveCurrentEntry()
        return NavTitleKey(
            quotaInstanceID: quotaEntry?.providerInstanceId,
            quotaModelID: quotaEntry?.model.id,
            sessionTitle: sessionTitle,
            canEditTitle: titlePillSession != nil,
            soulName: soulName,
            modelName: display.displayName(for: vm.sessionId),
            isGroupBound: display.isGroupBound(for: vm.sessionId),
            showFastBolt: codexFastModeEnabled && activeModelSupportsFastMode,
            resolvedText: resolved.map { "\($0.providerLabel) · \($0.modelName)" },
            hasBinding: vm.sessionId != nil && configStore.binding(for: vm.sessionId!) != nil,
            hasProviders: !configStore.instances.isEmpty,
            isProcessing: vm.isProcessing,
            isCompacting: vm.isCompacting,
            showThinkingBadge: !vm.availableThinkingLevels.isEmpty
                && (vm.currentThinkingLevel.isEnabled || vm.currentModelSupportsReasoning),
            thinkingLevelName: vm.currentThinkingLevel.displayName,
            fallbackTrigger: vm.fallbackTrigger,
            fallbackPulse: fallbackPulseOpacity,
            titleLocked: titleIsVisuallyLocked
        )
    }

    private var titleView: some View {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
        let modelName = display.displayName(for: vm.sessionId)
        let isGroupBound = display.isGroupBound(for: vm.sessionId)
        let resolved = display.resolvedDetail(for: vm.sessionId)
        let quotaEntry = vm.resolveCurrentEntry()
        let hasBinding = vm.sessionId != nil && configStore.binding(for: vm.sessionId!) != nil
        let hasProviders = !configStore.instances.isEmpty

        let isAuthed = hasBinding || hasProviders

        let legacyLayout = !ProcessInfo.processInfo.isiOSAppOnMac && {
            if #available(iOS 26, *) { return false }
            return true
        }()

        // Use the current session's title in place of the default name
        // when one exists (auto-generated or user-renamed). Tap opens the
        // same SessionEditSheet used from the home screen so users can
        // rename / re-categorize without leaving the chat. Falls back to
        // the SOUL.md `name` (or "Minis") for draft sessions or before a
        // title has been generated.
        let sessionTitle: String? = (titlePillSession?.title?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
        let canEditTitle = titlePillSession != nil

        // [NavTitleClip 2026-05-16] On iOS 26 the principal toolbar
        // container clipped the top of the title and the bottom of the
        // resolved-detail subtitle when a 3-line stack was used. Adding
        // a small top inset shifts the whole VStack downward into the
        // visible band; the toolbar happily renders it without
        // truncation. Legacy (iOS < 26) layout already used a -6 stack
        // spacing trick and doesn't need the inset.
        //
        // [NavTitleDescenderClip 2026-05-18] Tighten the outer VStack
        // from 0 to -2pt on iOS 26 so the three rows pack more closely
        // and free up vertical room for descenders ("g", "p", "y") on
        // the resolved-detail line (e.g. "Fake Hang 1" was clipping the
        // final "1" / "g" baseline at the navbar bottom). -2pt is the
        // sweet spot: overlap is invisible at 9pt body text but recovers
        // ~2pt of descender clearance below the third row.
        // [T-navbar-title-clip 2026-05-21] After shrinking the legacy
        // title to 13pt the stack was tall enough to clear the top of
        // the navbar but visually it now sat *too high* — the title
        // row clipped at the status-bar edge while the model-name row
        // had a tall empty gap below it before the navbar's bottom
        // separator. Root cause: SwiftUI doesn't strictly center the
        // `.principal` item on iOS 16-18; it baseline-aligns to the
        // navigation bar's title text baseline. Padding the OUTER
        // stack downward (`.padding(.top, …)` on the VStack itself)
        // pushes the whole title region down within the band without
        // changing its rendered height. Legacy-only — iOS 26 already
        // sits correctly in the liquid-glass band.
        // [T-navbar-title-model-gap 2026-07-18] Legacy spacing -8 → -3. The
        // 2026-05-20 tightening overlapped row 2 into the title's line box by
        // 8pt — more than the 13pt font's entire descender zone (~3.1pt), so
        // any title containing g/p/y/z visually fused with the model pill
        // (only descender-less titles like "Minis" hid it). -3 keeps a ~2pt
        // visible gap for descender titles. HEIGHT-NEUTRAL: the 5pt spent
        // here is reclaimed inside row 2 (provider-row bottom clearance
        // 4 → 1 and group vertical padding 3 → 2 on legacy), so the stack's
        // total height — the thing the May-18/19/20 clip saga fought — is
        // unchanged and the top-clip fix does not regress.
        return VStack(spacing: legacyLayout ? -3 : -2) {
            Button {
                if let s = titlePillSession { titlePillEditSession = s }
            } label: {
                // [T-navbar-title-size 2026-05-18] iOS 18 and below render
                // the principal toolbar in a tighter band than iOS 26's
                // liquid-glass navbar — long CJK titles (e.g. a
                // "Download and merge Twitter video" style CJK string)
                // overflowed at 16pt on iPhone Mini/SE and
                // wrapped under the trailing "…" button. Drop one point
                // on legacy iOS so they fit cleanly; keep the iOS 26
                // size unchanged.
                HStack(spacing: 6) {
                Text(sessionTitle ?? soulName)
                    // [T-navbar-title-size 2026-05-18 / -19 / -20] iOS 16-18
                    // principal toolbar is a fixed ~44pt band sitting just
                    // below the status bar with very little reserved padding.
                    // A 3-line title stack at 16pt/.caption2/9pt overflowed
                    // the band's top against the status-bar / Dynamic Island
                    // cutoff (a tall CJK glyph clipped its top, then "?"
                    // appeared because the glyph rect was outside the navbar
                    // viewport). Iterative tightening:
                    //   2026-05-18: 16 → 15pt + `padding(.top, 2)`
                    //   2026-05-19: 15 → 13.5pt + `minimumScaleFactor(0.85)`
                    //                 + `fixedSize(...)` + `padding(.top, 3)`
                    //   2026-05-20: 13.5 → 13pt + drop padding(.top) to 0 +
                    //                 outer VStack spacing -6 → -8. Earlier
                    //                 attempts to push the stack DOWN with
                    //                 more padding.top failed because SwiftUI
                    //                 vertically CENTERS the .principal item
                    //                 in the navbar — extra height clips
                    //                 BOTH top and bottom equally, not just
                    //                 the bottom. Net result: shrink the
                    //                 total stack height instead, so it
                    //                 naturally has breathing room above
                    //                 and below.
                    // iOS 26 path unchanged (16pt works inside liquid-glass).
                    .font(.system(size: legacyLayout ? 13 : 16, weight: .semibold))
                    .minimumScaleFactor(legacyLayout ? 0.85 : 1.0)
                    .foregroundStyle(ChatColors.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    // [NavTitleTopClip 2026-07-23] Was 4pt on iOS 26 to shove
                    // the title into the visible band, but combined with the
                    // now-centered 46pt frame it pushed the title's top past
                    // the clip line again. 4 → 2: the centered frame already
                    // positions the stack correctly, and 2pt keeps a little
                    // breathing room above the semibold cap height without
                    // re-introducing the top crop.
                    .padding(.top, legacyLayout ? 0 : 2)
                }
            }
            .buttonStyle(.plain)
            .disabled(!canEditTitle)

            // [T-navbar-group-provider-gap 2026-07-25] Legacy row gap 1 → -1:
            // on iOS 16-18 the provider·model line (row 2) sat flush against
            // the navbar band's bottom edge (field screenshot: group name and
            // row 2 had a visibly larger gap than row 2 had bottom clearance).
            // Tightening ONLY the group↔provider gap moves row 2 up inside
            // the band, giving the last line breathing room from the bottom.
            // -1 still leaves ~2pt visual space (caption2's descender zone +
            // the 9pt row's cap headroom); the calibrated title↔group overlap
            // (outer -3) and the group pill's vertical padding are untouched.
            // iOS 26 keeps spacing 1 — the liquid-glass band has no crowding.
            VStack(spacing: legacyLayout ? -1 : 1) {
                HStack(spacing: 4) {
                    Button {
                        showModelPicker = true
                    } label: {
                        HStack(spacing: 4) {
                            ThinkingOrb(
                                vm.isCompacting ? .weaving : (vm.isProcessing ? .working : .breathing),
                                size: .small,
                                diameter: 12,
                                speed: 0.65,
                                isPaused: !(vm.isProcessing || vm.isCompacting),
                                tint: isAuthed ? Color.green : Color.orange
                            )
                            .accessibilityHidden(true)
                            if isGroupBound {
                                Image(systemName: "square.stack.3d.up")
                                    .font(.system(size: 8))
                                    .foregroundStyle(ChatColors.tertiaryText)
                            }
                            Text(modelName)
                                .font(.caption2)
                                .foregroundStyle(ChatColors.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(ChatColors.tertiaryText)
                        }
                        .layoutPriority(-1)
                    }
                    .buttonStyle(.plain)
                    // [T-ios-voiceover-labels] This label is assembled from a
                    // status dot, an optional group glyph, the model name and a
                    // chevron. Left alone VoiceOver reads those as disconnected
                    // fragments ("square stack 3d up", "chevron down"), so
                    // combine the row into one element and state what it is.
                    // The connection state and group binding are carried as the
                    // VALUE rather than folded into the label, so VoiceOver
                    // keeps them distinguishable from the control's name.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Model", comment: "VoiceOver label for the model picker button"))
                    .accessibilityValue(Text(
                        isGroupBound
                            ? (isAuthed
                                ? AppLocalized("\(modelName), group, signed in", comment: "VoiceOver value: model picker, group-bound, authenticated")
                                : AppLocalized("\(modelName), group, not signed in", comment: "VoiceOver value: model picker, group-bound, not authenticated"))
                            : (isAuthed
                                ? AppLocalized("\(modelName), signed in", comment: "VoiceOver value: model picker, authenticated")
                                : AppLocalized("\(modelName), not signed in", comment: "VoiceOver value: model picker, not authenticated"))
                    ))
                    .accessibilityHint(Text("Opens the model picker", comment: "VoiceOver hint for the model picker button"))
                    .accessibilityAddTraits(.isButton)
                }

                if resolved != nil || quotaEntry != nil {
                    // Row 2: "provider · model" + the thinking-level badge as a
                    // SEPARATE tappable sibling (not nested in the model-picker
                    // Button) so the badge opens ThinkingLevelSheetView while the
                    // text still opens the model picker — mirroring how row 1's
                    // model-name Button and badge were laid out. The model name
                    // truncates first (layoutPriority(-1) + lineLimit(1)); the
                    // badge keeps its intrinsic size and always shows in full.
                    HStack(spacing: 4) {
                        // [T-codex-fast-mode] Circular-background ⚡ badge in
                        // front of the resolved model line (row 3) while Fast
                        // Mode is active (Codex OAuth only). User-requested
                        // placement: this row names the actual model; row 2
                        // may show a group name instead.
                        if codexFastModeEnabled && activeModelSupportsFastMode {
                            // Sized to the row's 9pt text cap height so the
                            // badge reads as an inline glyph, not a button.
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 9, height: 9)
                                .background(Circle().fill(Color.orange))
                                // Match the row text's descender clearance so
                                // the badge centers on the same visual band.
                                .padding(.bottom, legacyLayout ? 1 : 4)
                        }
                        if let detail = resolved {
                            Button {
                                showModelPicker = true
                            } label: {
                                Text("\(detail.providerLabel) · \(detail.modelName)")
                                    .font(.system(size: 9))
                                    .foregroundStyle(ChatColors.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    // [NavTitleClip 2026-05-16] Reserve clearance
                                    // under the resolved-detail line so the final
                                    // glyph descenders ("g","p","y") don't touch
                                    // the navbar's bottom safe-area cutoff on
                                    // iOS 26. 2 → 4pt: 2 wasn't enough when text
                                    // included descenders ("Fake Hang 1" clipped
                                    // the lowered "1" stroke).
                                    // [T-navbar-title-model-gap] Legacy needs only
                                    // 1pt — the 4pt clearance is an iOS 26
                                    // liquid-glass-band requirement; on 16-18 it
                                    // was pure height waste, now traded into the
                                    // title→model gap (see the outer VStack).
                                    .padding(.bottom, legacyLayout ? 1 : 4)
                                    // Force vertical sizing to fit the full
                                    // glyph including descender so the line's
                                    // own frame doesn't crop before the navbar
                                    // gets a chance to lay it out.
                                    .fixedSize(horizontal: false, vertical: true)
                                    .layoutPriority(-1)
                            }
                            .buttonStyle(.plain)
                        }
                        // Show the badge whenever thinking is enabled, and ALSO
                        // when it's Off but the active model supports deep
                        // thinking — the icon + "Off" pill is then a discoverable
                        // entry point for turning it on (tap opens the level
                        // sheet). The Off pill is gated on
                        // `currentModelSupportsReasoning` so non-reasoning models
                        // don't grow a dead toggle; an enabled level still shows
                        // unconditionally (user may have opted in on an
                        // unknown-capability model).
                        if !vm.availableThinkingLevels.isEmpty,
                           vm.currentThinkingLevel.isEnabled || vm.currentModelSupportsReasoning {
                            thinkingLevelBadge
                                .fixedSize()
                                // Match the model-name line's descender
                                // clearance so the badge sits on the same
                                // baseline band and isn't clipped at the
                                // navbar's bottom cutoff.
                                // [T-navbar-title-model-gap] Match the
                                // provider text's legacy clearance.
                                .padding(.bottom, legacyLayout ? 1 : 4)
                        }
                        if let entry = quotaEntry {
                            ModelQuotaMemberPill(instanceId: entry.providerInstanceId, modelId: entry.model.id) {
                                chatQuotaTarget = QuotaSheetTarget(id: entry.providerInstanceId)
                            }
                            .padding(.bottom, legacyLayout ? 1 : 4)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            // [T-navbar-title-model-gap] 3 → 2 on legacy: part of the
            // height-neutral trade that funds the wider title→model gap.
            .padding(.vertical, legacyLayout ? 2 : 3)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.red.opacity(0.35 * fallbackPulseOpacity))
            )
            .onChange(of: vm.fallbackTrigger) { _ in
                // 3× pulse: fade in then out, repeated 3 times
                fallbackPulseOpacity = 0
                withAnimation(MinisMotion.feedback) {
                    fallbackPulseOpacity = 1
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    withAnimation(MinisMotion.feedback) { fallbackPulseOpacity = 0 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    withAnimation(MinisMotion.feedback) { fallbackPulseOpacity = 1 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
                    withAnimation(MinisMotion.feedback) { fallbackPulseOpacity = 0 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    withAnimation(MinisMotion.feedback) { fallbackPulseOpacity = 1 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.75) {
                    withAnimation(MinisMotion.feedback) { fallbackPulseOpacity = 0 }
                }
            }
        }
        // [T-navbar-title-clip 2026-05-21] Nudge the whole legacy title
        // stack down so the first row clears the status-bar / Dynamic
        // Island band. iOS 16-18 baseline-aligns the `.principal` item
        // to the toolbar title baseline — adding top padding on the
        // OUTER stack shifts its rendered position downward without
        // resizing any individual row. iOS 26 leaves at 0 (liquid
        // glass centers correctly).
        .padding(.top, legacyLayout ? 6 : 0)
        // iOS 26+: fix height to match liquid-glass navbar; older OS: let it size naturally
        .modifier(NavTitleFrameModifier())
        // [T-navbar-title-fontsize] Lock the entire principal-toolbar
        // title stack to the standard (.large) Dynamic Type size. Users
        // with system / app font scaling cranked up were having the
        // model name + "provider · model" subtitle overflow the navbar
        // band and clip. The numeric sizes used above (16/.caption2/9)
        // still scale with Dynamic Type by default; clamping the
        // environment here freezes them at the design baseline without
        // having to rewrite every Text modifier individually.
        .dynamicTypeSize(.large)
        // Blur the title (and model/provider subtitle) while the session
        // is locked, mirroring the chat body's SessionLockGateOverlay.
        // `SessionLockStore.isVisuallyLocked` is the single source of
        // truth — the same helper drives the gate overlay and the chat
        // list row, so all three sites lock and unlock in lockstep.
        .blur(radius: titleIsVisuallyLocked ? 8 : 0)
        .allowsHitTesting(!titleIsVisuallyLocked)
        .animation(MinisMotion.feedback, value: titleIsVisuallyLocked)
    }

    @ViewBuilder
    private var thinkingLevelBadge: some View {
        let level = vm.currentThinkingLevel
        // Sits on nav-bar row 2 (the 9pt "provider · model" line). Kept a
        // touch smaller than that text (8pt / 6px icon) so it stays the most
        // compact label in the title and never larger than the "is thinking…"
        // intensity pill in the message list.
        //
        // Also rendered when the level is Off (reasoning-capable model with
        // thinking disabled): the pill then reads icon + "Off" as a tap target
        // for enabling deep thinking. Dim the icon in that state — matches the
        // 0.4 Off-row convention in ThinkingLevelSheetView.
        HStack(spacing: 2) {
            Image("ThinkingIcon")
                .resizable()
                .frame(width: 6, height: 6)
                .opacity(level.isEnabled ? 1.0 : 0.4)
            Text(level.displayName)
                .font(.system(size: 8, weight: .medium))
        }
        .foregroundStyle(ChatColors.secondaryText)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.secondary.opacity(0.10)))
        .onTapGesture {
            showThinkingLevelSheet = true
        }
        .sheet(isPresented: $showThinkingLevelSheet) {
            ThinkingLevelSheetView(
                currentLevel: level,
                availableLevels: vm.availableThinkingLevels,
                onSelect: { newLevel in
                    vm.setThinkingLevel(newLevel)
                    showThinkingLevelSheet = false
                }
            )
            .minisChatSheetSize(.medium)
        }
    }

    /// True when the current session's navbar title must render blurred —
    /// observed via `@ObservedObject lockStore` so toggles to the lock
    /// state push a re-render of the toolbar synchronously with the gate.
    private var titleIsVisuallyLocked: Bool {
        guard let sid = vm.sessionId, !sid.isEmpty else { return false }
        return lockStore.isVisuallyLocked(sid)
    }

    // MARK: - Session Title Snapshot

    private func refreshTitlePillSession() {
        pageEvents.requestTitleRefresh()
    }

    // MARK: - Kernel Boot Overlay

    @ViewBuilder
    private var kernelBootOverlay: some View {
        switch vm.kernelStatus {
        case .booting:
            ZStack {
                ChatColors.background
                    .ignoresSafeArea()
                VStack(spacing: 16) {
                    // Same three-dot language as SessionLoadingCard — this
                    // overlay can appear right after the loading card on a
                    // cold entry, so a system spinner here read as "the old
                    // spinner came back".
                    LoadingDotsView(dotSize: 9, color: ChatColors.secondaryText)
                        .frame(height: 20)
                    Text("Booting Kernel")
                        .font(.subheadline)
                        .foregroundStyle(ChatColors.secondaryText)
                }
            }
            .transition(.opacity)
        case .failed(let msg):
            ZStack {
                ChatColors.background
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            }
            .transition(.opacity)
        default:
            EmptyView()
        }
    }

    // MARK: - Error Banner

    private func errorBanner(_ error: String) -> some View {
        // [T-error-detail-visible issue #368] `.top` alignment and lineLimit(8),
        // was a centered HStack with lineLimit(2). The banner shows the same
        // composed string as the bubble error — a "⚠️ <model> (<instance>):
        // <reason>" line per attempted group entry, then the real upstream
        // description last — so two lines only ever showed the trail and clipped
        // the reason. With a multi-line body the icon and the dismiss button must
        // sit at the top rather than float against the vertical centre.
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            Button { vm.errorMessage = nil } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(ChatColors.secondaryText)
            }
            // [T-ios-voiceover-labels] Otherwise announced as "xmark".
            .accessibilityLabel(Text("Dismiss error", comment: "VoiceOver label for the button that dismisses the error banner"))
        }
        .contentShape(Rectangle())
        .onLongPressGesture {
            UIPasteboard.general.string = error
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.success)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.12))
    }

    #if DEBUG
    /// Build a JSON representation of the full agent conversation history and copy it.
    private func copySessionDataToClipboard() {
        Task {
            guard let sid = vm.sessionId else {
                UIPasteboard.general.string = "(no session)"
                return
            }
            let rawMessages = await ChatStore.shared.loadMessages(sessionId: sid)
            var entries: [[String: Any]] = []
            for msg in rawMessages {
                var partsJson: [[String: Any]] = []
                for part in msg.parts {
                    switch part {
                    case .text(let text):
                        partsJson.append(["type": "text", "text": text])
                    case .toolUse(let tu):
                        // Parse input JSON string back to dict for clean output
                        let inputObj = (try? JSONSerialization.jsonObject(
                            with: Data(tu.input.utf8))) ?? tu.input
                        partsJson.append(["type": "tool_use", "id": tu.toolUseId,
                                          "name": tu.name, "input": inputObj])
                    case .toolResult(let tr):
                        partsJson.append(["type": "tool_result", "tool_use_id": tr.toolUseId,
                                          "output": tr.output, "is_error": !tr.success])
                    case .mediaRef(let ref):
                        partsJson.append(["type": "media", "mime": ref.mimeType,
                                          "file": ref.originalFileName ?? ref.relativePath])
                    }
                }
                var entry: [String: Any] = [
                    "role": msg.role.rawValue,
                    "parts": partsJson,
                    "created": ISO8601DateFormatter().string(from: msg.createdAt)
                ]
                if let usage = msg.tokenUsage {
                    entry["usage"] = [
                        "input_tokens": usage.inputTokens,
                        "output_tokens": usage.outputTokens,
                        "cache_creation_tokens": usage.cacheCreationTokens,
                        "cache_read_tokens": usage.cacheReadTokens
                    ]
                }
                entries.append(entry)
            }
            if let data = try? JSONSerialization.data(withJSONObject: entries,
                                                      options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                UIPasteboard.general.string = str
            }
        }
    }
    #endif

    // MARK: - Messages

    private var messagesArea: some View {
        ZStack {
            if #available(iOS 16.0, *) {
            CollectionViewMessageListV3(
                vm: vm,
                inputFocused: inputFocused,
                onRetryMessage: { vm.retryFromMessage($0); vm.forceScrollToBottom.send() },
                onRetryLast: { vm.retry(); vm.forceScrollToBottom.send() },
                // [T-ios-assistant-header-open-soul] Routed through the same
                // handler every `minis://` link in the transcript uses, so the
                // identity row and an agent-authored
                // `[Soul](minis://settings/soul)` link land identically —
                // no second navigation path to keep in sync.
                onOpenSoulSettings: {
                    guard let url = URL(string: "minis://settings/soul") else { return }
                    _ = handleMinisURLTap(url)
                },
                onEdit: { [self] msgId in
                    vm.editMessage(msgId)
                    inputFocused = true
                },
                onDeleteFrom: { vm.deleteFromMessage($0) },
                onWithdraw: { vm.withdrawQueuedMessage($0) },
                onResume: { vm.resume(); vm.forceScrollToBottom.send() },
                onStop: { vm.stopCurrentCommand() },
                onBrowserTakeover: { vm.browserTakeoverActive = true },
                onTakeoverDone: { vm.resumeFromBrowserTakeover() },
                onCompact: { msgId in activeRootAlert = .compactAbove(msgId) },
                onRevertCompact: { Task { await vm.revertCompact() } },
                onForceSync: { [self] in
                    guard let sid = vm.sessionId else { return }
                    Task {
                        let count = await ChatStore.shared.forceSyncSession(sid)
                        if #available(iOS 17.0, *), count > 0 {
                            SyncCore.shared.scheduleSend(delay: 1)
                        }
                    }
                },
                onScreenshotImage: { image in
                    screenshotPreview = ChatScreenshotPreview(image: image)
                },
                maxContentWidth: maxContentWidth ?? 0,
                floatingBarHeight: floatingBarHeight,
                inputBarHeight: inputBarHeight,
                chatSearch: chatSearch,
                groupSoul: activeGroupSoul
            )
            } else {
                // [T-ios15-floating-preview-inset] The modern list receives the
                // measured `floatingBarHeight`, but this legacy transcript only
                // reserved room for the composer. When the floating tool preview
                // ("Minis 电脑" panel) was on screen it covered the newest
                // message, so the last bubble could only be read by scrolling.
                // Reserve both measured heights once, with 8pt clearance.
                // The inverted list keeps message spacing separate from its
                // tail spacer so the latest row sits just above the toolbar.
                MinisLegacyTranscript(
                    vm: vm,
                    bottomInset: inputBarHeight + floatingBarHeight + 8,
                    chatSearch: chatSearch,
                    groupSoul: activeGroupSoul,
                    navigationUnderlap: true,
                    navigationUnderlapHeight: legacyNavigationBarHeight,
                    pinsReplyStart: cached.legacyPinsReplyStart
                )
                .equatable()
                .ignoresSafeArea(.container, edges: .top)
            }
            // Empty-page overlay for tap-to-dismiss-keyboard.
            // Placed BEFORE the directory timeline in the ZStack so the
            // timeline can sit on top and receive its own taps (folder-card
            // arrow buttons). Taps that miss the timeline content fall
            // through to this background overlay.
            if vm.messages.isEmpty {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { inputFocused = false }
            }
            // Empty-chat onboarding tip: a single card explaining the
            // per-session vs cross-session /var/minis/ layout. Only shown
            // on a true draft (vm.sessionId == nil) — opening an existing
            // session would otherwise flash the card during the brief
            // window before its messages load. Returning users with any
            // prior chat skip the tip even on a fresh draft (so it's a
            // genuine first-launch hint).
            if vm.sessionId == nil
                && vm.messages.isEmpty
                && !vm.isLoadingSession
                && (totalSessionCount ?? Int.max) == 0 {
                EmptyChatDirectoryTimeline(onBrowse: { showFileBrowser = true })
                    .padding(.horizontal, 24)
            }
        }
        .overlay(alignment: .bottom) {
            // Open the overlay only when at least one button will actually
            // render — i.e. the gate is the OR of the two buttons' own
            // conditions. Otherwise an in-between state (e.g. far from top but
            // within one screen of the bottom, at rest) would mount an empty
            // VStack.
            if !vm.messages.isEmpty && !vm.isNearBottom {
                VStack(spacing: 10) {
                    // Up-button: walk back one user turn at a time. Visible when
                    // off the bottom AND there's still an earlier turn to jump to
                    // (isAtFirstTurn == false). Once the user has walked all the
                    // way up to the first turn, it hides — nothing further up.
                    if !vm.isAtFirstTurn {
                        Button {
                            vm.forceScrollToTop.send()
                        } label: {
                            // arrow.up.to.line: "jump to a top anchor" reads truer
                            // for the turn-walk / scroll-to-top action than a plain
                            // chevron, and distinguishes it from the down button's
                            // chevron.down. Available since iOS 16 (both our legacy
                            // and iOS 26 floors).
                            scrollFloatingButtonLabel("arrow.up.to.line")
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    // Scroll to bottom — ORIGINAL behavior: shown whenever not
                    // near the bottom (within the 20pt nearBottom threshold), so
                    // it appears as soon as you leave the bottom.
                    Button {
                        vm.forceScrollToBottom.send()
                    } label: {
                        scrollFloatingButtonLabel("chevron.down")
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                .padding(.trailing, 4)
                .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .padding(.bottom, inputBarHeight + (hasFloatingPreview ? 80 : 12))
                .animation(MinisMotion.transition, value: vm.isNearBottom)
                .animation(MinisMotion.transition, value: vm.isAtFirstTurn)
                .animation(MinisMotion.transition, value: hasFloatingPreview)
                // The capsule must not cover these floating scroll-jump buttons.
                .capsuleProtectedFrame("scrollButtons")
            }
        }
        // [T-browser-download-ux-v2] Floating download button — same visual
        // family as the scroll buttons, stacked ABOVE their slot (the scroll
        // group can show up to two 36pt buttons + spacing, so offset by 92pt)
        // so the two never overlap regardless of scroll state. Hidden while
        // the session has no download records.
        .overlay(alignment: .bottom) {
            BrowserDownloadFloatingButton(sessionId: vm.sessionId ?? "") {
                showDownloadsPanel = true
            }
            .padding(.trailing, 4)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            .padding(.bottom, inputBarHeight + (hasFloatingPreview ? 80 : 12) + 92)
            .animation(MinisMotion.transition, value: hasFloatingPreview)
            .capsuleProtectedFrame("downloadButton")
        }
    }

    /// Shared label style for the floating scroll buttons (up / down).
    /// Surface lives in `FloatingCircleButtonSurface` (glass on iOS 26+).
    private func scrollFloatingButtonLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(FloatingCircleButtonSurface.glyphStyle)
            .frame(width: 36, height: 36)
            .modifier(FloatingCircleButtonSurface())
    }

    // MARK: - Floating Tool Preview

    private func collectFloatingToolBlocks() -> [AssistantBlock] {
        return vm.messages
            .filter { $0.role == .assistant && !$0.isCompactedHistory }
            .flatMap { $0.blocks.filter { $0.toolStatus != nil } }
    }

    @ViewBuilder
    private var floatingToolPreview: some View {
        let allToolBlocks = collectFloatingToolBlocks()
        if !allToolBlocks.isEmpty {
            // [T-ios-crash-objectdestroy-composer-uaf] Capture `vm` itself, not
            // `self`: these closures are stored in FloatingToolBar, and a
            // captured AIChatView copy crashed in `destroy for FloatingToolBar`
            // (build 25, iOS 16.6).
            let vm = self.vm
            FloatingToolBar(toolBlocks: allToolBlocks, toolSnapshots: vm.toolSnapshots, browserPool: vm.browserTabPool, onBrowserTakeover: { [vm] in
                vm.browserTakeoverActive = true
            }, onTakeoverDone: { [vm] in
                vm.resumeFromBrowserTakeover()
            })
                .frame(maxWidth: maxContentWidth)
                .padding(.horizontal, 12)
                // [T-ios-geometry-observer-crash] onGeometryChange replaces the
                // GeometryReader+onAppear+onChange scaffold: writing state from
                // onChange(of: geo.*) inside the geometry-observer path re-drives
                // layout and trips a precondition on the iOS 18 async renderer
                // (ViewGraphGeometryObservers.needsUpdate SIGTRAP). The action
                // also fires with the initial value, covering the old onAppear.
                .minisOnGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newH in
                    floatingBarHeight = newH
                }
                .onDisappear {
                    floatingBarHeight = 0
                }
        }
    }

    /// Whether the floating tool preview is visible.
    private var hasAnyToolBlocks: Bool {
        vm.messages.contains(where: {
            $0.role == .assistant && !$0.isCompactedHistory && $0.blocks.contains { $0.toolStatus != nil }
        })
    }

    // MARK: - Floating Speech Button

    /// Floating read-replies player control (compact ↔ expanded capsule), shown
    /// only when read-replies is enabled.
    @ViewBuilder
    // The read-replies speech capsule is now a SINGLE app-root instance (mounted
    // in MinisApp beside AudioPiPCapsule) so it persists across chat → home. No
    // per-session copy is rendered here anymore.
    private var floatingSpeechButton: some View { EmptyView() }

    /// Height the floating scroll-jump button stack occupies right now (0 when
    /// hidden), used to lift the speech control so the two never overlap. Mirrors
    /// the visibility conditions of the jump-button overlay above.
    private var scrollJumpButtonsHeight: CGFloat {
        guard !vm.messages.isEmpty else { return 0 }
        // Up and down buttons now share one condition (!isNearBottom): both are
        // present together or both hidden.
        guard !vm.isNearBottom else { return 0 }
        // Sized for the TALLEST case (both buttons: 2×36 + 10 spacing = 82pt). The
        // control already rests +48pt above the buttons' baseline, so lift the
        // excess over that head start, plus a 10pt gap.
        let maxStack: CGFloat = 2 * 36 + 10
        return max(0, maxStack + 10 - 48)
    }

    // MARK: - Fork Banner (Read-Only Mode)

    #if DEBUG
    private var forkBanner: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Image(systemName: "eye")
                    .foregroundStyle(.secondary)
                Text("Read-only session from another device")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    guard let sid = sessionId, let devId = remoteDeviceId else { return }
                    Task {
                        if let forked = await SessionForkManager.shared.forkSession(
                            remoteSessionId: sid, remoteDeviceId: devId
                        ) {
                            // Navigate to the forked session
                            NotificationCenter.default.post(
                                name: .sessionDidCreate,
                                object: forked.id,
                                userInfo: ["navigate": true]
                            )
                        }
                    }
                } label: {
                    Label("Fork to Continue", systemImage: "arrow.branch")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
    }
    #endif

    // MARK: - Input Bar

    // MARK: - Drag & Drop Import

    /// Handle items dropped onto the chat from outside the app (Files, Photos, Safari, etc.).
    /// Handle a minis:// or http(s):// URL tap forwarded from a cell-level
    /// view. Routes deep links and opens the appropriate file preview sheet
    /// (state lives on AIChatView so sheet animations play correctly).
    /// Route a tap on a markdown-embedded image into a paged gallery covering
    /// **every** inline image in every assistant message in the current
    /// session, in chronological order. The tapped image determines only
    /// the starting page — the user can swipe freely across the whole
    /// conversation's image history. The `messageId` carried by the tap
    /// notification narrows the starting-index lookup so that duplicate
    /// `src` values in different messages still resolve to the right page.
    private var urlSignals: ChatURLSignals {
        ChatURLSignals(vm: vm, shareCoordinator: shareCoordinator, pageEvents: pageEvents,
            visible: $isChatViewVisible,
            safariURL: $safariURL,
            previewImageFile: $previewImageFile,
            previewVideoFile: $previewVideoFile,
            previewAudioFile: $previewAudioFile,
            previewMarkdownFile: $previewMarkdownFile,
            previewTextFile: $previewTextFile,
            previewHTMLFile: $previewHTMLFile,
            previewDocumentFile: $previewDocumentFile,
            shareFile: $shareFile,
            onMissingFile: { name in activeRootAlert = .missingFile(name) })
    }

    private func handleMinisURLTap(_ url: URL) -> OpenURLAction.Result {
        urlSignals.handleMinisURLTap(url)
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) {
        minisLogger.info("[Drop] handleDropProviders called with \(providers.count) provider(s)")
        for (index, provider) in providers.enumerated() {
            let types = provider.registeredTypeIdentifiers
            minisLogger.info("[Drop] provider[\(index)] types=\(types) suggestedName=\(provider.suggestedName ?? "nil")")

            // Determine if this provider represents a file (vs. inline text).
            let hasFileType = types.contains { id in
                guard let ut = UTType(id) else { return false }
                return ut.conforms(to: .fileURL) || ut.conforms(to: .image)
                    || ut.conforms(to: .movie) || ut.conforms(to: .pdf)
                    || (ut.conforms(to: .data) && !ut.conforms(to: .plainText))
            }
            let hasFileName = provider.suggestedName.map {
                !($0 as NSString).pathExtension.isEmpty
            } ?? false

            minisLogger.info("[Drop] provider[\(index)] hasFileType=\(hasFileType) hasFileName=\(hasFileName)")

            guard hasFileType || hasFileName else {
                minisLogger.info("[Drop] provider[\(index)] SKIPPED — no file type or filename")
                continue
            }

            // 1. File URL (most common on iPad — files, images, videos, documents)
            let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let canLoadImage = provider.canLoadObject(ofClass: UIImage.self)
            minisLogger.info("[Drop] provider[\(index)] hasFileURL=\(hasFileURL) canLoadImage=\(canLoadImage)")

            if hasFileURL {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, error in
                    if let error {
                        minisLogger.error("[Drop] provider[\(index)] loadItem fileURL error: \(error.localizedDescription)")
                        return
                    }
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else {
                        minisLogger.error("[Drop] provider[\(index)] loadItem fileURL failed to parse — item type: \(type(of: item))")
                        return
                    }
                    minisLogger.info("[Drop] provider[\(index)] fileURL loaded: \(url.path)")
                    DispatchQueue.main.async { vm.addFileAttachment(from: url) }
                }
                continue
            }
            // 2. Image not delivered as file URL (e.g. dragged from Photos)
            if canLoadImage {
                provider.loadObject(ofClass: UIImage.self) { item, error in
                    if let error {
                        minisLogger.error("[Drop] provider[\(index)] loadObject UIImage error: \(error.localizedDescription)")
                        return
                    }
                    guard let image = item as? UIImage else {
                        minisLogger.error("[Drop] provider[\(index)] loadObject UIImage returned nil")
                        return
                    }
                    minisLogger.info("[Drop] provider[\(index)] UIImage loaded: \(image.size)")
                    DispatchQueue.main.async { vm.addImageAttachment(image) }
                }
                continue
            }
            // 3. Any other file content — load via file representation
            if let contentType = types.first(where: { id in
                guard let ut = UTType(id) else { return false }
                return ut.conforms(to: .data)
            }) {
                minisLogger.info("[Drop] provider[\(index)] fallback loadFileRepresentation contentType=\(contentType)")
                provider.loadFileRepresentation(forTypeIdentifier: contentType) { url, error in
                    if let error {
                        minisLogger.error("[Drop] provider[\(index)] loadFileRepresentation error: \(error.localizedDescription)")
                        return
                    }
                    guard let url else {
                        minisLogger.error("[Drop] provider[\(index)] loadFileRepresentation returned nil URL")
                        return
                    }
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString.prefix(8) + "_" + url.lastPathComponent)
                    do {
                        try FileManager.default.copyItem(at: url, to: tmp)
                        minisLogger.info("[Drop] provider[\(index)] file copied to: \(tmp.path)")
                        DispatchQueue.main.async { vm.addFileAttachment(from: tmp) }
                    } catch {
                        minisLogger.error("[Drop] provider[\(index)] copyItem failed: \(error.localizedDescription)")
                    }
                }
                continue
            }
            minisLogger.info("[Drop] provider[\(index)] NO handler matched — dropped")
        }
    }

    /// Attachment "+" button.
    /// iOS 16's Menu has a vertical alignment bug inside HStack that causes it
    /// to sit higher than sibling buttons when the keyboard is up.
    /// Present a destination only after the attachment chooser is gone.
    private func presentPendingAttachmentDestination() {
        guard let destination = pendingAttachmentDestination else { return }
        pendingAttachmentDestination = nil
        switch destination {
        case .camera: showCamera = true
        case .photos: showPhotoPicker = true
        case .file: showDocumentPicker = true
        }
    }

    @ViewBuilder
    private var attachmentMenuButton: some View {
        // [T-ios-voiceover-labels] Labelled on the shared `icon` so both the
        // iOS 17 menu and earlier attachment buttons below
        // announce the same thing; otherwise VoiceOver reads "plus".
        let icon = Image(systemName: "plus")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(ChatColors.secondaryText)
            .frame(width: 34, height: 34)
            .accessibilityLabel(Text("Add attachment", comment: "VoiceOver label for the attachment button"))
            .background(ChatColors.inputIconBg)
            .clipShape(Circle())
            .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))

        if #available(iOS 17, *) {
            Menu {
                Button { showCamera = true } label: { Label("Take Photo", systemImage: "camera") }
                Button { showPhotoPicker = true } label: { Label("Choose Photos & Videos", systemImage: "photo.on.rectangle") }
                Button { showDocumentPicker = true } label: { Label("Add File", systemImage: "doc") }
            } label: {
                icon
            }
        } else {
            let button = Button { showAttachmentMenu = true } label: { icon }
            if #available(iOS 16, *) {
                button.sheet(isPresented: $showAttachmentMenu, onDismiss: presentPendingAttachmentDestination) {
                    attachmentChoices
                }
            } else {
                button.background {
                    CompactAttachmentPresenter(isPresented: $showAttachmentMenu, choices: attachmentChoices,
                                               onDismiss: presentPendingAttachmentDestination)
                        .frame(width: 0, height: 0)
                }
            }
        }
    }

    private var attachmentChoices: AttachmentChoiceSheet {
        AttachmentChoiceSheet(
            onCamera: {
                pendingAttachmentDestination = .camera
                showAttachmentMenu = false
            },
            onPhotos: {
                pendingAttachmentDestination = .photos
                showAttachmentMenu = false
            },
            onFile: {
                pendingAttachmentDestination = .file
                showAttachmentMenu = false
            },
            onCancel: { showAttachmentMenu = false }
        )
    }

    /// Opens the current chat workspace from the composer's compact toolbar.
    /// Uses the same 34pt circular treatment as the attachment and slash tools.
    private var workspaceFolderButton: some View {
        Button {
            showFileBrowser = true
        } label: {
            Image(systemName: "folder")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 34, height: 34)
                .background(ChatColors.inputIconBg)
                .clipShape(Circle())
                .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("打开工作区文件夹"))
        .accessibilityHint(Text("浏览当前会话的工作区文件"))
    }

    /// Move staged share content into another session, using the same tool-button
    /// footprint and surface as the workspace shortcut.
    private var moveToButton: some View {
        Button { showMoveToSheet = true } label: {
            Image(systemName: "arrow.right")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 34, height: 34)
                .background(ChatColors.inputIconBg)
                .clipShape(Circle())
                .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Move to…"))
    }

    private var shouldShowMoveToButton: Bool {
        if let receipt = draftUndo, receipt.transfer.sourceID != nil, canUndoMove(receipt) { return false }
        return hasMovableShareContent && !isReadOnly && vm.attachments.allSatisfy({ $0.loadState == .ready })
    }

    /// Bottom toolbar under the text field (+ / slash / workspace / mic / send).
    /// Returns AnyView to keep `inputBar`'s generic type compact; SwiftUI
    /// runtime demangle chokes on deep nested types otherwise.
    private var inputBottomRow: AnyView {
        let row = HStack(spacing: 12) {
            attachmentMenuButton
            slashMenuButton
            workspaceFolderButton
            if shouldShowMoveToButton {
                moveToButton
            }
            if vm.editingMessageIndex != nil { editExitButton }
            Spacer()
            // Mutually exclusive with editExitButton: while editing a past
            // message the exit capsule owns this row — showing both capsules
            // overflows the row and they render overlapped.
            if voiceInputActive, vm.editingMessageIndex == nil {
                readAloudToolbarToggle
                Spacer()
            }
            micButtonContainer
            sendButton
        }
        return AnyView(row)
    }

    /// [T-ios-de-voice-toolbar] Fixed controls in `inputBottomRow`: three 34pt
    /// leading buttons, the 34pt mic and the 34pt send button, plus five 12pt
    /// HStack gaps. The optional Move To icon contributes one more 34pt control
    /// and one gap; its width is deducted before deciding whether the read-aloud
    /// label fits, leaving all fixed button anchors unchanged.
    private static let readAloudRowFixedWidth: CGFloat = 34 * 5 + 12 * 5

    /// Free width below which the toggle drops its text and becomes icon-only.
    ///
    /// Measured, not guessed. Capsule width is icon(16) + spacing(5) + text +
    /// padding(20); at `minimumScaleFactor(0.75)` the shipped translations need
    /// 86pt (zh-Hans) to 161pt (fil), with German at 141pt and English 105pt.
    ///
    /// 130pt is the point where a mid-length label still reads comfortably.
    /// It is deliberately BELOW the longest string's 161pt: the gate is on
    /// available width, and between 130pt and a given string's own need the
    /// scale factor absorbs the difference — so a long label degrades by
    /// shrinking (readable) before it degrades by vanishing. Only when the row
    /// drops under 130pt, where even a short label would be cramped against
    /// the mic and send buttons, does the text go entirely.
    ///
    /// Effect per device (usable = width − 24 side padding − 184 fixed):
    /// 320pt SE → 112pt → icon-only (the reported German case);
    /// 375pt mini → 167pt, 393pt → 185pt, 430pt → 222pt → label kept.
    /// Showing Move To additionally consumes 46pt (icon plus its HStack gap).
    private static let readAloudLabelMinWidth: CGFloat = 130

    /// Whether the read-aloud toggle shows its text label.
    ///
    /// Width-driven rather than size-class or locale driven: the failure is
    /// "this particular string does not fit in this particular row", and a
    /// size class says nothing about string length. A locale allow-list would
    /// have to be revisited on every new translation.
    private var showReadAloudLabel: Bool {
        // On an unmeasured row, prefer icon-only while Move To is present so the
        // first frame cannot push or overlap the trailing controls.
        guard inputBottomRowWidth > 0 else { return !shouldShowMoveToButton }
        let moveToFootprint: CGFloat = shouldShowMoveToButton ? 34 + 12 : 0
        return inputBottomRowWidth - Self.readAloudRowFixedWidth - moveToFootprint
            >= Self.readAloudLabelMinWidth
    }

    /// "Read replies aloud" toggle shown centered in the toolbar during voice
    /// input (TTS on/off). Styled like the other secondary toolbar controls.
    private var readAloudToolbarToggle: some View {
        // Source of truth = vm.speakEnabled (also driven by the floating speaker's
        // tap-cycle / long-press-off), so this toggle reflects those changes too.
        // Three states, in lockstep with the global voice-output capsule:
        //  • disabled  (!isEnabled)        → gray, slashed speaker
        //  • muted     (isEnabled & muted) → accent, slashed speaker
        //  • active    (isEnabled & !muted)→ accent, wave speaker
        let on = voiceOutput.isEnabled
        let muted = voiceOutput.isMuted
        return Button {
            if on && !muted {
                // Active → mute (temporary silence, capsule stays visible).
                voiceOutput.isMuted = true
            } else if on && muted {
                // Muted → fully off (capsule hides).
                vm.speakEnabled = false
                VoiceOutputPreferences.isEnabled = false
            } else {
                // Off → turn on (resume last speed, un-muted).
                voiceOutput.isMuted = false
                vm.speakEnabled = true
                VoiceOutputPreferences.isEnabled = true
            }
        } label: {
            HStack(spacing: 5) {
                // Fixed-width icon slot so the size stays constant when the glyph
                // swaps between wave / slash.
                // [T-ios-voiceover-labels] The glyph only mirrors the on/off
                // state that the accessibilityValue below already announces,
                // and the row carries visible text — so it is pure decoration
                // for VoiceOver and would otherwise be read as
                // "speaker wave 2 fill".
                Image(systemName: (on && !muted) ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 12))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                // [T-ios-de-voice-toolbar] The label is the only part of this
                // row that may shrink, and past a point it disappears entirely,
                // leaving the speaker glyph as an icon-only control.
                //
                // Two stages because one is not enough: `minimumScaleFactor`
                // recovers ~25% of the width, which covers the mild cases
                // (fr/pl/tr on a 375pt screen) but not German at 320pt, where
                // the capsule needs 174pt against 112pt of free space. Rather
                // than let the text squash to an unreadable size, the label is
                // dropped below `readAloudLabelMinWidth` and the glyph — which
                // already carries the on/off/muted state — stands alone.
                if showReadAloudLabel {
                    Text("Read replies", comment: "Voice TTS toggle (compact)")
                        .font(.subheadline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .layoutPriority(-1)
                        .transition(.opacity)
                }
            }
            .foregroundStyle(on ? Color.accentColor : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(on ? Color.accentColor.opacity(0.15)
                                  : Color.secondary.opacity(0.10))
            )
        }
        .buttonStyle(.plain)
        // [T-ios-de-voice-toolbar] Name the control explicitly. It used to be
        // named implicitly by the visible Text, which is exactly what the
        // icon-only fallback removes — and the glyph beside it is
        // `accessibilityHidden`, so without this the button would announce as
        // unnamed on a narrow screen. Stating it unconditionally keeps the name
        // identical in both layouts rather than having it appear and disappear.
        .accessibilityLabel(Text("Read replies", comment: "Voice TTS toggle (compact)"))
        // [T-ios-voiceover-labels] State goes in the VALUE, not the label:
        // folding "on"/"off" into the label would lose VoiceOver's own
        // "on/off" semantics and make the control's name change as it toggles.
        // Muted is a third state the glyph distinguishes visually, so it is
        // announced too rather than being flattened into "on".
        .accessibilityValue(Text(
            on ? (muted
                    ? AppLocalized("On, muted", comment: "VoiceOver value for the read-replies toggle when enabled but muted")
                    : AppLocalized("On", comment: "VoiceOver value for the read-replies toggle when enabled"))
               : AppLocalized("Off", comment: "VoiceOver value for the read-replies toggle when disabled")
        ))
        .accessibilityHint(Text("Toggles reading replies aloud", comment: "VoiceOver hint for the read-replies toggle"))
    }

    /// `/` button that opens the slash command menu.
    private var slashMenuButton: some View {
        Button {
            if vm.showSlashMenu {
                vm.dismissSlashMenu()
            } else {
                vm.showSlashMenuOverInput()
                inputFocused = true
            }
        } label: {
            Text("/")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .italic()
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 34, height: 34)
                .background(ChatColors.inputIconBg)
                .clipShape(Circle())
                .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
    }

    /// "Exit Edit Mode" capsule shown while editing a past message.
    private var editExitButton: some View {
        Button {
            vm.cancelEdit()
        } label: {
            Text("Exit Edit Mode", comment: "Cancel message editing")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ChatColors.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ChatColors.inputIconBg)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
    }

    /// Speech language badge shown only while recording.
    private var languageBadgeButton: some View {
        Button {
            speechManager.showLanguagePicker = true
        } label: {
            Text(speechManager.languageLabel)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 34, height: 34)
                .background(ChatColors.inputIconBg)
                .clipShape(Circle())
                .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
        }
    }

    /// Mic button plus the attached language-picker sheet.
    private var micButtonContainer: some View {
        MicButton(speechManager: speechManager, inputFocused: $inputFocused, onTap: {
            if voiceInputActive {
                // Already in voice mode — the "T" button switches back to text.
                // [T-ios-voice-keyboard-text-carry] Keep the transcript: the
                // composer mirrors it, so clearing here would empty the input
                // box and lose the dictated text on the way back to keyboard.
                voiceVM.reset(clearTranscript: false)
                withAnimation(MinisMotion.layout) { voiceInputActive = false }
            } else {
                // Mark the composition as voice-assisted (committed to the
                // "voice" input-mode preference only at send time). Switch the
                // composer into inline voice mode — the single voice entry point.
                vm.voiceUsedInComposition = true
                // Switching text→voice opens the panel expanded this one time;
                // afterwards it resumes the remembered expand/compact state.
                VoiceModePreference.shared.enteredFromText = true
                withAnimation(MinisMotion.layout) { voiceInputActive = true }
            }
        }, isVoiceActive: voiceInputActive)
    }

    /// Send / Enqueue / Stop circular button.
    ///
    /// [T-ios-voiceover-labels] All three states are icon-only, and two of them
    /// (send / enqueue) use the SAME glyph, so without explicit labels
    /// VoiceOver reads "arrow up circle fill" for both and a blind user cannot
    /// tell what pressing it will do. Each branch therefore names its own
    /// action; the destructive one also carries a hint.
    /// [T-sub-agents-busy] Extracted into its own struct so it can observe
    /// `AgentJobRegistry` without adding another `@StateObject` to
    /// `AIChatView` — the same reason `SessionLockGateOverlay` was split out
    /// (this body's generic depth already blew iOS 26's metadata budget once).
    private var sendButton: some View {
        ChatSendButton(vm: vm,
                       canSend: canSend,
                       canEnqueue: canEnqueue,
                       onSend: { performSend() },
                       onEnqueue: { performEnqueue() })
    }

    /// Either the multi-line text field or the audio waveform, depending on
    /// whether speech recording is active. Returning `AnyView` erases the
    /// nested `PastableTextView` generic so SwiftUI's runtime type metadata
    /// decoder doesn't recurse past its stack limit (see crash 2026-04-17
    /// where `AIChatView.inputBar.getter` blew the stack via
    /// `__swift_instantiateConcreteTypeFromMangledNameV2`).
    @MainActor
    private func enablePetVoiceIfRequested() {
        guard isChatViewVisible, scenePhase == .active, remoteDeviceId == nil,
              AIChatViewModel.activeSessionId == sessionId,
              VoiceLaunchIntent.shared.wantsStart(sessionId: sessionId) else { return }
        vm.voiceUsedInComposition = true
        VoiceModePreference.shared.enteredFromText = true
        voiceInputActive = true
    }

    private var inputFieldOrWaveform: AnyView {
        let topPadding: CGFloat = (vm.attachments.isEmpty && vm.loadingVideoCount == 0) ? 16 : 11
        if voiceInputActive {
            return AnyView(
                // [voice-correction §6] Recent conversation turns, straight from the
                // already-loaded in-memory list (§12.1 forbids a DB query on this path),
                // budgeted by CorrectionContextBuilder.
                InlineVoiceInputView(
                    viewModel: voiceVM,
                    inputText: inputTextBinding,
                    launchSessionId: sessionId,
                    petLaunchReady: isChatViewVisible && !hasOverlayPresented && scenePhase != .background,
                    onPasteImage: { image in vm.addImageAttachment(image) },
                    onPasteFile: { url in vm.addFileAttachment(from: url) },
                    onPasteLongText: { text in vm.stashPastedText(text) },
                    conversationContext: { voiceCorrectionContext(from: vm.messages) },
                    // [T-ios-context-usage-hint] Same request the text composer
                    // gets; the voice panel renders it in its status line.
                    contextUsageHint: vm.contextUsageHint
                )
            )
        }
        if speechManager.state == .recording {
            // Transcript area grows with content up to a cap (~5 lines),
            // then scrolls internally. ScrollView is greedy in its scroll
            // axis, so we measure the Text's intrinsic height via a
            // GeometryReader preference and clamp the ScrollView frame to
            // min(measured, cap).
            let transcriptMaxHeight: CGFloat = 100
            let waveform = VStack(spacing: 6) {
                AudioWaveformView(levels: speechManager.audioLevels)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                if !speechManager.recognizedText.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            Text(speechManager.recognizedText)
                                .font(.subheadline)
                                .foregroundStyle(ChatColors.secondaryText)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .background(GeometryReader { geo in
                                    Color.clear.preference(key: TranscriptHeightKey.self, value: geo.size.height)
                                })
                                .id("transcriptTail")
                        }
                        .frame(height: min(max(transcriptHeight, 22), transcriptMaxHeight))
                        .onPreferenceChange(TranscriptHeightKey.self) { transcriptHeight = $0 }
                        .onReceive(speechManager.$recognizedText) { _ in
                            // Repeated recognition updates should not queue
                            // animations and re-layout the text every frame.
                            proxy.scrollTo("transcriptTail", anchor: .bottom)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, topPadding)
            .padding(.bottom, 10)
            return AnyView(waveform)
        }
        let field = PastableTextView(
            text: inputTextBinding,
            isFocused: $inputFocused,
            hasSelection: $inputHasSelection,
            isScrollable: $inputIsScrollable,
            isAtScrollBottom: $inputAtScrollBottom,
            // `String(localized:)` with an interpolation extracts the
            // `%@` form ("Message %@ (@ to mention files)") as the lookup
            // key in Localizable.xcstrings, so translators get one
            // parameterized entry per locale instead of one per soul name.
            placeholder: AppLocalized("Message \(soulName) (@ to mention files)"),
            // [T-ios-composer-placeholder-rotation] Feature hints cycled
            // while the composer sits empty. Same parameterized-`%@` rule as
            // the default above: the soul name is interpolated INTO the
            // localized key, never concatenated onto it, so each hint stays
            // one translatable entry rather than one per soul name.
            placeholderRotation: [
                AppLocalized("Try @ to mention files for \(soulName) to read"),
                AppLocalized("Type / for SKILLs and quick commands"),
                AppLocalized("Try dragging text into the chat to send it"),
                AppLocalized("Long-press anywhere in a reply to select and copy it all"),
                // Unlike the hints above, this one points at a Setting rather
                // than an in-composer gesture, and so takes no soul name — the
                // Return Key preference (Settings -> Appearance) is global.
                AppLocalized("Minis can make the Return key send or insert a newline"),
            ],
            // [T-ios-composer-placeholder-rotation] Rotate on the very first
            // focus too, but only when there is already a conversation to
            // apply the hints to. In an empty session the default ("Message
            // <soul>…") is the one line that tells a new user what the field
            // is for, so it stays put until they have actually sent something.
            placeholderRotatesOnFirstFocus: !vm.messages.isEmpty,
            // [T-ios-context-usage-hint] One request per finished turn; the
            // Coordinator debounces and shows it for a few seconds.
            contextUsageHint: vm.contextUsageHint ?? vm.contextUsage.map {
                ContextUsageHint.make(usage: $0, generation: -1)
            },
            // [T-ios-crash-objectdestroy-composer-uaf] Every stored closure
            // below captures ONLY a class reference (`vm`, `composerActions`),
            // never this view. Passing `handleReturnKey` & co. (instance
            // methods) or reading `vm` through `self` put a whole AIChatView
            // copy into each closure context; when SwiftUI's graph teardown
            // released it, the stale copy was destroyed after its @State boxes
            // were gone — `objectdestroy.NNTm` under `destroy for
            // PastableTextView` (build 25, iOS 16.0.3 / 17.3.1).
            onPasteImage: { [vm] image in vm.addImageAttachment(image) },
            onPasteFile: { [vm] url in vm.addFileAttachment(from: url) },
            // [T-paste-placeholder] Long pasted text stays inline: the vm
            // stashes it and the composer inserts the returned `[pasted#N]`.
            onPasteLongText: { [vm] text in vm.stashPastedText(text) },
            onReturnKey: { [composerActions] in _ = composerActions.send(.returnKey) },
            onArrowUp: { [composerActions] in composerActions.send(.arrowUp) },
            onArrowDown: { [composerActions] in composerActions.send(.arrowDown) },
            onTab: { [composerActions] in composerActions.send(.tab) },
            onCaretChange: { [composerActions] caret in _ = composerActions.send(.caret(caret)) },
            onSelectionReplace: { before, after in
                // [T-text-input-correction-source] Feed composer select-and-
                // replace edits into the SAME correction learner as voice
                // transcript fixes, tagged source=text_input. Fire-and-forget
                // off the keystroke path (design §12.2). The recorder applies
                // the phonetic-admission + consent gate, so a plain reword is
                // dropped and nothing is stored without opt-in. locale "zh" is
                // the only phonetic normalizer currently active; the composer
                // has no ASR language context, and a non-normalizable locale
                // would just be discarded downstream.
                Task.detached(priority: .utility) {
                    await VoiceCorrectionRecorder.shared.recordEdit(
                        before: before, after: after,
                        locale: "zh", source: "text_input")
                }
            },
            desiredCaret: vm.pendingCaret,
            // [T-ipad-composer-resize] Raise the text view's growth cap in
            // lockstep with the dragged frame, otherwise text would scroll at
            // 120pt inside a taller box and the extra space would be dead.
            maxHeightOverride: composerTextHeight
        )
        return AnyView(composerBody(field: field, topPadding: topPadding))
    }

    /// [T-ipad-composer-resize] Wraps the text field with its (optional) fixed
    /// height and the iPad drag handle.
    ///
    /// `.fixedSize(vertical:)` and an explicit `.frame(height:)` are mutually
    /// exclusive: fixedSize asks the view for its intrinsic height, which is
    /// exactly what we're overriding once the user has resized. So the two
    /// modes are separate branches rather than modifiers stacked on one view.
    private func composerBody(field: PastableTextView, topPadding: CGFloat) -> some View {
        Group {
            if let height = composerTextHeight {
                field.frame(height: height)
            } else {
                field.fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, topPadding)
        .padding(.bottom, 10)
        .overlay(alignment: .top) {
            if composerResizeEnabled { composerResizeHandle }
        }
    }

    /// The grab affordance. Dragging UP makes the composer taller, so the drag
    /// translation is negated. Double-tapping toggles between the two extremes.
    private var composerResizeHandle: some View {
        Capsule()
            .fill(ChatColors.secondaryText.opacity(0.35))
            .frame(width: 36, height: 5)
            .padding(.top, 4)
            .contentShape(Rectangle().inset(by: -12))  // enlarge the hit area
            // Order matters: the double-tap must be registered BEFORE the drag,
            // otherwise the drag (minimumDistance 2) claims the touch sequence
            // first and the second tap never forms.
            .onTapGesture(count: 2) { toggleComposerHeight() }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in composerDragOffset = -value.translation.height }
                    .onEnded { value in
                        let resolved = min(
                            max(currentComposerHeight - value.translation.height,
                                Self.composerDefaultHeight),
                            composerMaxHeight)
                        composerDragOffset = 0
                        persistComposerHeight(resolved)
                    }
            )
            .accessibilityLabel(AppLocalized("Resize input box"))
            .accessibilityHint(AppLocalized("Drag to resize, double tap to toggle"))
    }

    /// Double-tap: jump between the 50% cap and the default height. Anything
    /// short of the cap counts as "not expanded" and expands, so a partially
    /// dragged composer grows rather than collapsing unexpectedly.
    private func toggleComposerHeight() {
        let isExpanded = currentComposerHeight >= composerMaxHeight - 0.5
        withAnimation(MinisMotion.layout) {
            persistComposerHeight(isExpanded ? Self.composerDefaultHeight : composerMaxHeight)
        }
    }

    /// Store a resolved composer height as a screen fraction. Collapsing to the
    /// default clears the preference entirely, so the composer returns to
    /// content-driven sizing rather than being pinned at the default.
    private func persistComposerHeight(_ height: CGFloat) {
        composerHeightFraction = height <= Self.composerDefaultHeight + 0.5
            ? 0
            : height / UIScreen.main.bounds.height
    }

    /// The composer's height right now, used as the drag's starting point.
    private var currentComposerHeight: CGFloat {
        composerHeightFraction > 0
            ? min(max(UIScreen.main.bounds.height * composerHeightFraction,
                      Self.composerDefaultHeight), composerMaxHeight)
            : Self.composerDefaultHeight
    }

    // MARK: - Input keyboard handlers (extracted to avoid inflating the
    // generic type of `inputBar` past what Swift can demangle at runtime).

    /// [T-ios-crash-objectdestroy-composer-uaf] Point the composer's action
    /// relay at this view's handlers. The closure lives in the @State-held
    /// channel, not in PastableTextView's stored properties, so the child
    /// view never carries a copy of AIChatView.
    private func wireComposerActions() {
        composerActions.handler = { [self] action in
            switch action {
            case .returnKey: handleReturnKey(); return true
            case .arrowUp: return handleArrowUp()
            case .arrowDown: return handleArrowDown()
            case .tab: return handleTabKey()
            case .caret(let caret): handleCaretChange(caret); return true
            }
        }
    }

    private func handleReturnKey() {
        if vm.showMentionMenu && vm.executeSelectedMention() { return }
        if vm.showSlashMenu && vm.executeSelectedSlashCommand() { return }
        if canEnqueue { performEnqueue() }
        else if canSend { performSend() }
    }

    private func handleArrowUp() -> Bool {
        if vm.showMentionMenu { vm.mentionMenuUp(); return true }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuUp()
        return true
    }

    private func handleArrowDown() -> Bool {
        if vm.showMentionMenu { vm.mentionMenuDown(); return true }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuDown()
        return true
    }

    private func handleTabKey() -> Bool {
        if vm.showMentionMenu { return vm.executeSelectedMention() }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuAutocomplete()
        return true
    }

    private func handleCaretChange(_ caret: Int) {
        vm.inputCaret = caret
    }

    private var inputBar: some View {
        VStack(spacing: 0) {
            if vm.isSuspended {
                HStack(spacing: 8) {
                    ThinkingOrb(.connecting, size: .small, speed: 0.65, tint: .yellow)
                        .accessibilityHidden(true)
                    Text("Waiting for other tasks to complete...")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(Color.yellow.opacity(0.08))
            }

            VStack(spacing: 5) {
                // [T-paste-placeholder] Stashed long pastes referenced by the
                // draft. Removal also strips the literal from the input text.
                if !vm.pastedTexts.isEmpty {
                    PastedTextChipRow(pastedTexts: vm.pastedTexts) { id in
                        vm.removePastedText(id: id)
                    }
                }
                // Attachment preview chips — 3 per row
                if !vm.attachments.isEmpty || vm.loadingVideoCount > 0 {
                    ScrollView(.vertical, showsIndicators: true) {
                        inputAttachmentGrid
                            .background(GeometryReader { geo in
                                Color.clear.preference(key: AttachmentGridHeightKey.self, value: geo.size.height)
                            })
                    }
                    .frame(height: min(max(attachmentGridHeight, 96), 160))
                    .onPreferenceChange(AttachmentGridHeightKey.self) { attachmentGridHeight = $0 }
                    .padding(.top, 8)
                }

                inputFieldOrWaveform

                inputBottomRow
                    // [T-ios-de-voice-toolbar] Measure the row so the
                    // read-aloud toggle can decide whether its label fits.
                    // `onGeometryChange`, NOT a GeometryReader background —
                    // [T-ios-geometry-observer-crash] traced an async-renderer
                    // SIGTRAP to that scaffold, and this file already
                    // standardised on the observer for exactly that reason.
                    .minisOnGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { w in
                        guard w > 0, abs(w - inputBottomRowWidth) > 0.5 else { return }
                        inputBottomRowWidth = w
                    }
                    // Padding applied AFTER the observer, so the measured
                    // width is the row's own usable space and needs no
                    // constant subtracted back out of it.
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            .contentShape(RoundedRectangle(cornerRadius: 20))
            .onTapGesture { inputFocused = true }
            .onReceive(speechManager.$recognizedText) { [weak vm, speechManager, length = $lastRecognizedLength, visible = $isChatViewVisible] text in
                guard visible.wrappedValue, let vm else { return }
                guard speechManager.state == .recording || !text.isEmpty else { return }
                // Append only the new delta to preserve existing input text
                let newLength = text.count
                if newLength > length.wrappedValue {
                    let delta = String(text.dropFirst(length.wrappedValue))
                    vm.inputText += delta
                }
                length.wrappedValue = newLength
            }
            .overlay(alignment: .topTrailing) {
                if let receipt = draftUndo, receipt.transfer.sourceID != nil, canUndoMove(receipt) {
                    Button { undoMove(receipt) } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
            }
            .modifier(ComposerSurface())
            // [T-ios-context-usage-hint] Inner glow along the glass wall.
            // An overlay ABOVE the material (so the Liquid Glass backdrop
            // sampler never sees it) that clips itself to the same shape, so
            // it cannot spill past the outline (see ComposerContextGlow).
            .overlay {
                ComposerContextGlow(tier: vm.contextUsage?.tier ?? .normal)
            }
            // Siri-style flowing light band — outer, independent of context glow
            .overlay {
                SiriFlowBorder(
                    isProcessing: vm.isProcessing && siriFlowArmed
                )
            }
            .frame(maxWidth: maxContentWidth)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            // [T-ios-geometry-observer-crash] onGeometryChange replaces the
            // GeometryReader scaffold (async-renderer SIGTRAP — see the
            // floating-bar site). Fires with the initial value too, so the
            // old onAppear seeding AND its diagnostic log are preserved as
            // a single unified line.
            .minisOnGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                let newH = frame.size.height
                // [voice-inputbar-padding-zero] Guard against transient 0.
                guard newH > 0 else { return }

                // [T-voice-inputbar-cross-session-bleed] During session
                // transition animations, SwiftUI fires onGeometryChange for
                // BOTH the outgoing and incoming AIChatView. The outgoing
                // view's frame slides offscreen. Discard measurements from
                // offscreen views to prevent a stale cross-session height from
                // overwriting the correct one.
                //
                // [T-ipad-inputbar-height-zero] The test is "is this frame
                // horizontally inside the WINDOW", not "is its minX near zero".
                // The original form compared minX against ±25% of
                // UIScreen.main.bounds.width, which silently assumed the chat
                // pane starts at global x≈0 — true only on iPhone. In a split
                // view (iPad / Mac Catalyst with the sidebar open) the pane is
                // inset by the sidebar width, so minX is legitimately large,
                // EVERY measurement failed the guard, the leading-edge seed
                // never fired, and inputBarHeight stayed 0 forever. Since it is
                // the message list's bottom inset, the list reserved no space
                // and the last message was permanently stuck under the composer
                // — unable to scroll into view. Compare against the host
                // window's bounds (falling back to the screen) and accept any
                // frame that overlaps it horizontally: an outgoing view mid-
                // slide is pushed a full pane-width out and still fails, which
                // is the behaviour the guard was actually written for.
                // Measure the slide RELATIVE TO THE PANE, not to the screen. The
                // outgoing view is pushed by ~a full pane width, so its offset
                // from the settled x is huge; a genuine mid-animation frame of
                // the incoming view is only tens of points off. Keeping the same
                // ±25% ratio the original used reproduces the iPhone behaviour
                // exactly (there, pane == screen), while a sidebar-inset pane on
                // iPad / Mac now compares against its OWN left edge instead of
                // global x≈0 — which is what made every frame look "offscreen".
                let hostWindow = inputBarWindowBounds()
                let paneW = frame.width > 1 ? frame.width : hostWindow.width
                let tolerance = paneW * 0.25
                let onscreen = frame.minX >= hostWindow.minX - tolerance
                    && frame.maxX <= hostWindow.maxX + tolerance
                let bottomTolerance = max(24, hostWindow.height * 0.04)
                inputBarGeometry.latestInputBarAtBottom = onscreen
                    && abs(frame.maxY - hostWindow.maxY) <= bottomTolerance

                // [T-voice-inputbar-stale-height] Leading-edge first write,
                // trailing-edge thereafter. The FIRST non-zero height (session
                // open / initial composer layout) is applied synchronously so the
                // message list's bottom inset is correct on its first pass and it
                // snaps straight to the bottom — the pure-trailing debounce made
                // the list scroll once to a "fake bottom" (small/old height), then
                // again 300ms later when the real height landed ("scroll, pause,
                // scroll" on session open).
                // [T-voice-inputbar-anim-tail] Record the freshest ON-SCREEN
                // height BEFORE either commit path runs — both the seed's and the
                // debounce's settle-confirm read this, so it must already reflect
                // the current callback (writing it after the seed's `return`
                // would leave the confirm reading a stale/zero value).
                if onscreen { inputBarGeometry.latestInputBarFrameH = newH }
                // [T-voice-inputbar-collapse-selfheal] Liveness, recorded for
                // EVERY callback — an off-screen sample is still proof the host
                // is laying out, which is exactly what the health probe asks.
                inputBarGeometry.inputBarGeometryTick &+= 1
                inputBarGeometry.inputBarLastGeometryAt = CFAbsoluteTimeGetCurrent()

                // Sending dismisses the keyboard and clears the composer. Do
                // not show the Siri glow during that return animation: wait
                // until the composer is actually back at the window bottom,
                // then require one quiet geometry interval before arming it.
                if siriFlowPending && inputBarGeometry.latestInputBarAtBottom {
                    // The helper owns the trailing settle delay. A bottom
                    // sample here is enough to let the next callback refresh
                    // the quiet-window task without arming too early.
                    siriFlowArmTask?.cancel()
                    let candidateTick = inputBarGeometry.inputBarGeometryTick
                    siriFlowArmTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        guard !Task.isCancelled,
                              siriFlowPending,
                              inputBarGeometry.latestInputBarAtBottom,
                              inputBarGeometry.inputBarGeometryTick == candidateTick else { return }
                        siriFlowArmed = true
                        siriFlowPending = false
                        siriFlowArmTask = nil
                    }
                }

                if !didSeedInputBarHeight, onscreen {
                    didSeedInputBarHeight = true
                    inputBarGeometry.heightDebounce?.cancel()
                    inputBarHeight = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight seeded=\(newH) x=\(Int(frame.minX))")
                    // [T-inputbar-stale-across-reentry] The seed is applied
                    // SYNCHRONOUSLY (the message list needs a bottom inset on its
                    // very first pass, else it scrolls to a fake bottom). That
                    // means it can capture a mid-animation frame — the exact
                    // hazard the old code avoided by never re-arming the seed,
                    // at the cost of letting a stale height live forever. Keep
                    // the synchronous seed AND make it self-correcting: confirm
                    // against the freshest reported geometry once the panel's
                    // 280ms animation has provably finished. No new measurement
                    // is taken; we only re-read what onGeometryChange reported.
                    let voiceAtSeed = voiceInputActive
                    inputBarGeometry.heightDebounce = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 380_000_000)
                        guard !Task.isCancelled, voiceAtSeed == voiceInputActive else { return }
                        let settled = inputBarGeometry.latestInputBarFrameH
                        if settled > 0, abs(settled - newH) > 0.5 {
                            inputBarHeight = settled
                            AppLogger(category: "InputBarLayout").info("inputBarHeight SEED-CORRECTED \(newH)→\(settled) — seed had caught an animation frame")
                        }
                    }
                    return
                }
                // Subsequent changes debounce: onGeometryChange fires during
                // SwiftUI layout animation frames, sampling mid-transition
                // heights. If the height then stabilizes (e.g. compact voice
                // mode = fixed size), no further callback fires to correct it —
                // inputBarHeight gets stuck at the animation mid-frame value.
                // Wait 300ms (> animation duration 200ms) to capture the settled
                // post-animation value.
                guard onscreen else {
                    AppLogger(category: "InputBarLayout").info("inputBarHeight discarded=\(newH) offscreen x=\(Int(frame.minX))…\(Int(frame.maxX)) win=\(Int(hostWindow.minX))…\(Int(hostWindow.maxX))")
                    return
                }
                inputBarGeometry.heightDebounce?.cancel()
                let voiceAtCapture = voiceInputActive
                inputBarGeometry.heightDebounce = Task { @MainActor in
                    // [T-voice-inputbar-anim-tail] 380ms, not 300ms. The panel's
                    // expand/collapse and transcript-band animations are
                    // the 0.28s layout transition — the old 300ms window left
                    // only 20ms of margin (its comment claimed the animation was
                    // 200ms, which is stale), so the timer routinely expired
                    // while the panel was still moving and SwiftUI's final
                    // geometry callback had not landed yet.
                    try? await Task.sleep(nanoseconds: 380_000_000)
                    guard !Task.isCancelled else { return }
                    // [T-voice-inputbar-branch-swap] During rapid streaming
                    // re-renders, voiceInputActive can glitch for one frame,
                    // swapping the AnyView branch from InlineVoiceInputView
                    // to PastableTextView. The text view's height (~115pt)
                    // is wrong for the voice panel (~161pt compact). Discard
                    // if the branch flipped back by the time debounce fires.
                    if voiceAtCapture != voiceInputActive {
                        AppLogger(category: "InputBarLayout").info("inputBarHeight discarded=\(newH) branchSwap voice=\(voiceAtCapture)→\(voiceInputActive)")
                        return
                    }
                    // Commit the LATEST height, not the one that armed the timer.
                    let committed = inputBarGeometry.latestInputBarFrameH > 0 ? inputBarGeometry.latestInputBarFrameH : newH
                    inputBarHeight = committed
                    let armed = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight settled=\(committed) x=\(Int(frame.minX))\(abs(committed - armed) > 0.5 ? " (armedWith=\(armed), used latest)" : "")")

                    // [T-voice-inputbar-anim-tail] Settle-confirm. Even the
                    // latest recorded frame can be a tail sample if the final
                    // callback lands after this task wakes. Re-check once more
                    // after another animation-length beat and correct if the
                    // panel moved — this is the backstop that guarantees the
                    // bottom inset can never stay frozen on a transitional
                    // height, which is the bottom-gap symptom. No new
                    // measurement is taken: we only re-read what
                    // onGeometryChange already reported.
                    try? await Task.sleep(nanoseconds: 320_000_000)
                    guard !Task.isCancelled else { return }
                    guard voiceAtCapture == voiceInputActive else { return }
                    let settled = inputBarGeometry.latestInputBarFrameH
                    if settled > 0, abs(settled - committed) > 0.5 {
                        inputBarHeight = settled
                        AppLogger(category: "InputBarLayout").info("inputBarHeight CORRECTED \(committed)→\(settled) — commit had caught an animation-tail frame")
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                // Extracted into a named struct + AnyView-erased so the
                // overlay does not deepen `inputBar`'s already-fragile
                // generic chain. See crash 2026-04-17 (line ~1981): SwiftUI's
                // runtime type-metadata decoder recurses into every nested
                // modifier, and an inline `.overlay { HStack { Image...; Text
                // .padding.frame.background(Capsule).shadow.opacity } ...}`
                // blew the stack on `inputBottomRow.getter` during a swipe.
                SwipeToSendHint(progress: sendSwipeProgress,
                                armFraction: Self.kSendSwipeArmFraction,
                                location: sendSwipeLocation,
                                // While the agent is mid-stream the gesture
                                // queues the prompt instead of sending it,
                                // so the capsule advertises that — matches
                                // the send-button's send/enqueue toggle.
                                isEnqueue: vm.isProcessing && !canSend)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20, coordinateSpace: .local)
                    .onChanged { value in
                        // [T-ios-composer-swipe-send-at-bottom] While the inner
                        // scroll still owns the drag, keep the anchor cleared so
                        // that the instant it hands off (user reaches the bottom
                        // mid-drag) progress re-anchors HERE instead of counting
                        // the scrolling that came before.
                        guard !inputHasSelection, swipeToSendAllowed else {
                            sendSwipeAnchor = nil
                            return
                        }
                        // Priority in voice mode: component gestures > collapse/
                        // expand > swipe-to-send. The panel's own drags (collapse/
                        // expand, delete control) are handled inside the panel; the
                        // swipe-to-send only engages once the finger has been
                        // dragged ABOVE the input container (location.y < 0), i.e.
                        // out toward the message area — making it the lowest
                        // priority and never colliding with in-panel drags.
                        if voiceInputActive && value.location.y >= 0 {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let isVertical = abs(value.translation.height) > abs(value.translation.width)
                        guard isVertical, value.translation.height < 0 else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        // Empty input: no swipe-to-send hint. Keyboard
                        // activation (if collapsed) is handled in onEnded so
                        // we don't pop the keyboard during scroll-like drags.
                        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        guard hasText else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        // [T-ios-composer-swipe-send-at-bottom] Anchor progress
                        // at the hand-off point. For a plain short-text drag
                        // this is the drag origin (0) and behaves exactly as
                        // before; for a drag that first scrolled a long value to
                        // its end, it discards the scrolling part so only the
                        // EXTRA pull past the bottom counts toward sending.
                        if sendSwipeAnchor == nil { sendSwipeAnchor = value.translation.height }
                        let dragUp = -(value.translation.height - (sendSwipeAnchor ?? 0))
                        guard dragUp > 0 else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let newProgress = max(0, min(1, dragUp / Self.kSendSwipeThreshold))
                        // Haptic tick the first time we cross the arming
                        // fraction (0.8) — matches the capsule's full-opacity
                        // point so the cue and the release zone agree.
                        let arm = Self.kSendSwipeArmFraction
                        if newProgress >= arm && sendSwipeProgress < arm {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        }
                        sendSwipeProgress = newProgress
                        sendSwipeLocation = value.location
                    }
                    .onEnded { value in
                        // [T-ios-composer-swipe-send-at-bottom] Consume the
                        // hand-off anchor: whatever happens below, the next
                        // gesture must re-anchor from scratch.
                        let anchor = sendSwipeAnchor ?? 0
                        sendSwipeAnchor = nil
                        guard !inputHasSelection, swipeToSendAllowed else {
                            sendSwipeProgress = 0
                            return
                        }
                        // Voice mode: only a release dragged OUT of the input
                        // container (toward the message area) sends — in-panel
                        // drags belong to collapse/expand and the delete control.
                        //
                        // [T-voice-scroll-gesture-priority] This location test is
                        // also what already satisfies "scroll must win over
                        // swipe-to-send" inside the voice panel's transcript, in
                        // BOTH the editing and read-only modes: any drag whose
                        // release lands inside the input container (y >= 0) —
                        // which is every drag that stays within the transcript
                        // ScrollView — is rejected here before it can send. So a
                        // scroll gesture can never be reinterpreted as a send,
                        // and no separate isScrollable/at-bottom channel needs to
                        // be plumbed from the panel to this gesture. Send only
                        // engages once the finger has genuinely left the panel and
                        // moved up toward the message list, which is exactly the
                        // required behaviour.
                        if voiceInputActive && value.location.y >= 0 {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let isVertical = abs(value.translation.height) > abs(value.translation.width)
                        let endY = value.location.y
                        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        // Measure the send-relevant travel from the hand-off
                        // anchor, not the drag origin, so the scrolling portion
                        // of a scroll-then-pull drag doesn't read as a swipe-up.
                        let anchoredHeight = value.translation.height - anchor
                        let swipedUp = isVertical && anchoredHeight < 0
                        if swipedUp && hasText {
                            // Swipe-up release with text: send if past
                            // arming fraction (0.8). When the agent is
                            // mid-stream the request is queued instead —
                            // mirrors the send-button which falls back to
                            // performEnqueue while `vm.isProcessing` makes
                            // `canSend` false. Without this branch a long
                            // run blocked the swipe gesture entirely.
                            if sendSwipeProgress >= Self.kSendSwipeArmFraction {
                                // Match the tap/return-key precedence:
                                // when the agent is busy AND a queue slot
                                // is available, ENQUEUE first. Previously
                                // this branch checked `canSend` first —
                                // and `canSend = vm.isReady && hasText`
                                // doesn't consult `isProcessing`, so a
                                // busy run with text in the composer
                                // bypassed enqueue and started a fresh
                                // send that got dropped (T-drag-send-queue).
                                if canEnqueue {
                                    performEnqueue()
                                } else if canSend {
                                    performSend()
                                }
                            }
                            withAnimation(MinisMotion.feedback) {
                                sendSwipeProgress = 0
                            }
                        } else if swipedUp && !hasText && !inputFocused {
                            // Swipe-up release with empty input + collapsed
                            // keyboard -> activate the keyboard (enter input
                            // mode). If the keyboard is already up, do
                            // nothing so the gesture isn't misinterpreted.
                            inputFocused = true
                            sendSwipeProgress = 0
                        } else if isVertical && inputFocused && (endY > inputBarHeight || endY < 0) {
                            // Swipe-down (or out of bounds) while focused
                            // still dismisses the keyboard — unchanged.
                            inputFocused = false
                            sendSwipeProgress = 0
                        } else {
                            sendSwipeProgress = 0
                        }
                    }
            )
        }
        .background(alignment: .bottom) {
            // Paint the bottom gutter only. A full-height opaque fade behind
            // the rounded surface leaves the blur sampling mostly flat color.
            ChatColors.background
                .frame(height: 8)
                .ignoresSafeArea(.container, edges: .bottom)
                .allowsHitTesting(false)
        }
    }

    /// Single overlay containing whichever input popup is active (slash or
    /// `@`-mention). Kept in one overlay slot to avoid compounding SwiftUI
    /// generic types on the body, which previously caused a runtime
    /// type-metadata recursion crash.
    /// [T-slash-picker-constant-band] Fixed top reserve for the slash /
    /// mention popup. Dynamic Island + navbar + a comfortable visual
    /// gap below the title block. Using a constant beats reading
    /// `topSafeAreaInset` because that value reports the bare safe-area
    /// inset (status bar + Dynamic Island, ~59pt) and skips the
    /// principal-toolbar title — so any computation off it leaves the
    /// popup overlapping the title row. 260pt covers the worst case
    /// (iOS 18, 3-line custom titleView).
    private static let slashPickerTopReserve: CGFloat = 260
    private static let slashPickerBottomMargin: CGFloat = 16
    /// The slash menu fits the measured rows up to this four-row budget.
    /// The file-mention popup keeps the original constant viewport.
    private static let slashPickerRowHeight: CGFloat = 54
    private static let slashPickerVisibleRows: Int = 4
    // + top/bottom list inset (popupRowInset each side), so the selection
    // pill on the first / last row keeps the same gap to the card edge as
    // it has on the sides.
    private static let slashPickerFixedHeight: CGFloat =
        slashPickerRowHeight * CGFloat(slashPickerVisibleRows) + popupRowInset * 2

    @ViewBuilder
    private var inputPopupOverlay: some View {
        ZStack {
            if vm.showSlashMenu && !vm.filteredSlashCommands.isEmpty {
                popupOverlayContainer(onDismiss: { vm.dismissSlashMenu() }) {
                    slashCommandMenu
                }
            } else if vm.showMentionMenu {
                popupOverlayContainer(onDismiss: { vm.dismissMentionMenu() }) {
                    mentionMenu
                }
            }
        }
        // Single spring drives both popups' show/hide transitions. Short
        // snappy curve (~0.22s) — instant on `/` / `@` keypress with a
        // touch of overshoot to read as iOS 26-native.
        .animation(MinisMotion.layout, value: vm.showSlashMenu)
        .animation(MinisMotion.layout, value: vm.showMentionMenu)
    }

    /// [T-ipad-inputbar-height-zero] Bounds of the window hosting the chat, in
    /// the same GLOBAL space `onGeometryChange(.global)` reports.
    ///
    /// `UIScreen.main.bounds` is NOT a valid stand-in: under Mac Catalyst and in
    /// iPad multitasking the app's window is a sub-rect of the screen, and the
    /// chat pane is further inset by the sidebar — so screen-relative math
    /// misjudges a perfectly on-screen composer as offscreen. Falls back to the
    /// screen when no key window is available (early layout / previews).
    private func inputBarWindowBounds() -> CGRect {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let window else { return UIScreen.main.bounds }
        // SwiftUI's .global space is the window's own coordinate space, so the
        // window's bounds (origin .zero) — not its frame — is the right rect.
        return window.bounds
    }

    /// Shared transition modifier for the `/` and `@` popups. Layout (popup
    /// position relative to input bar top) is now driven by SwiftUI itself
    /// — popup sits as `.overlay(alignment: .bottom)` on a catcher view
    /// directly above the input bar, so the bottom edge of the popup is
    /// pinned to the input bar's top edge. No more `inputBarHeight` @State
    /// math, no more screen-bottom relative padding.
    ///
    /// What this container does:
    /// - Wraps `content()` with the slide-from-bottom + fade transition
    ///   so the popup shows / hides smoothly.
    /// - Sets `.frame(maxHeight: .infinity, alignment: .bottom)` so when
    ///   the catcher's frame is larger than the popup card, the card
    ///   stays bottom-aligned (matches input bar top).
    @ViewBuilder
    private func popupOverlayContainer<Content: View>(
        onDismiss: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            // .compositingGroup() flattens the popup card (chrome + ScrollView
            // + rows) into a single rendering layer BEFORE the transition
            // applies. Without this, SwiftUI animates each child view
            // independently — the text rows often appear instantly at their
            // final position while the chrome background slides up behind
            // them ("text shows first, card catches up"). Forcing a single
            // compositing pass makes the whole card move/fade as one unit.
            .compositingGroup()
            .transition(.asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .opacity
            ))
    }

    /// Slash command popup — matches FloatingToolBar width/radius/shadow, overlays on top of it.
    /// [T-slash-picker-scroll] Wrapped in ScrollView with a half-screen height
    /// cap so long command lists (skills + builtin actions) stay reachable
    /// even when their natural height would push the bottom rows behind the
    /// input bar / keyboard. Tap-outside dismiss lives in `inputPopupOverlay`.
    private var slashCommandMenu: some View {
        let commands = vm.filteredSlashCommands
        let estimate = Self.slashPickerRowHeight * CGFloat(min(commands.count, Self.slashPickerVisibleRows))
            + Self.popupRowInset * 2
        return InputBarPopupChrome(maxContentWidth: maxContentWidth) {
            MinisFittingScroll(limit: Self.slashPickerFixedHeight, estimate: estimate) {
                VStack(spacing: 0) {
                    ForEach(Array(commands.enumerated()), id: \.element.id) { index, cmd in
                        let isSelected = index == vm.slashMenuSelectedIndex
                        // [T-slash-picker-section-divider] Hairline between
                        // builtin commands and user-installed Skills so the
                        // two groups are visually distinct. Fires when this
                        // row is the first skill row in the list.
                        if cmd.isSkill && index > 0 && !commands[index - 1].isSkill {
                            Divider()
                                .padding(.horizontal, 12)
                                .padding(.vertical, 3)
                        }
                        if cmd.id == "thinking" {
                            let supported = vm.currentModelSupportsReasoning
                            SlashCommandRow(
                                cmd: cmd,
                                isSelected: isSelected,
                                memoryEnabled: vm.memoryEnabled,
                                thinkingLevel: vm.currentThinkingLevel,
                                thinkingSupported: supported,
                                availableLevels: vm.availableThinkingLevels,
                                onSetThinkingLevel: supported ? { level in
                                    vm.setThinkingLevel(level)
                                } : nil,
                                onToggleThinking: supported ? {
                                    let newLevel: ThinkingLevel = vm.currentThinkingLevel.isEnabled ? .off : .medium
                                    vm.setThinkingLevel(newLevel)
                                    vm.dismissSlashMenu()
                                } : nil
                            )
                            .background(SlashMenuRowHighlight(isSelected: isSelected))
                        } else {
                            Button {
                                vm.executeSlashCommand(cmd)
                            } label: {
                                SlashCommandRow(
                                    cmd: cmd,
                                    isSelected: isSelected,
                                    memoryEnabled: vm.memoryEnabled
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(SlashMenuButtonStyle(isSelected: isSelected))
                        }
                    }
                }
                .padding(Self.popupRowInset)
            }
            .id(commands.count)
            .minisVisibleScrollIndicators()
        }
    }

    /// `@` file-mention popup — mirrors slashCommandMenu styling.
    private var mentionMenu: some View {
        let rows = vm.filteredMentionEntries
        #if DEBUG
        let preview = rows.prefix(6).map { $0.basename }.joined(separator: ",")
        print("[MentionRender] mentionMenu body filter=\"\(vm.mentionFilter)\" rows.count=\(rows.count) first6=[\(preview)]")
        #endif
        return InputBarPopupChrome(maxContentWidth: maxContentWidth) {
            VStack(spacing: 0) {
                if rows.isEmpty {
                    // Lock empty-state height to slashPickerFixedHeight so
                    // the popup card stays the same size whether matches
                    // are present or not — otherwise it collapses to a
                    // single-line height and the visual top edge jumps
                    // toward the input bar, breaking position parity with
                    // the maximum height of the slash popup.
                    VStack {
                        HStack(spacing: 8) {
                            if FileMentionIndex.shared.isScanning {
                                ThinkingOrb(.searching, size: .small, diameter: 14, speed: 0.75)
                                    .accessibilityHidden(true)
                            }
                            Text(FileMentionIndex.shared.isScanning
                                 ? AppLocalized("Scanning files…")
                                 : AppLocalized("No matching files"))
                                .font(.system(size: 13))
                                .foregroundStyle(ChatColors.secondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        Spacer(minLength: 0)
                    }
                    .frame(height: Self.slashPickerFixedHeight)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                // The LazyVStack outer `.id(vm.mentionFilter)`
                                // forces a full re-create on every query change,
                                // which dodges any stale-row reuse pathology;
                                // inside, the per-row id can stay simple
                                // (positional index).
                                ForEach(Array(rows.enumerated()), id: \.offset) { index, entry in
                                    let isSelected = index == vm.mentionSelectedIndex
                                    Button {
                                        vm.selectMention(entry)
                                    } label: {
                                        MentionRow(entry: entry, isSelected: isSelected, query: vm.mentionFilter)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(SlashMenuButtonStyle(isSelected: isSelected))
                                    .id(index)
                                }
                            }
                            // Tag the LazyVStack with the current filter so
                            // SwiftUI throws away its layout state when the
                            // search query changes. Without this, the lazy
                            // stack sometimes reused stale body content keyed
                            // off the previous query (the `@codex showing
                            // mteam-hub` symptom).
                            .id(vm.mentionFilter)
                            .padding(Self.popupRowInset)
                        }
                        // [T-slash-picker-fixed-height] Match slash popup:
                        // exactly 4 rows tall, scrolls on overflow with the
                        // visible indicator above.
                        .minisVisibleScrollIndicators()
                        .frame(height: Self.slashPickerFixedHeight)
                        .onChange(of: vm.mentionSelectedIndex) { newIndex in
                            guard newIndex >= 0, newIndex < rows.count else { return }
                            withAnimation(MinisMotion.feedback) {
                                proxy.scrollTo(newIndex, anchor: .center)
                            }
                        }
                    }
                    if FileMentionIndex.shared.isScanning {
                        HStack(spacing: 6) {
                            ThinkingOrb(.searching, size: .small, diameter: 12, speed: 0.75)
                                .accessibilityHidden(true)
                            Text("Scanning more locations…")
                                .font(.system(size: 11))
                                .foregroundStyle(ChatColors.secondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    /// Shared chrome wrapper for the `/` and `@` input-bar popups — locks
    /// the visual styling (material, continuous rounded corners, edge,
    /// shadow, width clamp via `maxWidth`, 12pt horizontal inset) so the two
    /// pickers stay pixel-identical. The caller supplies the content
    /// (ScrollView, LazyVStack, etc.) and owns its own height. We
    /// deliberately do NOT wrap the content in a ScrollView here because the
    /// two pickers want different scroll reader / lazy semantics — chrome
    /// only.
    ///
    /// iOS 26+: system Liquid Glass (`glassEffect(.regular, in:)`), the same
    /// material the composer (`ComposerSurface`) and FloatingToolBar use, so
    /// the popup reads as part of that surface family. No hand-rolled shadow
    /// or stroke on this path — the material draws its own edge highlight
    /// and lift, and stacking extra ones reads as a dark halo.
    ///
    /// Below iOS 26: `.regularMaterial` blur (thick enough that the chat
    /// underneath never fights the row text) plus a hairline edge highlight
    /// and a soft two-layer shadow, approximating the glass look.
    ///
    /// The material is painted INTO the rounded shape rather than as a
    /// rectangular `.background` + `.clipShape` pair — see the
    /// [T-popup-white-patch] note on `ComposerSurface`.
    private struct InputBarPopupChrome<Content: View>: View {
        let maxContentWidth: CGFloat?
        @ViewBuilder let content: () -> Content

        static var shape: RoundedRectangle {
            RoundedRectangle(cornerRadius: AIChatView.popupCornerRadius, style: .continuous)
        }

        var body: some View {
            content()
                .frame(maxWidth: .infinity)
                .modifier(InputBarPopupSurface(shape: Self.shape))
                .frame(maxWidth: maxContentWidth)
                .padding(.horizontal, 12)
        }
    }

    private struct InputBarPopupSurface: ViewModifier {
        let shape: RoundedRectangle

        func body(content: Content) -> some View {
            if #available(iOS 26.0, *) {
                content
                    .glassEffect(.regular, in: shape)
                    .clipShape(shape)
            } else {
                content
                    .background(.regularMaterial, in: shape)
                    .clipShape(shape)
                    .overlay(
                        shape.strokeBorder(Self.edgeHighlight, lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(0.06), radius: 2, x: 0, y: 1)
                    .shadow(color: Self.ambientShadow, radius: 18, x: 0, y: 8)
            }
        }

        /// Bright hairline in dark mode (glass rim), faint dark line in light
        /// mode where a white rim would vanish.
        private static let edgeHighlight = Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1, alpha: 0.14)
                : UIColor(white: 0, alpha: 0.08)
        })
        private static let ambientShadow = Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0, alpha: 0.45)
                : UIColor(white: 0, alpha: 0.12)
        })
    }

    /// A single row in the file-mention menu.
    private struct MentionRow: View {
        let entry: FileMentionEntry
        let isSelected: Bool
        let query: String

        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : ChatColors.secondaryText)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.basename)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isSelected ? Color.white : ChatColors.primaryText)
                        .lineLimit(1)
                    Text(entry.displayPath)
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.75) : ChatColors.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Text(entry.mountName ?? entry.scope.displayLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : ChatColors.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            isSelected
                            ? Color.white.opacity(0.2)
                            : Color.primary.opacity(0.07)
                        )
                    )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }

        private var iconName: String {
            if entry.isDirectory { return "folder" }
            switch entry.scope {
            case .workspace:   return "doc.text"
            case .attachments: return "paperclip"
            case .shared:      return "folder.badge.person.crop"
            case .skills:      return "sparkles"
            case .memory:      return "brain.head.profile"
            case .mount:       return "externaldrive"
            }
        }
    }

    /// Attachment grid extracted to help the Swift type-checker.
    @ViewBuilder
    private var inputAttachmentGrid: some View {
        InputAttachmentGridView(
            attachments: vm.attachments,
            loadingVideoCount: vm.loadingVideoCount,
            onRemove: { attachment in vm.removeAttachment(attachment) },
            onMove: { fromID, toID in
                withAnimation(MinisMotion.layout) {
                    vm.moveAttachment(fromID: fromID, toID: toID)
                }
            }
        )
    }

    /// Button style for slash / mention menu items. The keyboard-selected
    /// row gets an accent pill inset from the card edge (iOS context-menu
    /// style); a finger press on an unselected row gets a neutral wash, since
    /// its text is not switched to white and would be unreadable on accent.
    private struct SlashMenuButtonStyle: ButtonStyle {
        let isSelected: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(SlashMenuRowHighlight(isSelected: isSelected, isPressed: configuration.isPressed))
        }
    }

    /// Row highlight shared by button rows and the non-button `/thinking` row.
    private struct SlashMenuRowHighlight: View {
        let isSelected: Bool
        var isPressed: Bool = false

        var body: some View {
            // Concentric with the card: inner radius = outer radius - inset,
            // so the gap stays even around the pill's corners too.
            RoundedRectangle(
                cornerRadius: AIChatView.popupCornerRadius - AIChatView.popupRowInset,
                style: .continuous
            )
                .fill(fill)
        }

        private var fill: Color {
            if isSelected { return Color.accentColor }
            if isPressed { return Color.primary.opacity(0.08) }
            return Color.clear
        }
    }

    /// Inset between the popup card edge and the row highlight pills, on all
    /// four sides (the top/bottom share is reserved in slashPickerFixedHeight).
    fileprivate static let popupRowInset: CGFloat = 6
    /// Corner radius of the `/` and `@` popup card.
    fileprivate static let popupCornerRadius: CGFloat = 20

    /// Single row in the slash command menu.
    private struct SlashCommandRow: View {
        let cmd: AIChatViewModel.SlashCommand
        let isSelected: Bool
        let memoryEnabled: Bool
        var thinkingLevel: ThinkingLevel = .off
        var thinkingSupported: Bool = true
        var availableLevels: [ThinkingLevel] = ThinkingLevel.allCases
        var onSetThinkingLevel: ((ThinkingLevel) -> Void)?
        var onToggleThinking: (() -> Void)?

        var body: some View {
            HStack(spacing: 8) {
                // Label area — tap to toggle thinking on/off and dismiss
                HStack(spacing: 10) {
                    Group {
                        if cmd.id == "thinking" {
                            Image("ThinkingIcon")
                                .resizable()
                                .frame(width: 16, height: 16)
                        } else {
                            Image(systemName: cmd.icon)
                                .font(.system(size: 15, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                        }
                    }
                    .foregroundStyle(thinkingIconColor)
                    .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        let isThinkingActive = cmd.id == "thinking" && thinkingLevel.isEnabled && thinkingSupported
                        let titleColor: Color = isThinkingActive
                            ? .blue : (isSelected ? .white : ChatColors.primaryText)
                        let subtitleText = (cmd.id == "thinking" && !thinkingSupported)
                            ? AppLocalized("Not supported by current model")
                            : cmd.subtitle
                        let subtitleColor: Color = (cmd.id == "thinking" && !thinkingSupported)
                            ? .secondary
                            : (isThinkingActive ? .blue.opacity(0.7) : (isSelected ? .white.opacity(0.7) : ChatColors.secondaryText))
                        // [T-slash-picker-product-rules] Title + subtitle
                        // each clamped to a single line. Long skill names
                        // and descriptions used to wrap and pump the row
                        // height past 60pt, which then snowballed into a
                        // multi-screen picker.
                        Text("/\(cmd.title.lowercased())")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(titleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundStyle(subtitleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .allowsHitTesting(cmd.id == "thinking")
                .onTapGesture { onToggleThinking?() }
                if cmd.id == "memory" {
                    // [T-ios-voiceover-labels] Status glyph, not a control:
                    // give it the on/off meaning in words instead of letting
                    // VoiceOver read "checkmark circle fill" / "slash circle".
                    Image(systemName: memoryEnabled ? "checkmark.circle.fill" : "slash.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(memoryEnabled ? (isSelected ? .white : .green) : (isSelected ? .white.opacity(0.6) : .secondary))
                        .accessibilityLabel(Text(
                            memoryEnabled
                                ? AppLocalized("Memory on", comment: "VoiceOver label for the memory status icon when enabled")
                                : AppLocalized("Memory off", comment: "VoiceOver label for the memory status icon when disabled")
                        ))
                }
                if cmd.id == "thinking" && thinkingSupported {
                    thinkingLevelPicker
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
        }

        private var thinkingIconColor: Color {
            guard cmd.id == "thinking" else {
                return isSelected ? .white.opacity(0.8) : ChatColors.secondaryText
            }
            if !thinkingSupported { return .secondary }
            return thinkingLevel.isEnabled ? .blue : (isSelected ? .white.opacity(0.8) : ChatColors.secondaryText)
        }

        private var thinkingLevelPicker: some View {
            let maxAvailable = availableLevels.last
            let isClamped = thinkingLevel.isEnabled && maxAvailable != nil && thinkingLevel > (maxAvailable ?? thinkingLevel)

            return HStack(spacing: 2) {
                ForEach(availableLevels, id: \.self) { level in
                    let isExactMatch = thinkingLevel == level
                    let isClampedHighlight = isClamped && level == maxAvailable
                    let isHighlighted = isExactMatch || isClampedHighlight

                    HStack(spacing: 1) {
                        Text(level.displayName)
                            .font(.system(size: 11, weight: isHighlighted ? .semibold : .medium))
                            .lineLimit(1)
                        if isClampedHighlight {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 8, weight: .bold))
                        }
                    }
                    .foregroundStyle(isHighlighted ? .white : (isSelected ? .white.opacity(0.75) : .secondary))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isHighlighted
                                    ? (isClampedHighlight
                                        ? Color.orange.opacity(0.85)
                                        : Color.blue)
                                    : Color.clear
                            )
                            .shadow(color: isHighlighted ? Color.black.opacity(0.15) : .clear, radius: 1.5, x: 0, y: 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { onSetThinkingLevel?(isHighlighted ? .off : level) }
                    .id(level)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.white.opacity(0.18) : Color.primary.opacity(0.07))
            )
        }
    }

    private var canSend: Bool {
        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = vm.isReady
        // [T-ios-photo-pick-placeholder] Block sending while any picked photo is
        // still loading. Only count `.ready` attachments as sendable content, so
        // a composer holding ONLY failed/loading chips (and no text) can't send.
        let hasReadyAttachment = vm.attachments.contains { $0.loadState == .ready }
        return ready && !vm.hasLoadingAttachments && (hasText || hasReadyAttachment)
    }

    private var canEnqueue: Bool {
        vm.isProcessing && !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the composer actually holds something worth moving to another
    /// session — non-blank text or at least one attachment. Gates the
    /// "Move to…" pill so it never appears over an empty composer.
    private var hasMovableShareContent: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !vm.attachments.isEmpty
    }

    /// Hide the glow immediately when sending starts. Re-arm it only after a
    /// full keyboard/composer settle window and a bottom-aligned geometry sample.
    private func disarmSiriFlowUntilComposerSettles() {
        siriFlowArmTask?.cancel()
        siriFlowPending = true
        siriFlowArmed = false
        // Invalidate any pre-send bottom sample. A fresh geometry callback
        // after dismissal must prove that the composer has returned.
        inputBarGeometry.latestInputBarAtBottom = false
        siriFlowArmTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, siriFlowPending else { return }
            guard inputBarGeometry.latestInputBarAtBottom else {
                siriFlowArmTask = nil
                return
            }
            siriFlowArmed = true
            siriFlowPending = false
            siriFlowArmTask = nil
        }
    }

    private func performEnqueue() {
        // Dismiss the software keyboard on enqueue. With a hardware keyboard,
        // keep focus so the user can continue typing the next candidate.
        if GCKeyboard.coalesced == nil {
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        vm.forceScrollToBottom.send()
        disarmSiriFlowUntilComposerSettles()
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        vm.enqueuePrompt()
        // [inline-voice] Enqueue consumed the text — clear the voice transcript
        // too, otherwise it lingers in the panel (the "residual after swipe-send"
        // bug). performSend already does this; the enqueue path (taken while the
        // agent is processing) was missing it.
        if voiceInputActive {
            voiceVM.clearAndRearm()
        }
    }

    /// Dismiss keyboard (commit dictation/marked text) before sending.
    private func performSend() {
        // Intercept slash commands — execute instead of sending to LLM
        if vm.tryExecuteInputAsSlashCommand() { return }

        minisLogger.info("🔑DRAFT performSend vm=\(vm.vmInstanceId) vm.sessionId=\(vm.sessionId ?? "nil") draftId=\(draftId ?? "nil") inputText='\(String(vm.inputText.prefix(50)))' isProcessing=\(vm.isProcessing)")
        // Keep SwiftUI focus when a hardware keyboard is connected — dropping
        // it would force the user to tap the field again before typing the
        // next message. With only the software keyboard, clear focus and
        // dismiss it so the @FocusState binding stays in sync.
        let hasHardwareKeyboard = GCKeyboard.coalesced != nil
        if !hasHardwareKeyboard {
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        // User actively sending — force scroll-to-bottom so the response scrolls into view.
        // The glow stays off until geometry confirms the composer has returned to bottom.
        vm.forceScrollToBottom.send()
        disarmSiriFlowUntilComposerSettles()
        // Stop recording and clear recognized text so it doesn't linger after send
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        hasInjectedShareContent = false
        // Send FIRST while inputText still holds the recognized text. Clearing the
        // voice transcript here (clearAndRearm) mirrors "" into inputText via the
        // onChange binding, so doing it before send() left send() with empty text
        // → "send() GUARD FAILED" and nothing was sent. send() consumes and clears
        // inputText itself; we re-arm voice listening only AFTER it has run.
        vm.send()
        // [inline-voice] Stay in voice mode after sending — clear the recognized
        // text and re-arm listening for the next utterance (close with ✕).
        if voiceInputActive {
            voiceVM.clearAndRearm()
        }
    }

    /// Whether the floating tool preview is visible.
    private var hasFloatingPreview: Bool {
        hasAnyToolBlocks
    }

    /// Max content width — unconstrained in compact (portrait iPhone),
    /// capped in regular (landscape / iPad) for readability.
    private var maxContentWidth: CGFloat? {
        hSizeClass == .regular ? 900 : nil
    }

}

// MARK: - Composer Surface

/// Circular surface for the small floating buttons over the message list
/// (scroll up / down, browser downloads).
///
/// iOS 26+: interactive Liquid Glass circle, matching the glass nav-bar
/// buttons. No hand-rolled stroke or shadow — the material draws its own edge
/// and lift, and stacking the old ones reads as a dark halo (FAB finding).
/// `contentShape(Circle())` is required: `.glassEffect` draws a material but
/// contributes no hit-testable shape, so without it only the glyph's pixels
/// would take taps (see [T-fab-glass-contextmenu-regression]).
///
/// Below iOS 26 the original disc is kept byte-for-byte. The light-mode
/// defaults are the [T-ios-scrollbtn-invisible-lightmode] values: a
/// half-transparent white disc was invisible over plain reply text, so the
/// fill is near-opaque with a readable border and shadow. Callers with their
/// own historical values pass them in.
struct FloatingCircleButtonSurface: ViewModifier {
    var legacyLightOpacity: Double = 0.92
    var legacyStrokeOpacity: Double = 0.35
    var legacyShadowOpacity: Double = 0.18
    var legacyShadowRadius: CGFloat = 5

    @Environment(\.colorScheme) private var colorScheme

    /// Glyph style for icons on this surface. Inside a default-styled Button
    /// both resolve against the button tint (accent): `.secondary` is a faded
    /// accent that washes out against the glass material, `.primary` is the
    /// full-strength accent, which stays readable (verified on device).
    /// Sub-26 keeps the original `.secondary` over its opaque disc.
    static var glyphStyle: HierarchicalShapeStyle {
        if #available(iOS 26.0, *) { return .primary }
        return .secondary
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        } else {
            content
                .background {
                    Color(.systemBackground)
                        .opacity(colorScheme == .dark ? 0.8 : legacyLightOpacity)
                        .clipShape(Circle())
                }
                .overlay(Circle().stroke(Color.gray.opacity(legacyStrokeOpacity), lineWidth: 0.5))
                .shadow(color: .black.opacity(legacyShadowOpacity), radius: legacyShadowRadius, y: 2)
        }
    }
}

/// Background + shadow for the composer's outer rounded container.
///
/// **[T-popup-white-patch 7a0e3d62] — the invariant both branches must keep.**
/// The fill is painted INSIDE a rounded shape, never as a rectangular
/// `.background(color)` + `.clipShape(...)` pair. With that older pairing the
/// host CALayer carried a rectangular backing colour which the system
/// text-selection / edit-menu pop animation snapshotted *before* SwiftUI's mask
/// applied, flashing a square of colour around the rounded corners mid-animation.
/// Filling the shape directly leaves the host layer's `backgroundColor` at
/// `.clear`, so the snapshot is already rounded. `clipShape` is still applied so
/// child views (text view, attachment grid) are clipped to the same rect.
///
/// `glassEffect(in:)` composites the material into the shape it is given, for
/// the same reason: it does not set a rectangular layer background, so it
/// preserves the invariant rather than reintroducing the bug. Verified on device
/// by long-pressing composer text to raise the edit menu — see the task notes.
///
/// The two hand-rolled shadows are dropped on the glass path (Liquid Glass
/// renders its own edge and shadow; stacking the old ones reads as a dark halo —
/// the same finding as the FAB conversion). Before iOS 26, keep the existing
/// shape and shadows, with an adaptive material behind the input controls.
private struct ComposerSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .clipShape(shape)
        } else {
            content
                .background {
                    if reduceTransparency || contrast == .increased {
                        shape.fill(ChatColors.inputBg)
                    } else {
                        MinisVisualEffectBackdrop(style: .systemUltraThinMaterial,
                                                  fallbackColor: UIColor.systemBackground,
                                                  solid: false,
                                                  tintOpacity: 0.10,
                                                  backdropAlpha: 0.85)
                            .clipShape(shape)
                    }
                }
                .clipShape(shape)
                .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 2)
                .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.5) : UIColor(white: 0, alpha: 0) }), radius: 8, x: 0, y: -4)
        }
    }
}

/// [T-ios-context-usage-hint] Inner glow along the composer's own wall when the
/// context window is filling up: amber from 70%, red from 80%.
///
/// One layer, clipped by the composer's shape so nothing escapes the outline
/// (the acceptance criterion from the on-device review): a 13 pt stroke
/// blurred 7 pt. Half of it and its blur spill lie outside the wall; the clip
/// discards them, so only a soft inward fade survives. There is deliberately
/// NO crisp outline stroke any more — the 00462a9d build had one and the user
/// read the ring as a heavy border; the light should feel like it is in the
/// wall, not drawn on it.
///
/// Blending is what the previous version got wrong. `.screen` over a
/// near-white light-mode surface has almost no colouring power — the
/// 87188e3b build was invisible in light mode, within ~2 RGB steps of the
/// background. So light mode now uses `.normal` (real tint on the pale
/// wall) at a visibly higher opacity; dark mode keeps `.plusLighter`, which
/// adds light and never darkens the material. Warning is amber
/// (systemOrange) rather than systemYellow, which washes out on light
/// surfaces.
///
/// Only opacity ever animates (critical-tier breathing, compositor-side; off
/// under Reduce Motion). No `drawingGroup`, no per-frame re-blur.
/// `allowsHitTesting(false)`; the view's frame equals the composer's, so the
/// contentShape, tap target and geometry observers are untouched. Mounted as
/// an `.overlay` above the material so the Liquid Glass backdrop sampler
/// never sees it.
private struct ComposerContextGlow: View {
    let tier: ContextUsage.Tier
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false

    /// Must match ComposerSurface's shape exactly: it is the stroke path and
    /// the clip that keeps the glow inside the wall.
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
    }
    private var color: Color {
        tier == .critical ? Color(UIColor.systemRed) : Color(UIColor.systemOrange)
    }
    /// Overall visibility of the glow. Light mode needs more: a normal-blend
    /// tint on a pale wall reads weaker than additive light on a dark one.
    /// Brought down ~30% from 00462a9d ("looks a bit heavy").
    private var baseOpacity: Double {
        let dark = colorScheme == .dark
        switch tier {
        case .normal: return 0
        case .warning: return dark ? 0.20 : 0.26
        // Critical sits only a step above warning on purpose: on device the
        // 0.26 / 0.34 red still read as heavy ("a little lighter").
        case .critical: return dark ? 0.16 : 0.22
        }
    }

    var body: some View {
        ZStack {
            // Inserted/removed rather than held at opacity 0: an invisible
            // blurred layer would still be composited whenever the composer
            // re-renders.
            if tier != .normal {
                // Diffuse inner glow only: soft falloff from the wall inward.
                shape
                    .stroke(color, lineWidth: 13)
                    .blur(radius: 7)
                    // The clip is what makes this an INNER glow: the stroke's
                    // outer half and the blur spill are discarded.
                    .clipShape(shape)
                .blendMode(colorScheme == .dark ? .plusLighter : .normal)
                .opacity(breathing ? baseOpacity * 0.6 : baseOpacity)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(MinisMotion.feedback, value: tier)
        .onAppear { updateBreathing() }
        .onChange(of: tier) { _ in updateBreathing() }
        .onChange(of: reduceMotion) { _ in updateBreathing() }
    }

    private func updateBreathing() {
        if tier == .critical && !reduceMotion {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86).repeatForever(autoreverses: true)) {
                breathing = true
            }
        } else {
            withAnimation(MinisMotion.feedback) { breathing = false }
        }
    }
}

private struct SiriFlowBorder: View {
    let isProcessing: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    private let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
    private var colors: [Color] {
        [
            Color(red: 0.15, green: 0.82, blue: 1.0),
            Color(red: 0.34, green: 0.43, blue: 1.0),
            Color(red: 0.76, green: 0.31, blue: 1.0),
            Color(red: 1.0, green: 0.31, blue: 0.68),
            Color(red: 1.0, green: 0.63, blue: 0.27),
            Color(red: 0.15, green: 0.82, blue: 1.0)
        ]
    }

    var body: some View {
        // Keep the animated border limited to the active foreground scene.
        // Inactive/background scenes must not retain a periodic SwiftUI render
        // source while iSH or other background work is still unwinding.
        // Fifteen frames per second preserves the visible processing cue while
        // materially reducing CoreGraphics submissions under memory pressure.
        if isProcessing && scenePhase == .active {
            TimelineView(.periodic(from: .now, by: 1.0 / 15.0)) { context in
                let seconds = context.date.timeIntervalSinceReferenceDate
                let phase = (seconds.truncatingRemainder(dividingBy: 4.0) / 4.0) * 360.0
                let pulse = reduceMotion ? 0.7 : (0.2 + 0.8 * (0.5 + 0.5 * sin(seconds * .pi / 1.15)))
                let gradient = AngularGradient(
                    gradient: Gradient(colors: colors),
                    center: .center,
                    startAngle: .degrees(phase),
                    endAngle: .degrees(phase + 360)
                )

                // A soft bloom only: no crisp stroke and no visible frame.
                // Keep the source line narrow and let the blur carry the color;
                // a wide stroke reads as a second border on the composer.
                let lightMode = colorScheme == .light
                ZStack {
                    // Light surfaces absorb more color, so use a stronger,
                    // tighter core there and keep the wider aura clearly tinted.
                    shape
                        .stroke(gradient, lineWidth: lightMode ? 5 : 4)
                        .blur(radius: lightMode ? 5 : 7)
                        .opacity((lightMode ? 0.62 : 0.42) + (lightMode ? 0.30 : 0.38) * pulse)
                    shape
                        .stroke(gradient, lineWidth: lightMode ? 3 : 2)
                        .blur(radius: lightMode ? 15 : 18)
                        .opacity((lightMode ? 0.34 : 0.22) + (lightMode ? 0.25 : 0.24) * pulse)
                }
                .blendMode(colorScheme == .dark ? .plusLighter : .normal)
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Provider Import Prompt

/// Presents the import-vs-attach choice for a shared/opened Provider-export
/// JSON, plus a result alert. Extracted from AIChatView.body so the (already
/// large) body's type-checker stays cheap. [T-ios-json-open-provider-import-prompt]
private struct ProviderImportPromptModifier: ViewModifier {
    @Binding var pending: AIChatView.PendingProviderImport?
    @Binding var result: String?
    /// Import the provider from JSON; returns the new instance label on success.
    let onImport: (String) -> String?
    /// Add the (temp-copied) file to the chat as an attachment.
    let onAttach: (URL) -> Void

    func body(content: Content) -> some View {
        content
            // [T-ios-provider-import-prompt-bottom-sheet] Use a real bottom
            // sheet, not .confirmationDialog. On iPad / regular width SwiftUI
            // renders .confirmationDialog (and a UIAlertController .actionSheet)
            // as a SOURCE-ANCHORED POPOVER; with no anchor it floats a centered
            // rounded card over the messages — the "not a system dialog" look
            // the user reported. A `.sheet` with detents is a genuine
            // bottom-pinned sheet on BOTH iPhone and iPad.
            .sheet(item: $pending) { item in
                ProviderImportSheet(
                    onImport: {
                        pending = nil
                        if let label = onImport(item.json) {
                            result = AppLocalized("Imported provider \"\(label)\".")
                        } else {
                            result = AppLocalized("Could not import this provider configuration.")
                        }
                        try? FileManager.default.removeItem(at: item.fileURL)
                    },
                    onAttach: {
                        pending = nil
                        onAttach(item.fileURL)
                    },
                    onCancel: {
                        try? FileManager.default.removeItem(at: item.fileURL)
                        pending = nil
                    }
                )
            }
            .alert(
                AppLocalized("Provider Import"),
                isPresented: Binding(
                    get: { result != nil },
                    set: { if !$0 { result = nil } }
                )
            ) {
                Button(AppLocalized("OK"), role: .cancel) { result = nil }
            } message: {
                Text(result ?? "")
            }
    }
}

private enum ChatAttachmentDestination {
    case camera, photos, file
}

private enum ChatStopConfirmation: String, Identifiable {
    case delegated, scheduled
    var id: String { rawValue }
}

// MARK: - Attachment Choice Bottom Sheet

// Medium is the smallest system sheet on iOS 15. Use a transparent modal
// host there so only the content-sized bottom card paints a background.
private struct CompactAttachmentPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let choices: AttachmentChoiceSheet
    let onDismiss: () -> Void

    final class Anchor: UIViewController {
        var owner: CompactAttachmentPresenter?
        weak var panel: UIViewController?
        private var transitioning = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            synchronize()
        }

        func synchronize() {
            guard let owner = owner, !transitioning else { return }
            if owner.isPresented {
                guard panel == nil, viewIfLoaded?.window != nil else { return }
                view.window?.endEditing(true)
                let host = UIHostingController(rootView: owner.choices)
                host.modalPresentationStyle = .overFullScreen
                host.modalTransitionStyle = .crossDissolve
                host.view.backgroundColor = .clear
                host.view.accessibilityViewIsModal = true
                transitioning = true
                panel = host
                present(host, animated: true) { [weak self] in
                    self?.transitioning = false
                    self?.synchronize()
                }
            } else if let host = panel {
                transitioning = true
                panel = nil
                host.view.isUserInteractionEnabled = false
                host.dismiss(animated: true) { [weak self] in
                    self?.transitioning = false
                    self?.owner?.onDismiss()
                }
            }
        }
    }

    func makeUIViewController(context: Context) -> Anchor { Anchor() }
    func updateUIViewController(_ anchor: Anchor, context: Context) {
        anchor.owner = self
        anchor.synchronize()
    }
    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) {
        anchor.owner = nil
        anchor.panel?.dismiss(animated: false)
    }
}

private struct AttachmentChoiceSheet: View {
    @State private var height: CGFloat = 286
    let onCamera: () -> Void
    let onPhotos: () -> Void
    let onFile: () -> Void
    let onCancel: () -> Void

    var body: some View {
        if #available(iOS 16, *) {
            ScrollView {
                actions.minisOnGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height.rounded(.up)
                } action: { value in
                    if value.isFinite, value > 0, value != height { height = value }
                }
            }
            .presentationDetents([.height(height)])
            .minisSheetGrabberHidden(false)
        } else {
            GeometryReader { proxy in
                ZStack(alignment: .bottom) {
                    Color.black.opacity(0.30).ignoresSafeArea()
                        .onTapGesture(perform: onCancel).accessibilityHidden(true)
                    MinisFittingScroll(limit: max(1, proxy.size.height - 16), estimate: height) {
                        actions
                    }
                    .frame(maxWidth: 540)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(uiColor: .systemBackground)).ignoresSafeArea(edges: .bottom))
                    .overlay(alignment: .top) {
                        Capsule().fill(Color.secondary.opacity(0.45)).frame(width: 36, height: 5)
                            .frame(maxWidth: .infinity).frame(height: 24).contentShape(Rectangle())
                            .gesture(DragGesture().onEnded { drag in
                                if drag.translation.height > 40 || drag.predictedEndTranslation.height > 100 { onCancel() }
                            })
                            .accessibilityHidden(true)
                    }
                }
            }
            .accessibilityAction(.escape, onCancel)
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AppLocalized("Add Attachment"))
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)

            attachmentButton("Take Photo", systemImage: "camera", action: onCamera)
            attachmentButton("Choose Photos & Videos", systemImage: "photo.on.rectangle", action: onPhotos)
            attachmentButton("Add File", systemImage: "doc", action: onFile)

            Button(AppLocalized("Cancel"), role: .cancel, action: onCancel)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
        }
        .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 12)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func attachmentButton(_ title: String, systemImage: String,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(AppLocalized(String.LocalizationValue(title)), systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

// MARK: - Provider Import Bottom Sheet

/// Bottom sheet offering "Import as Provider" vs "Add as Chat Attachment" for a
/// shared/opened Provider-export JSON. A real sheet (not .confirmationDialog)
/// so it pins to the bottom on iPad too, instead of floating a centered popover
/// card. [T-ios-provider-import-prompt-bottom-sheet]
private struct ProviderImportSheet: View {
    let onImport: () -> Void
    let onAttach: () -> Void
    let onCancel: () -> Void

    /// Set once the user taps any explicit button, so the `.onDisappear`
    /// safety-cleanup only fires for a genuine swipe-to-dismiss (no choice).
    @State private var chose = false

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                    .padding(.top, 8)
                Text(AppLocalized("Provider Configuration Detected"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(AppLocalized("This JSON file looks like an exported provider configuration. Import it as a new provider, or add it to the chat as a file attachment?"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                Button(action: { chose = true; onImport() }) {
                    Text(AppLocalized("Import as Provider"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(action: { chose = true; onAttach() }) {
                    Text(AppLocalized("Add as Chat Attachment"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button(role: .cancel, action: { chose = true; onCancel() }) {
                    Text(AppLocalized("Cancel"))
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            }
        }
        .padding(24)
        .minisChatSheetSize(.attachmentChoice)
        .minisSheetGrabberHidden(false)
        // Swipe-to-dismiss without tapping a button still needs cleanup.
        .onDisappear { if !chose { onCancel() } }
    }
}

// MARK: - Swipe-to-Send Hint

/// Floating "send arrow + Release to send" hint shown while the user is
/// dragging the input bar upward. Extracted out of `inputBar` because
/// inlining `.overlay { HStack { … } .offset(…).animation(…) }` deepens
/// SwiftUI's already-fragile generic chain on `inputBar.body` and crashes
/// the runtime type-metadata decoder via deep recursion
/// (`swift_getTypeByMangledName...`). Keeping the overlay as a single named
/// struct lets the parent's generic signature collapse to one slot.
///
/// - `progress` 0...1: drag distance as a fraction of the send threshold.
///   Arrow opacity = `min(1, progress * 1.4)`. Capsule opacity ramps in
///   over `[0.4, 0.8]` so it reaches full opacity exactly at the arming
///   fraction (`kSendSwipeArmFraction = 0.8`), where the haptic tick
///   fires and lifting the finger sends.
/// - `armFraction`: the threshold at which release fires send. Drives the
///   spring "pop" animation so the visual confirmation matches behavior.
/// - `location`: live fingertip position in the input bar's coordinate
///   space. The hint sits ~60pt above the finger (about one thumb-tip).

// MARK: - Nav Bar Modifiers

// [T-agent-transcript-navbar] Shared with HelperTranscriptPage; logic unchanged.
struct NavTitleFrameModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            // [NavTitleTopClip 2026-07-23] The principal titleView aligns to the
            // liquid-glass navbar's ~44pt band. Give it 46pt centered so tall
            // title glyphs (semibold 16pt + CJK/caps ascenders) render in full.
            //
            // [NavTitleTransitionClip 2026-07-23] Do NOT `.clipped()`. During a
            // push/pop transition the system interpolates the principal item's
            // frame/scale/alpha; a hard clip rectangle cuts the mid-transition
            // frames along the 46pt box far more aggressively than the steady
            // state (users saw the title sliced to half a line during the
            // animation). The 46pt frame only *sizes* the item for band
            // alignment — the 3-row stack's natural height already fits within
            // it at steady state (spacing -2, ~44pt), so there is nothing to clip
            // away, and letting transition frames render uncropped restores the
            // standard system title transition.
            content
                .frame(height: 46, alignment: .center)
        } else {
            content
        }
    }
}

// [T-agent-transcript-navbar] Shared with HelperTranscriptPage; logic unchanged.
struct NavBarStyleModifier: ViewModifier {
    @Binding var topSafeAreaInset: CGFloat
    var legacyNavigationBarHeight: Binding<CGFloat>?

    /// [T-agent-transcript-navbar-lost] When false, the iOS 16-18 branch skips
    /// the safe-area measuring overlay entirely.
    ///
    /// That overlay writes `topSafeAreaInset` from an `onGeometryChange`
    /// action. A tool sheet presented from OUTSIDE the page's NavigationStack
    /// (SheetOverlayView, a child VC of the message list) changes the top inset
    /// as it presents and dismisses, so the action fires DURING the dismissal's
    /// view-graph update. On the agent transcript page that update ends with
    /// SwiftUI calling `setNavigationBarHidden(true, animated: false)` -- an
    /// all-SwiftUI call stack, no app frames, once per dismissal,
    /// deterministically -- and the bar never comes back.
    ///
    /// `topSafeAreaInset` has no readers on either page: the one site that
    /// would use it deliberately prefers a constant (see slashPickerTopReserve),
    /// so on the transcript page the overlay is pure cost. The main chat keeps
    /// it (default true) rather than change behaviour that is not implicated.
    let measuresSafeArea: Bool
    let frosted: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    init(topSafeAreaInset: Binding<CGFloat>,
         legacyNavigationBarHeight: Binding<CGFloat>? = nil,
         measuresSafeArea: Bool = true, frosted: Bool = false) {
        _topSafeAreaInset = topSafeAreaInset
        self.legacyNavigationBarHeight = legacyNavigationBarHeight
        self.measuresSafeArea = measuresSafeArea
        self.frosted = frosted
    }

    private var solidBackdrop: Bool { reduceTransparency || contrast == .increased }

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            // iOS 26: extend content behind nav bar so liquid-glass has
            // something to show through; the collection view's
            // contentInsetAdjustmentBehavior = .automatic keeps messages
            // starting below the bar.
            content
                .ignoresSafeArea(.container, edges: .top)
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
                // [T-macos27-liquid-glass-navbar] See MacOS27GlassWorkaround in
                // ContentView. `toolbarBackgroundVisibility(.visible)` only
                // declares "there should be a backdrop"; the material is still
                // produced by glass sampling — which does not render in a
                // foreground window on macOS 27, leaving the bar fully
                // transparent. Keep the opaque workaround for this platform.
                // The message list is a
                // UIKit-hosted UICollectionView, so the modifier's
                // scrollEdgeEffectHidden is a no-op for it; what does the work
                // here is toolbarBackground. No change needed in
                // MessageListViewController.
                .modifier(MacOS27OpaqueNavigationBar(background: ChatColors.background))
        } else if #available(iOS 16.0, *) {
            let backdrop = frosted && !solidBackdrop
                ? AnyShapeStyle(Material.thin) : AnyShapeStyle(ChatColors.background)
            content
                .toolbarBackground(backdrop, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .overlay(alignment: .top) {
                    if measuresSafeArea {
                        // [T-ios-geometry-observer-crash] onGeometryChange
                        // replaces the GeometryReader scaffold (async-renderer
                        // SIGTRAP — see the floating-bar site). The proxy
                        // measures the same Color.clear the reader wrapped;
                        // ignoresSafeArea/frame stay outside it exactly as
                        // before, and the action's initial fire covers the old
                        // onAppear seed.
                        Color.clear
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.safeAreaInsets.top
                            } action: { topSafeAreaInset = $0 }
                            .ignoresSafeArea()
                            .frame(height: 0)
                    }
                }
        } else if frosted {
            content
                .background {
                    MinisLegacyBarBackdrop(solid: solidBackdrop,
                                            onNavigationBarHeight: { height in
                                                guard let legacyNavigationBarHeight else { return }
                                                DispatchQueue.main.async {
                                                    guard abs(legacyNavigationBarHeight.wrappedValue - height) > 0.5 else { return }
                                                    legacyNavigationBarHeight.wrappedValue = height
                                                }
                                            })
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

// MARK: - Chat Trailing "…" Menu

/// [T-ios-trailing-menu-streaming-stability] The chat page's "…" menu,
/// extracted from AIChatView into an Equatable child so an OPEN menu stays
/// stable during streaming. AIChatView.body re-evaluates on every streaming
/// tick (the whole view observes the view model); with the Menu declared
/// inline, each tick pushed rebuilt menu content into the presented UIMenu,
/// which could reshuffle/reset it right as the user tapped — the reported
/// mis-taps on menu items mid-stream.
///
/// `.equatable()` at the call site makes SwiftUI diff with `==` below, which
/// compares ONLY the values that change what the menu displays — none of
/// which mutate during a stream — so streaming ticks stop invalidating this
/// subtree entirely. Action closures are recreated by every parent body pass
/// but never change behavior, so they're deliberately excluded from `==`.
/// [T-ios-navbar-principal-streaming-stability] Generic value-keyed equatable
/// wrapper. SwiftUI skips re-evaluating `content` while `key` compares equal —
/// the same guard ChatTrailingMenu gets from its custom `==`, made reusable
/// for views (like the navbar titleView) that are too entangled with local
/// @State/onChange plumbing to extract wholesale. The content closure is
/// recreated every parent pass but is excluded from equality, exactly like
/// ChatTrailingMenu's action closures. Internal @State / onReceive updates
/// inside `content` still fire on their own — only parent-driven invalidation
/// is gated. Anything the content READS from the parent/vm must therefore be
/// represented in `key`, or its changes will not render.
private struct EquatableByValue<Key: Equatable, Content: View>: View, Equatable {
    let key: Key
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    @ViewBuilder
    var body: some View {
        content()
    }
}

/// [T-ios-navbar-principal-streaming-stability] Every display input the navbar
/// principal titleView renders, snapshotted as an Equatable key. While this is
/// unchanged (the entire streaming case), SwiftUI proves the principal toolbar
/// item unchanged and does NOT re-push the navigation bar's item set — which
/// was what kept rebuilding the OPEN "..." UIMenu each token even after
/// 59b31441 equatable-guarded the trailing menu itself: the guard covered the
/// trailing subtree, but the un-guarded principal item invalidated the whole
/// bar every tick, and UIKit refreshes the presented menu when bar items are
/// re-set (items shifting under the user's finger → mis-taps).
private struct NavTitleKey: Equatable {
    let quotaInstanceID: String?
    let quotaModelID: String?
    let sessionTitle: String?
    let canEditTitle: Bool
    let soulName: String
    let modelName: String
    let isGroupBound: Bool
    /// [T-codex-fast-mode] Circular ⚡ badge before the model name while
    /// Fast Mode is enabled on a Codex OAuth model.
    let showFastBolt: Bool
    let resolvedText: String?
    let hasBinding: Bool
    let hasProviders: Bool
    // Discrete turn edges must pierce the toolbar cache; orb frame ticks
    // stay inside ThinkingOrb and never rebuild the open navigation menu.
    let isProcessing: Bool
    let isCompacting: Bool
    let showThinkingBadge: Bool
    let thinkingLevelName: String
    let fallbackTrigger: Int
    /// The fallback-pulse @State lives on AIChatView but is RENDERED inside
    /// the gated titleView — each discrete set (6 over ~1.75s) must pierce
    /// the gate or the red pulse freezes at its first frame.
    let fallbackPulse: Double
    /// [T-ios-navtitle-blur-stuck-after-unlock] Face ID lock state — the
    /// title's `.blur(radius: titleIsVisuallyLocked ? 8 : 0)` renders inside
    /// the gated toolbar content, so the unlock transition must pierce the
    /// gate too. Without this field the chat body unblurred on unlock while
    /// the navbar title stayed frozen at blur 8 (user report 2026-07-24).
    let titleLocked: Bool
}

/// [T-ios-navbar-toolbar-host] Combined display key for the WHOLE toolbar:
/// the principal title's inputs plus the trailing menu's eight displayed
/// values. While this is unchanged, ChatToolbarHost.body — and therefore the
/// ToolbarContent builder — never re-runs.
private struct ChatToolbarKey: Equatable {
    let navTitle: NavTitleKey
    let screenAwake: Bool
    let screenSaverNow: Bool
    let messagesEmpty: Bool
    let hasSession: Bool
    let isForcePulling: Bool
    let iCloudSyncEnabled: Bool
    let memoryEnabled: Bool
    let speakEnabled: Bool
    let showEnhancedCacheToggle: Bool
    let enhancedCacheEnabled: Bool
    /// [T-codex-fast-mode] Menu row shown only for Codex OAuth models.
    let showFastModeToggle: Bool
    let fastModeEnabled: Bool
    let sessionAccessMode: SessionSystemAccessMode
    let sessionAccessAvailable: Bool
    let permissionSessionID: String?
    let backLinkRouteID: String?
    let showsBackButton: Bool
}

/// [T-ios-navbar-toolbar-host] Zero-footprint host that owns the navigation
/// toolbar. Attached via .background on the chat content, so it sits inside
/// the NavigationStack destination (toolbar registers from any descendant),
/// occupies no layout, and — being Equatable on the toolbar's displayed
/// inputs — its body (the ToolbarContent builder) only re-runs when something
/// the toolbar actually shows changes. Streaming ticks leave the key equal,
/// the builder never re-runs, the bridge gets no new ToolbarContent to push,
/// and the open action panel stays untouched. Content closures are
/// recreated by every parent pass (excluded from ==, same pattern as
/// EquatableByValue/ChatTrailingMenu) so a key change always renders through
/// the freshest parent state.
private struct ChatToolbarHost<Title: View, Leading: View, Trailing: View>: View, Equatable {
    let key: ChatToolbarKey
    @ViewBuilder let title: () -> Title
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .toolbar {
                ToolbarItem(placement: .principal) { title() }
                ToolbarItem(placement: .navigationBarLeading) { leading() }
                ToolbarItem(placement: .navigationBarTrailing) { trailing() }
            }
    }
}

/// [T-ios-navbar-uikit-menu] UIKit-owned replacement for ChatTrailingMenu.
///
/// Instrumented device run (NavbarEval, 2026-07-17 19:35): during a streaming
/// reply the toolbar builder ran 34 times while BOTH equatable gates held
/// (titleEval=3, menuEval=2) — yet the presented menu still refreshed. The
/// leak is below SwiftUI: the toolbar bridge re-pushes the navigation item's
/// bar buttons every host pass even when the content views compare equal, and
/// UIKit refreshes/re-anchors a presented UIMenu whenever its bar's items are
/// re-set. No amount of view-level Equatable can stop that.
///
/// Fix: own the button AND the menu in UIKit. The UIViewRepresentable's
/// UIButton instance survives SwiftUI updates, the presented UIMenu is
/// anchored to that stable instance, and updateUIView only touches
/// `button.menu` when the DISPLAYED state actually changed — a no-op SwiftUI
/// pass physically cannot reach the menu. Field names/order are identical to
/// ChatTrailingMenu so the call site only swaps the type name. The DEBUG
/// request-count rows use UIDeferredMenuElement.uncached to stay fresh at
/// each open, matching the SwiftUI Menu's lazy content read.
/// [T-ios-navbar-toolbar-host] Native SwiftUI "..." menu, restored. The
/// UIKit ChatTrailingMenuButton below remains as the proven fallback (it
/// verifiably stops the mid-stream refresh but loses the system's round
/// Liquid-Glass chrome); with the toolbar now hosted in the equatable-gated
/// ChatToolbarHost the ToolbarContent is never rebuilt during streaming, so
/// the native Menu — and its native appearance — should be stable. Item set
/// mirrors the UIKit buildMenu exactly (incl. Compact Messages + the divider
/// between Clear Chat and the iCloud actions from T-chat-menu-compact-entry).
private struct ChatTrailingMenu: View, Equatable {
    let messagesEmpty: Bool
    let hasSession: Bool
    let isForcePulling: Bool
    let iCloudSyncEnabled: Bool
    let memoryEnabled: Bool
    let speakEnabled: Bool
    let showEnhancedCacheToggle: Bool
    let enhancedCacheEnabled: Bool
    /// [T-codex-fast-mode] Mirrors ChatTrailingMenuButton.
    let showFastModeToggle: Bool
    let fastModeEnabled: Bool
    let sessionAccessMode: SessionSystemAccessMode
    let sessionAccessAvailable: Bool
    let permissionSessionID: String?

    let onNewChat: () -> Void
    let onCompact: () -> Void
    let onClearChat: () -> Void
    let onForceSync: () -> Void
    let onForcePull: () -> Void
    let onOpenTerminal: () -> Void
    /// Opens the compiler console (build log page).
    let onOpenCompiler: () -> Void
    let onOpenBrowser: () -> Void
    let onBrowseFiles: () -> Void
    let onSkills: () -> Void
    let onMCPs: () -> Void
    let onMemories: () -> Void
    let setSpeakEnabled: (Bool) -> Void
    let setEnhancedCache: (Bool) -> Void
    let setFastMode: (Bool) -> Void
    let onTokenUsage: () -> Void
    let onCopyRequests: () -> Void
    let onCopySessionData: () -> Void
    let onSessionAccess: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messagesEmpty == rhs.messagesEmpty
            && lhs.hasSession == rhs.hasSession
            && lhs.isForcePulling == rhs.isForcePulling
            && lhs.iCloudSyncEnabled == rhs.iCloudSyncEnabled
            && lhs.memoryEnabled == rhs.memoryEnabled
            && lhs.speakEnabled == rhs.speakEnabled
            && lhs.showEnhancedCacheToggle == rhs.showEnhancedCacheToggle
            && lhs.enhancedCacheEnabled == rhs.enhancedCacheEnabled
            && lhs.showFastModeToggle == rhs.showFastModeToggle
            && lhs.fastModeEnabled == rhs.fastModeEnabled
            && lhs.sessionAccessMode == rhs.sessionAccessMode
            && lhs.sessionAccessAvailable == rhs.sessionAccessAvailable
            && lhs.permissionSessionID == rhs.permissionSessionID
    }

    var body: some View {
        return Menu {
            Button { onNewChat() } label: {
                Label(AppLocalized("New Chat"), systemImage: "square.and.pencil")
            }

            // [T-chat-menu-compact-entry] Compact above Clear Chat.
            Button { onCompact() } label: {
                Label(AppLocalized("Compact Messages"), systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .disabled(messagesEmpty)

            Button(role: .destructive) { onClearChat() } label: {
                Label(AppLocalized("Clear Chat"), systemImage: "trash")
            }
            .disabled(messagesEmpty)

            // iCloud sync actions: iOS 17+ (v2 sync engine) AND the user's
            // iCloud Sync toggle on.
            if #available(iOS 17.0, *), iCloudSyncEnabled {
                Button { onForceSync() } label: {
                    Label(AppLocalized("Force iCloud Sync"), systemImage: "icloud.and.arrow.up")
                }
                .disabled(!hasSession || isForcePulling)

                Button { onForcePull() } label: {
                    Label(AppLocalized("Force Pull Messages"), systemImage: "icloud.and.arrow.down")
                }
                .disabled(!hasSession || isForcePulling)

            }

            Button { onOpenTerminal() } label: {
                Label(AppLocalized("Open Terminal"), systemImage: "terminal")
            }

            Button { onOpenCompiler() } label: {
                Label("编译器", systemImage: "hammer")
            }

            Button { onOpenBrowser() } label: {
                Label(AppLocalized("Open Browser"), systemImage: "globe")
            }

            Button { onBrowseFiles() } label: {
                Label(AppLocalized("Browse Chat Files"), systemImage: "folder")
            }

            Button { onSkills() } label: {
                Label(AppLocalized("Skills in Session"), systemImage: "puzzlepiece.extension")
            }

            Button { onMCPs() } label: {
                Label(AppLocalized("MCPs in Session"), systemImage: "wrench.and.screwdriver")
            }

            if memoryEnabled {
                Button { onMemories() } label: {
                    Label(AppLocalized("Memories in Session"), systemImage: "brain.head.profile")
                }
            }

            Toggle(isOn: Binding(
                get: { speakEnabled },
                set: { setSpeakEnabled($0) }
            )) {
                Label(AppLocalized("Speak Responses"), systemImage: "speaker.wave.2")
            }

            Button { onSessionAccess() } label: {
                Label("本会话权限：\(sessionAccessMode.title)", systemImage: sessionAccessMode.icon)
            }
            .disabled(!sessionAccessAvailable)

            if showEnhancedCacheToggle || showFastModeToggle {
                if showEnhancedCacheToggle {
                    Toggle(isOn: Binding(
                        get: { enhancedCacheEnabled },
                        set: { setEnhancedCache($0) }
                    )) {
                        Label(AppLocalized("Enhanced Cache"), systemImage: "clock.arrow.circlepath")
                    }
                }

                if showFastModeToggle {
                    Toggle(isOn: Binding(
                        get: { fastModeEnabled },
                        set: { setFastMode($0) }
                    )) {
                        Label(AppLocalized("Enable Fast Mode"), systemImage: "bolt.fill")
                    }
                }
            }

            Button { onTokenUsage() } label: {
                Label(AppLocalized("Token Usage"), systemImage: "number")
            }

            #if DEBUG
            Button { onCopyRequests() } label: {
                let n = LastAPIRequestBody.shared.getAll().count
                Label("Copy Requests (\(n))", systemImage: "arrow.up.doc")
            }

            Button { onCopySessionData() } label: {
                Label("Copy Session Data", systemImage: "tray.and.arrow.up")
            }
            #endif
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(ChatColors.primaryText)
        }
        // [T-ios-voiceover-labels] Matches the label the UIKit ellipsis button
        // elsewhere in this file already sets, so both read the same.
        .accessibilityLabel(Text("More options", comment: "VoiceOver label for the overflow menu button"))
    }
}

/// Stable UIKit anchor for the separator-free chat action panel.
private struct ChatTrailingMenuButton: UIViewRepresentable {
    let onShareSession: () -> Void
    let onSearchSession: () -> Void
    let onScheduleTask: () -> Void
    let onToggleSessionAwake: () -> Void
    let onToggleScreenSaver: () -> Void
    let screenSaverNow: Bool
    let sessionKey: String
    let screenAwake: Bool
    let messagesEmpty: Bool
    let hasSession: Bool
    let isForcePulling: Bool
    let iCloudSyncEnabled: Bool
    let memoryEnabled: Bool
    let speakEnabled: Bool
    let showEnhancedCacheToggle: Bool
    let enhancedCacheEnabled: Bool
    /// [T-codex-fast-mode] Shown only when the active model's provider is a
    /// Codex OAuth instance (OpenAI OAuth, no custom base).
    let showFastModeToggle: Bool
    let fastModeEnabled: Bool
    let sessionAccessMode: SessionSystemAccessMode
    let sessionAccessAvailable: Bool
    let permissionSessionID: String?

    let onNewChat: () -> Void
    let onCompact: () -> Void
    let onClearChat: () -> Void
    let onForceSync: () -> Void
    let onForcePull: () -> Void
    let onOpenTerminal: () -> Void
    /// Opens the compiler console (build log page).
    let onOpenCompiler: () -> Void
    let onOpenBrowser: () -> Void
    let onBrowseFiles: () -> Void
    let onSkills: () -> Void
    let onMCPs: () -> Void
    let onMemories: () -> Void
    let setSpeakEnabled: (Bool) -> Void
    let setEnhancedCache: (Bool) -> Void
    let setFastMode: (Bool) -> Void
    let onTokenUsage: () -> Void
    let onCopyRequests: () -> Void
    let onCopySessionData: () -> Void
    let onSessionAccess: () -> Void

    /// Stable UIKit target; created once with the toolbar button, not per token.
    @MainActor final class Coordinator: NSObject {
        var parent: ChatTrailingMenuButton
        init(parent: ChatTrailingMenuButton) { self.parent = parent }

        @objc func openMenu(_ button: UIButton) {
            let sessionID = parent.permissionSessionID
            let items = parent.menuItems().map { item in
                let title = item.title
                let icon = item.icon
                var snapshot = item
                snapshot.action = { [weak self] in
                    guard let self, self.parent.permissionSessionID == sessionID,
                          let current = self.parent.menuItems().first(where: {
                              $0.title == title && $0.icon == icon
                          }), !current.attributes.contains(.disabled) else { return }
                    current.action()
                }
                return snapshot
            }
            MinisToolbarMenu.present(from: button, items: items)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    /// [T-chat-statusbar-scrolltotop-mistap] A UIButton whose TOUCH area is
    /// padded out to the 44x44pt HIG minimum while its LAYOUT size stays the
    /// bare icon.
    ///
    /// On iOS 26 the system supplies the toolbar glass. Earlier versions opt
    /// into an app-owned circular material and report a 44pt layout target,
    /// rather than stretching that circle across the toolbar proposal.
    ///
    /// The hit test remains at least 44pt on every version. The popover stays
    /// anchored to the button's actual bounds.
    final class HitPaddedButton: MinisToolbarCapsuleButton {
        static let minimumTouchSize: CGFloat = 44

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            let dx = min(0, (bounds.width - Self.minimumTouchSize) / 2)
            let dy = min(0, (bounds.height - Self.minimumTouchSize) / 2)
            return bounds.insetBy(dx: dx, dy: dy).contains(point)
        }
    }

    func makeUIView(context: Context) -> UIButton {
        let button = HitPaddedButton(type: .system)
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let glyph: String
        if #available(iOS 26, *) { glyph = "ellipsis" } else { glyph = "ellipsis.circle" }
        // Create UIButton's image before adding our material. The capsule
        // button also reasserts the background order after UIKit lays out.
        button.setImage(UIImage(systemName: glyph, withConfiguration: cfg)?.withRenderingMode(.alwaysTemplate), for: .normal)
        button.tintColor = .systemBlue
        if #available(iOS 26.0, *) {
            // The system supplies the native toolbar glass on this OS.
        } else {
            button.capsuleArtworkEdge = .trailing
            button.usesToolbarCapsule = true
        }
        button.accessibilityLabel = AppLocalized("More options")
        button.addTarget(context.coordinator, action: #selector(Coordinator.openMenu(_:)), for: .touchUpInside)
        return button
    }

    /// Report the button's intrinsic size so the toolbar proposes an
    /// icon-sized footprint and the system wraps it in the same round glass
    /// as a plain toolbar icon (a representable otherwise accepts the full
    /// proposed width -> stretched capsule, the 2026-07-17 regression).
    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        uiView.intrinsicContentSize
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.parent = self
        button.tintColor = .systemBlue
    }

    private func menuItems() -> [MinisToolbarMenuItem] {
        var items = [
            MinisToolbarMenuItem(title: AppLocalized("Share Conversation"), icon: "square.and.arrow.up", action: onShareSession),
            MinisToolbarMenuItem(title: AppLocalized("Search in Conversation"), icon: "magnifyingglass", action: onSearchSession),
            MinisToolbarMenuItem(title: AppLocalized("Schedule task"), icon: "calendar.badge.plus",
                                 attributes: hasSession ? [] : [.disabled], action: onScheduleTask),
            MinisToolbarMenuItem(title: AppLocalized("Keep Screen Awake"), icon: "sun.max", checked: AlwaysOnController.shared.effective(for: sessionKey), action: onToggleSessionAwake),
            MinisToolbarMenuItem(title: AppLocalized("Use Screen Saver"), icon: "moon", checked: AlwaysOnController.shared.isScreenSaverEnabled(for: sessionKey), action: onToggleScreenSaver),
            MinisToolbarMenuItem(title: AppLocalized("New Chat"), icon: "square.and.pencil", action: onNewChat),
            MinisToolbarMenuItem(title: AppLocalized("Compact Messages"), icon: "arrow.down.right.and.arrow.up.left",
                                 attributes: messagesEmpty ? [.disabled] : [], action: onCompact),
            MinisToolbarMenuItem(title: AppLocalized("Clear Chat"), icon: "trash",
                                 attributes: messagesEmpty ? [.destructive, .disabled] : [.destructive], action: onClearChat)
        ]
        if #available(iOS 17.0, *), iCloudSyncEnabled {
            let disabled: UIMenuElement.Attributes = (!hasSession || isForcePulling) ? [.disabled] : []
            items.append(MinisToolbarMenuItem(title: AppLocalized("Force iCloud Sync"), icon: "icloud.and.arrow.up",
                                              attributes: disabled, action: onForceSync))
            items.append(MinisToolbarMenuItem(title: AppLocalized("Force Pull Messages"), icon: "icloud.and.arrow.down",
                                              attributes: disabled, action: onForcePull))
        }
        items += [
            MinisToolbarMenuItem(title: AppLocalized("Open Terminal"), icon: "terminal", action: onOpenTerminal),
            MinisToolbarMenuItem(title: "编译器", icon: "hammer", action: onOpenCompiler),
            MinisToolbarMenuItem(title: AppLocalized("Open Browser"), icon: "globe", action: onOpenBrowser),
            MinisToolbarMenuItem(title: AppLocalized("Browse Chat Files"), icon: "folder", action: onBrowseFiles),
            MinisToolbarMenuItem(title: AppLocalized("Skills in Session"), icon: "puzzlepiece.extension", action: onSkills),
            MinisToolbarMenuItem(title: AppLocalized("MCPs in Session"), icon: "wrench.and.screwdriver", action: onMCPs)
        ]
        if memoryEnabled {
            items.append(MinisToolbarMenuItem(title: AppLocalized("Memories in Session"), icon: "brain.head.profile", action: onMemories))
        }
        items.append(MinisToolbarMenuItem(title: AppLocalized("Speak Responses"), icon: "speaker.wave.2", checked: speakEnabled) {
            setSpeakEnabled(!speakEnabled)
        })
        items.append(MinisToolbarMenuItem(title: "本会话权限：\(sessionAccessMode.title)", icon: sessionAccessMode.icon,
                                          attributes: sessionAccessAvailable ? [] : [.disabled], action: onSessionAccess))
        if showEnhancedCacheToggle {
            items.append(MinisToolbarMenuItem(title: AppLocalized("Enhanced Cache"), icon: "clock.arrow.circlepath", checked: enhancedCacheEnabled) {
                setEnhancedCache(!enhancedCacheEnabled)
            })
        }
        if showFastModeToggle {
            items.append(MinisToolbarMenuItem(title: AppLocalized("Enable Fast Mode"), icon: "bolt.fill", checked: fastModeEnabled) {
                setFastMode(!fastModeEnabled)
            })
        }
        items.append(MinisToolbarMenuItem(title: AppLocalized("Token Usage"), icon: "number", action: onTokenUsage))
        #if DEBUG
        let count = LastAPIRequestBody.shared.getAll().count
        items.append(MinisToolbarMenuItem(title: "Copy Requests (\(count))", icon: "arrow.up.doc", action: onCopyRequests))
        items.append(MinisToolbarMenuItem(title: "Copy Session Data", icon: "tray.and.arrow.up", action: onCopySessionData))
        #endif
        return items
    }
}


// MARK: - Move To Session Sheet

private struct MoveToSessionSheet: View {
    let currentSessionId: String?
    let onSelect: (String) -> Void
    /// [T-ios-moveto-perf] Rows to show immediately, before the sheet's own
    /// query returns. The caller already holds a loaded list, so the common
    /// case renders populated on the first frame instead of empty-then-filled;
    /// `.task` still runs and replaces this with the authoritative result.
    var initialSessions: [ChatSession] = []
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [ChatSession]
    @State private var searchText = ""
    /// [T-ios-moveto-perf] Search results as full rows, not a set of ids.
    ///
    /// This used to be `Set<String>` that `displayedSessions` INTERSECTED with
    /// `sessions`. That was fine while `sessions` was every session, but the
    /// recent-list is now capped — and an intersection would have silently
    /// reduced search to "matches among the newest N", losing the older
    /// sessions that are exactly what someone searches for. Holding the rows
    /// keeps `searchSessions` full-corpus, which is what it always was.
    @State private var searchResults: [ChatSession]?
    @State private var searchTask: Task<Void, Never>?

    /// How many recent sessions the picker loads up front. Search reaches the
    /// whole corpus regardless, so this only bounds the unsearched "Recent"
    /// list — far more than fits on screen, and cheap to fetch.
    private static let recentLimit = 50

    init(currentSessionId: String?,
         initialSessions: [ChatSession] = [],
         onSelect: @escaping (String) -> Void) {
        self.currentSessionId = currentSessionId
        self.initialSessions = initialSessions
        self.onSelect = onSelect
        _sessions = State(initialValue: initialSessions)
    }

    /// Prefix used by ContentView for draft session IDs.
    private static let newSessionPrefix = "__new__"

    private var isSearching: Bool { !searchText.isEmpty }

    private var displayedSessions: [ChatSession] {
        // [T-ios-moveto-perf] While searching, show the search's OWN rows —
        // see `searchResults`. Only the current session and child sessions are
        // filtered out, the same exclusions the recent list applies.
        let source = searchResults ?? sessions
        return source.filter { $0.id != currentSessionId && !$0.isChild }
    }

    var body: some View {
        MinisNavigationContainer {
            List {
                if !isSearching {
                    Button {
                        let newId = "\(Self.newSessionPrefix)\(UUID().uuidString)"
                        dismiss()
                        onSelect(newId)
                    } label: {
                        Label(AppLocalized("New Chat"), systemImage: "plus.bubble")
                    }
                }

                Section(isSearching ? AppLocalized("Results") : AppLocalized("Recent")) {
                    ForEach(displayedSessions) { session in
                        Button {
                            dismiss()
                            onSelect(session.id)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    highlightedText(
                                        session.title ?? AppLocalized("New Chat"),
                                        font: .system(size: 16, weight: .semibold),
                                        color: Color(UIColor.label)
                                    )
                                    .lineLimit(1)
                                    highlightedText(
                                        session.lastMessage ?? AppLocalized("No messages yet"),
                                        font: .system(size: 14),
                                        color: Color(UIColor.secondaryLabel)
                                    )
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 1)
                                Text(relativeDate(session.updatedAt))
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: AppLocalized("Search chats..."))
            .onChange(of: searchText) { _ in scheduleSearch() }
            .navigationTitle(AppLocalized("Move to…"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { dismiss() }
                }
            }
        }
        .task {
            // [T-child-session-leak] Agent child sessions are hidden from the
            // main list; they must not be offered as move targets either.
            //
            // [T-ios-moveto-perf] Bounded: this runs on the ChatStore actor and
            // queues behind whatever else holds it (background sync, a
            // streaming turn writing messages), which is what made the sheet
            // sit on a spinner. A capped query does strictly less work in that
            // slot; `initialSessions` covers the wait itself.
            sessions = ChatStore.shared.listSessions(limit: Self.recentLimit)
                .filter { !$0.isChild }
        }
    }

    // MARK: - Search

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            searchResults = nil
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let locks = SessionLockStore.shared
            let results = await ChatStore.shared.searchSessions(query: query, excluding: locks.lockedSessionIds)
            if !Task.isCancelled {
                searchResults = results.map(\.session).filter { !locks.isLocked($0.id) }
            }
        }
    }

    // MARK: - Highlight

    @ViewBuilder
    private func highlightedText(_ text: String, font: Font, color: Color) -> some View {
        if isSearching, let query = Optional(searchText.trimmingCharacters(in: .whitespaces)),
           !query.isEmpty, text.range(of: query, options: .caseInsensitive) != nil {
            buildHighlighted(text, query: query, font: font, color: color)
        } else {
            Text(text).font(font).foregroundStyle(color)
        }
    }

    private func buildHighlighted(_ text: String, query: String, font: Font, color: Color) -> Text {
        var result = Text("")
        var current = text.startIndex

        while current < text.endIndex,
              let range = text.range(of: query, options: .caseInsensitive, range: current..<text.endIndex),
              !range.isEmpty {
            if current < range.lowerBound {
                result = result + Text(text[current..<range.lowerBound])
                    .font(font).foregroundColor(color)
            }
            result = result + Text(text[range])
                .font(font).foregroundColor(.accentColor).bold()
            current = range.upperBound
        }
        if current < text.endIndex {
            result = result + Text(text[current..<text.endIndex])
                .font(font).foregroundColor(color)
        }
        return result
    }

    // MARK: - Relative Date

    private func relativeDate(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let seconds = Int(now.timeIntervalSince(date))
        if calendar.isDateInToday(date) {
            if seconds < 60 {
                return AppLocalized("Just now")
            } else if seconds < 3600 {
                let mins = seconds / 60
                return "\(mins) min ago"
            } else {
                let hrs = seconds / 3600
                return "\(hrs) hr ago"
            }
        } else if calendar.isDateInYesterday(date) {
            return AppLocalized("Yesterday")
        } else {
            let diff = calendar.dateComponents([.day], from: date, to: now)
            if let days = diff.day, days < 7 {
                let formatter = DateFormatter()
                formatter.dateFormat = "EEEE"
                return formatter.string(from: date)
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "M/d"
            return formatter.string(from: date)
        }
    }
}

// MARK: - UIView helpers

private extension UIView {
    /// Walk the responder chain to find the nearest UIViewController.
    var nearestViewController: UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }
}

// MARK: - Face ID Session Lock Overlay
//
// Encapsulates the entire Face ID gate (state + overlay UI + lifecycle
// observers) into a self-contained `View` so that AIChatView's body
// only references it as a single opaque type. This keeps the chat
// body's generic-type depth bounded — earlier inlined attempts pushed
// `__swift_instantiateConcreteTypeFromMangledNameV2` into runtime
// metadata recursion and crashed with EXC_BAD_ACCESS at the stack
// guard region on iOS 26.
private struct SessionLockGateOverlay: View {
    let sessionId: String?

    @ObservedObject private var store = SessionLockStore.shared
    @Environment(\.scenePhase) private var scenePhase
    /// True while an LAContext prompt is in flight — suppresses repeated
    /// auto-prompts when the system overlay itself transiently resigns
    /// the chat view.
    @State private var promptInFlight = false
    /// Set after a failed / cancelled prompt so the overlay renders a
    /// tap-to-retry affordance instead of immediately re-prompting.
    @State private var attemptFailed = false

    var body: some View {
        Group {
            if shouldShow {
                gateView
            }
        }
        .onAppear { evaluate(reason: "onAppear") }
        .onDisappear {
            // [T-faceid-lock-on-exit 2026-05-21] "Lock on exit" mode
            // (idleTimeoutSeconds < 0): clear this session's unlock as
            // soon as the chat view leaves the screen (user popped back
            // to the sidebar / pushed a settings page / navigated to
            // another session). Without this, the unlock stamp survives
            // until the app backgrounds, which doesn't match the user's
            // intent of "locking the moment I leave this chat".
            //
            // Positive idle windows are NOT cleared here — they keep
            // the stamp so navigating away and back within the window
            // doesn't re-prompt for Face ID.
            if let sid = sessionId, store.isLocked(sid), store.idleTimeoutSeconds < 0 {
                store.clearUnlock(sid)
                attemptFailed = false
            }
        }
        .onChange(of: scenePhase) { newPhase in
            handleScene(newPhase)
        }
        .onChange(of: sessionId) { _ in
            attemptFailed = false
            promptInFlight = false
            evaluate(reason: "sessionIdChanged")
        }
    }

    private var shouldShow: Bool {
        guard let sid = sessionId, !sid.isEmpty else { return false }
        return store.isVisuallyLocked(sid)
    }

    private var gateView: some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
                .ignoresSafeArea()
                .overlay {
                    Color(UIColor.systemBackground).opacity(0.4)
                        .ignoresSafeArea()
                }

            VStack(spacing: 18) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(.secondary)

                Text("This session is locked")
                    .font(.system(size: 18, weight: .semibold))

                Text(attemptFailed
                     ? "Authentication failed. Tap to try again."
                     : "Tap to unlock with \(BiometricAuth.biometryDisplayName)")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    promptForBiometricUnlock()
                } label: {
                    Label(attemptFailed
                          ? AppLocalized("Try again")
                          : AppLocalized("Unlock"),
                          systemImage: "faceid")
                        .font(.system(size: 16, weight: .semibold))
                        .padding(.horizontal, 22).padding(.vertical, 10)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 32)
        }
        .contentShape(Rectangle())
        .onTapGesture { promptForBiometricUnlock() }
        .transition(.opacity)
    }

    private func evaluate(reason: String) {
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard store.globalEnabled, BiometricAuth.isAvailable else { return }
        guard store.isLocked(sid) else { return }
        store.relockIfIdleExpired(sid)
        guard !store.isCurrentlyUnlocked(sid) else { return }
        guard !promptInFlight, !attemptFailed else { return }
        promptForBiometricUnlock()
    }

    private func promptForBiometricUnlock() {
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard !promptInFlight else { return }
        promptInFlight = true
        Task { @MainActor in
            let reason = AppLocalized("Unlock this chat session")
            let ok = await BiometricAuth.authenticate(reason: reason)
            promptInFlight = false
            if ok {
                store.noteUnlock(sid)
                attemptFailed = false
            } else {
                attemptFailed = true
            }
        }
    }

    private func handleScene(_ phase: ScenePhase) {
        switch phase {
        case .background, .inactive:
            // [T-faceid-lock-background-timeout 2026-05-21] Previously
            // cleared the per-session unlock stamp unconditionally on
            // background/inactive, which made the idle timeout setting
            // (e.g. "10 minutes") behave as if it were "Lock on exit":
            // any backgrounding instantly re-locked the chat. Honor the
            // user's chosen idle window now — only clear the unlock if
            // they explicitly chose "Lock on exit" (idle < 0). For
            // positive idle values the stamp is kept and re-evaluated
            // on .active via evictIdleExpired() + evaluate().
            if let sid = sessionId, store.isLocked(sid) {
                if store.idleTimeoutSeconds < 0 {
                    store.clearUnlock(sid)
                }
                attemptFailed = false
            }
        case .active:
            store.evictIdleExpired()
            evaluate(reason: "scenePhase.active")
        @unknown default:
            break
        }
    }
}

// MARK: - Mic Button (touch-release activation)

/// Mic button that triggers on touch-release (finger lift) to avoid accidental activation.
/// Press highlight is provided via GestureState.
private struct MicButton: View {
    @ObservedObject var speechManager: SpeechRecognitionManager
    @Binding var inputFocused: Bool
    /// Opens the voice-input (VAD) panel. The mic button no longer drives the
    /// in-bar SFSpeech live dictation directly — the panel (with the configured
    /// ASR provider, or the offline System fallback) is the single voice entry
    /// point. The SpeechRecognitionManager path stays in place but is no longer
    /// triggered from here.
    var onTap: () -> Void = {}
    /// True while inline voice mode is active — the button flips to a "T" glyph
    /// that switches back to text input.
    var isVoiceActive: Bool = false
    /// Press feedback for the custom-gesture button.
    @State private var micPressed = false

    private static let diameter: CGFloat = 34

    var body: some View {
        // NOT a Button: SwiftUI's Button has a generous system touch-slop / touch-
        // up tolerance that fires when the finger lifts slightly outside, or moves
        // a little during a scroll/drag — which made this toggle very easy to
        // mis-tap. We use a DragGesture(minimumDistance: 0) and only activate when
        // BOTH the press and release land inside the circle AND movement is tiny.
        // In voice mode: a keyboard glyph = switch back to text input. The keyboard
        // glyph is wider than the mic, so render it ~4pt smaller for parity.
        Image(systemName: isVoiceActive ? "keyboard" : "mic")
            .font(.system(size: isVoiceActive ? 15 : 18, weight: .medium))
            .foregroundStyle(ChatColors.secondaryText)
            .frame(width: Self.diameter, height: Self.diameter)
            .background(ChatColors.inputIconBg)
            .clipShape(Circle())
            .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
            .scaleEffect(micPressed ? 0.9 : 1.0)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        micPressed = Self.isInside(value.location)
                    }
                    .onEnded { value in
                        let started = Self.isInside(value.startLocation)
                        let ended = Self.isInside(value.location)
                        let moved = hypot(value.translation.width, value.translation.height)
                        micPressed = false
                        guard started, ended, moved < 10 else { return }
                        inputFocused = false
                        onTap()
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isVoiceActive
                ? Text("Switch to text input", comment: "Mic button exits voice mode")
                : Text("Voice input", comment: "Mic button opens voice panel"))
    }

    /// Whether a point (in the button's local space) is within the visible circle.
    private static func isInside(_ p: CGPoint) -> Bool {
        let r = diameter / 2
        let dx = p.x - r, dy = p.y - r
        return (dx * dx + dy * dy) <= r * r
    }
}

// MARK: - Speech Language Picker Sheet

private struct SpeechLanguagePickerSheet: View {
    @ObservedObject var speechManager: SpeechRecognitionManager
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filteredLocales: [Locale] {
        if searchText.isEmpty { return speechManager.availableLocales }
        let query = searchText.lowercased()
        return speechManager.availableLocales.filter { loc in
            let name = speechManager.displayName(for: loc).lowercased()
            let id = loc.identifier.lowercased()
            return name.contains(query) || id.contains(query)
        }
    }

    /// Indices where the preferred/non-preferred boundary lies for section headers.
    private var preferredCodes: Set<String> {
        Set(Locale.preferredLanguages.map { Locale(identifier: $0).languageCode ?? "" })
    }

    var body: some View {
        MinisNavigationContainer {
            List {
                let preferred = filteredLocales.filter { preferredCodes.contains($0.languageCode ?? "") }
                let others = filteredLocales.filter { !preferredCodes.contains($0.languageCode ?? "") }

                if !preferred.isEmpty {
                    Section(AppLocalized("Preferred", comment: "Section header for preferred speech languages")) {
                        ForEach(preferred, id: \.identifier) { loc in
                            languageRow(loc)
                        }
                    }
                }

                if !others.isEmpty {
                    Section(AppLocalized("All Languages", comment: "Section header for all speech languages")) {
                        ForEach(others, id: \.identifier) { loc in
                            languageRow(loc)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: Text("Search Languages", comment: "Search field placeholder for speech language picker"))
            .navigationTitle(Text("Voice Language", comment: "Navigation title for speech language picker"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Done", comment: "Dismiss speech language picker")) {
                        dismiss()
                    }
                }
            }
        }
        .minisResizableSheet()
    }

    private func languageRow(_ loc: Locale) -> some View {
        Button {
            speechManager.setLanguage(loc)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(speechManager.displayName(for: loc))
                        .foregroundStyle(.primary)
                    Text(loc.identifier)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if loc.identifier == speechManager.locale.identifier {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .font(.body.weight(.semibold))
                }
            }
        }
    }
}

// MARK: - Compact Summary Sheet

struct CompactSummarySheet: View {
    let summary: String
    /// Optional revert action. When provided, a "Revert Compact" button is shown
    /// below the summary; tapping it invokes the closure (typically wired to
    /// AIChatViewModel.revertCompact()) and dismisses the sheet.
    var onRevert: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var showRevertConfirm = false

    var body: some View {
        MinisNavigationContainer {
            VStack(spacing: 0) {
                SelectableTextView(text: summary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                if onRevert != nil {
                    Divider()
                    Button(role: .destructive) {
                        showRevertConfirm = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward")
                            Text("Revert Compact")
                        }
                        .font(.system(size: 15, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                }
            }
            .navigationTitle("Compact Summary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        UIPasteboard.general.string = summary
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc.fill")
                            .foregroundStyle(copied ? .green : .secondary)
                    }
                }
            }
            .alert("Revert this compact?", isPresented: $showRevertConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Revert", role: .destructive) {
                    let action = onRevert
                    dismiss()
                    action?()
                }
            } message: {
                Text("The summary will be discarded and the messages it covered will become active again. This may push the conversation past the model's context window — if that happens, long-press a message to re-compact from that point.")
            }
        }
        .minisChatSheetSize(.large)
    }
}

/// UITextView wrapper for efficient rendering of long selectable text.
private struct SelectableTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        // [T-ios-datadetector-hardening] DEFENSIVE ONLY — see the longer note
        // in SelectableMarkdownTextView.init. UITextView already defaults this
        // to [], so this changes no behavior today and does NOT address the
        // 1.14(8) DataDetectorsUI/Calculate watchdog hang (a system-framework
        // stall during edit-menu construction, no Minis frames). It states the
        // policy so a future SDK default cannot silently opt this view in.
        tv.dataDetectorTypes = []
        tv.font = .systemFont(ofSize: 14)
        tv.textColor = .label
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.showsVerticalScrollIndicator = true
        tv.alwaysBounceVertical = true
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text {
            tv.text = text
        }
    }
}

// MARK: - Token Usage Sheet

private struct TokenUsageSheet: View {
    @ObservedObject var vm: AIChatViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        MinisNavigationContainer {
            List {
                let s = vm.sessionTokenStats

                Section("Context") {
                    StatRow(label: "Context Used", value: formatted(s.context), icon: "text.alignleft")
                    if let window = vm.currentModelContextWindow {
                        StatRow(label: "Context Window", value: formatted(window), icon: "arrow.left.and.right")
                    }
                    if let maxOut = vm.currentModelMaxOutputTokens {
                        StatRow(label: "Max Output", value: formatted(maxOut), icon: "arrow.up.to.line")
                    }
                }

                if let thinkingInfo = vm.currentModelThinkingInfo {
                    Section("Thinking") {
                        StatRow(label: "Thinking", value: thinkingInfo.enabled ? "On" : "Off", icon: "lightbulb", customIcon: Image("ThinkingIcon"))
                        if thinkingInfo.enabled {
                            StatRow(label: "Level", value: thinkingInfo.level, icon: "slider.horizontal.3")
                        }
                        StatRow(label: "Supported", value: thinkingInfo.supported ? "Yes" : "No", icon: "checkmark.circle")
                    }
                }

                Section("Tokens (Session Total)") {
                    let inputTotal = s.input + s.cacheRead + s.cacheWrite
                    StatRow(label: "Input (incl. cache)", value: formatted(inputTotal), icon: "arrow.down.circle")
                    StatRow(label: "Output", value: formatted(s.output), icon: "arrow.up.circle")
                }

                Section("Cache (Session Total)") {
                    StatRow(label: "Cache Read", value: formatted(s.cacheRead), icon: "arrow.triangle.2.circlepath")
                    StatRow(label: "Cache Write", value: formatted(s.cacheWrite), icon: "square.and.arrow.down")
                    // [T-ios-token-usage-cache-hit-rate] Cache hit rate = cache read
                    // over total input (incl. cache) — the same denominator as the
                    // "Input (incl. cache)" row above (input + cacheRead + cacheWrite).
                    // Shows how much of this session's input was served from cache.
                    let totalInput = s.input + s.cacheRead + s.cacheWrite
                    if totalInput > 0 && s.cacheRead > 0 {
                        let hitRate = Double(s.cacheRead) / Double(totalInput) * 100
                        StatRow(label: "Cache Hit Rate", value: String(format: "%.1f%%", hitRate), icon: "percent")
                    }
                }

                Section("Speed") {
                    let speed = vm.sessionOutputTokensPerSecond
                    StatRow(label: "Output Speed", value: speed > 0 ? String(format: "%.1f tok/s", speed) : "—", icon: "speedometer")
                }

                Section("Agent Loop") {
                    StatRow(label: "Total Loops", value: "\(s.loopCount)", icon: "repeat")
                }
            }
            .navigationTitle("Session Token Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func formatted(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

private struct StatRow: View {
    let label: LocalizedStringKey
    let value: String
    let icon: String
    var customIcon: Image?

    var body: some View {
        HStack {
            if let customIcon {
                Label {
                    Text(label)
                } icon: {
                    customIcon
                        .resizable()
                        .frame(width: 14, height: 14)
                }
            } else {
                Label(label, systemImage: icon)
            }
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

// MARK: - Empty Chat Directory Timeline

/// Onboarding view rendered in the center of a New Chat (no messages yet).
/// Shows the per-session vs cross-session directory layout under
/// `/var/minis/` as a 2-column folder grid so the user understands what's
/// available before typing.
///
/// Source-of-truth for the descriptions: AIChatViewModel.swift system-prompt
/// directory listing (`Shared directory /var/minis/ ...`). Keep them aligned
/// when either side changes.
private struct EmptyChatDirectoryTimeline: View {
    var onBrowse: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ChatColors.secondaryText)
                Text("Workspace layout")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ChatColors.secondaryText)
            }
            Text("Chats in the same group share one **workspace** named after the group; ungrouped chats keep an isolated workspace. **attachments**, **offloads**, and **browser** remain per chat.")
                .font(.system(size: 12))
                .foregroundStyle(ChatColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text("All chats share **shared**, **skills**, **memory**, and **mounts** — persistent across sessions.")
                .font(.system(size: 12))
                .foregroundStyle(ChatColors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(action: onBrowse) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Browse Chat Files")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(ChatColors.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(ChatColors.secondaryBg)
                    )
                    .overlay(
                        Capsule().stroke(ChatColors.toolBorder, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ChatColors.secondaryBg.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ChatColors.toolBorder, lineWidth: 0.5)
        )
        .fixedSize(horizontal: false, vertical: true)
    }
}


// MARK: - Session Loading Card

/// Three-dot carousel indicator: dots pulse in a staggered wave. The single
/// loading language for the session-entry path (loading card, in-place reload,
/// kernel boot) — replaces every system ProgressView spinner there, so the
/// old system spinner never appears after / alongside the new loading UI.
struct LoadingDotsView: View {
    var dotSize: CGFloat = 10
    var color: Color = .accentColor

    var body: some View {
        ThinkingOrb(.breathing, diameter: max(20, dotSize * 3.2), speed: 0.9)
            .colorMultiply(color)
            .frame(width: max(24, dotSize * 3.2), height: max(24, dotSize * 3.2))
            .accessibilityLabel(AppLocalized("Loading"))
    }
}

/// Loading placeholder shown while ENTERING a session whose messages haven't
/// loaded yet — replaces the bare system spinner for that first-open moment
/// (black screen → lone spinner → content snap). Just the bare three-dot
/// carousel, centered — no card container or label (visual-simplification
/// feedback: the rounded material box + "Loading conversation…" text read as
/// too heavy). The container's transition fades/scales it out when loading
/// completes. Reload paths with content on screen never show this — see the
/// isLoadingSession overlay in AIChatView.
private struct SessionLoadingCard: View {
    var body: some View {
        LoadingDotsView(dotSize: 8)
            .frame(height: 24)
    }
}

/// [voice-correction §6] Build the conversation context for a correction: the last user
/// message and the agent reply that followed it.
///
/// Reads the in-memory `messages` the chat is already rendering — §12.1 explicitly forbids
/// a DB query here, since this runs on the correction path. Both halves are truncated by
/// `ConversationContextTruncator` (500-char soft cap, extended to the next sentence
/// terminator so a quoted fragment never ends mid-sentence).
///
/// This is what lets correction work on a FRESH INSTALL. With both learned tables empty and
/// no context, the prompt has no evidence at all and the model correctly refuses to change
/// anything — which is exactly why the suggestion icon never appeared on a new device.
func voiceCorrectionContext(from messages: [ChatMessage]) -> ConversationContext {
    // Budgeted builder (2026-07-16): sentence-split + segment + rarity-rank the
    // recent turns, expanding the message count under a 5k-char budget, instead
    // of the original "last user + reply, first 500 chars each". §12.1 still
    // holds — this reads only the in-memory messages the chat is rendering.
    // Only real conversation turns feed the context. compactDivider and
    // systemInfo rows would otherwise be classified as "assistant" and leak
    // UI copy into the rare-terms digest.
    let source = messages
        .filter { $0.role == .user || $0.role == .assistant }
        .map { msg -> CorrectionSourceMessage in
            // Assistant turns keep their prose in `blocks` (text blocks), not
            // in `content` — reading only `content` silently dropped every AI
            // reply from the correction context. `content` can also hold a
            // stale FRAGMENT alongside full blocks (observed: a 34-char title
            // while the reply lived in blocks), so for assistant turns the
            // text blocks are the source of truth and `content` is only the
            // fallback. Tool/thinking/info blocks stay out — their payloads
            // are commands and traces, not conversational vocabulary.
            var text = msg.content
            if msg.role == .assistant, !msg.blocks.isEmpty {
                let blockText = msg.blocks
                    .filter { $0.kind == .text }
                    .map(\.content)
                    .joined(separator: "\n")
                if !blockText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = blockText
                }
            }
            return CorrectionSourceMessage(role: msg.role == .user ? .user : .assistant,
                                           text: TypedVocabularyBuilder.stripAttachmentMarkup(text))
        }
    return CorrectionContextBuilder.build(messages: source)
}

/// [T-browser-download-ux-v2] Sheet item for "Show in Files" from the
/// downloads panel: opens the file browser rooted at the session workspace
/// and highlights this filename.
struct DownloadLocateTarget: Identifiable {
    let filename: String
    var id: String { filename }
}

private struct ChatStopChoiceSheet: View {
    let onStopAll: () -> Void
    let onStopCurrent: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(AppLocalized("Stop running work?"))
                .font(.title2.weight(.semibold))
            Text(AppLocalized("Choose whether to stop all delegated work or only this conversation."))
                .font(.body)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            stopButton("Stop all sub agents", destructive: true, action: onStopAll)
            stopButton("Stop current conversation", destructive: true, action: onStopCurrent)

            Button(AppLocalized("Cancel"), role: .cancel, action: onCancel)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .padding(24)
        .minisChatSheetSize(.medium)
        .minisSheetGrabberHidden(false)
    }

    private func stopButton(_ title: String, destructive: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(AppLocalized(String.LocalizationValue(title)))
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .foregroundColor(destructive ? .red : .accentColor)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }
}

private struct ScheduledStopConfirmationSheet: View {
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AppLocalized("Scheduled Tasks Planned"))
                .font(.title2.weight(.semibold))
            Text(AppLocalized("This conversation has scheduled tasks planned. Stopping will also cancel them."))
                .font(.body)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(AppLocalized("Stop All"), role: .destructive, action: onStop)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)

            Button(AppLocalized("Cancel"), role: .cancel, action: onCancel)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .padding(24)
        .minisChatSheetSize(.medium)
        .minisSheetGrabberHidden(false)
    }
}

// MARK: - Composer send / stop button  [T-sub-agents-busy]

/// The composer's trailing button, in its own struct so it can observe
/// `AgentJobRegistry` directly.
///
/// The state it renders is "is this conversation still busy", which is NOT the
/// same as "is its own loop running". A background sub agent keeps working
/// after the parent's turn ends and posts its result back as a new turn, so
/// while one is alive the conversation is going to speak again — showing an
/// idle composer there tells the user it is finished when it is not, and takes
/// away the control that stops it.
private struct ChatSendButton: View {
    @ObservedObject var vm: AIChatViewModel
    let canSend: Bool
    let canEnqueue: Bool
    let onSend: () -> Void
    let onEnqueue: () -> Void

    @ObservedObject private var jobs = AgentJobRegistry.shared

    @State private var activeStopConfirmation: ChatStopConfirmation?

    /// True when this conversation owns a timer that will still fire.
    private var hasLiveScheduled: Bool {
        guard let sid = vm.sessionId else { return false }
        return jobs.hasLiveScheduledJobs(createdBy: sid)
    }

    /// True while a delegated sub agent of this conversation is still running.
    private var hasRunningSubAgent: Bool {
        guard let sid = vm.sessionId else { return false }
        return jobs.hasActiveChildren(parent: sid)
    }

    /// Busy = own loop running, or a sub agent still working for us.
    private var isBusy: Bool { vm.isProcessing || hasRunningSubAgent }

    var body: some View {
        // Queueing stays tied to the OWN loop: a message typed while only a
        // sub agent runs has nothing to queue behind — the parent is idle and
        // can take it right now.
        if vm.isProcessing && canEnqueue {
            Button(action: onEnqueue) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(ChatColors.sendButton)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(Text("Add to queue", comment: "VoiceOver label for the send button while a reply is generating"))
            .accessibilityHint(Text("Queues this message to send after the current reply finishes", comment: "VoiceOver hint for the queue button"))
        } else if isBusy && !canSend {
            // Stop. When only a sub agent is running, cancelling stops it
            // rather than a (non-existent) reply — vm.cancel() covers both,
            // and the label says which one the user is stopping.
            Button {
                // [T-scheduled-stop-confirm] Stop now also cancels this
                // conversation's scheduled tasks (see AIChatViewModel.cancel),
                // which is a bigger, less reversible action than stopping a
                // reply — a loop the user set up hours ago disappears. Confirm
                // ONLY when there is actually one to lose; a plain "stop the
                // reply" keeps its immediate, un-prompted behaviour.
                if hasLiveScheduled {
                    activeStopConfirmation = .scheduled
                } else if hasRunningSubAgent {
                    activeStopConfirmation = .delegated
                } else {
                    vm.cancel()
                }
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.red)
            }
            // Hosted here rather than on the chat root: this button owns the
            // decision, and the existing "Task Running" alert up there belongs
            // to a different action (New Chat from the "…" menu), so the two
            // can never contend — they are driven by separate flags and
            // separate user gestures.
            .sheet(item: $activeStopConfirmation) { confirmation in
                switch confirmation {
                case .delegated:
                    ChatStopChoiceSheet(
                        onStopAll: {
                            activeStopConfirmation = nil
                            if let sid = vm.sessionId {
                                _ = AgentJobRegistry.shared.cancelAll(parent: sid, reason: "user_stop_all", silent: true)
                            }
                            vm.cancel()
                        },
                        onStopCurrent: {
                            activeStopConfirmation = nil
                            vm.cancel()
                        },
                        onCancel: { activeStopConfirmation = nil }
                    )
                case .scheduled:
                    ScheduledStopConfirmationSheet(
                        onStop: {
                            activeStopConfirmation = nil
                            vm.cancel()
                        },
                        onCancel: { activeStopConfirmation = nil }
                    )
                }
            }
            .accessibilityLabel(vm.isProcessing
                ? Text("Stop generating", comment: "VoiceOver label for the stop button")
                : Text("Stop sub agents", comment: "VoiceOver label for the stop button while only background sub agents are running"))
            .accessibilityHint(Text("Stops the reply that is being generated", comment: "VoiceOver hint for the stop button"))
        } else {
            // Typing while a sub agent runs must still be sendable: the user
            // may want to redirect it, and the parent loop is free to answer.
            Button(action: onSend) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(canSend ? ChatColors.sendButton : ChatColors.sendButtonDisabled)
            }
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(Text("Send", comment: "VoiceOver label for the send button"))
        }
    }
}

/// [T-ios-crash-objectdestroy-composer-uaf] Action relay for the composer's
/// key callbacks, the same pattern as ContentView's FABActionChannel.
///
/// PastableTextView stores its callbacks as escaping closures. When those
/// closures captured AIChatView (instance-method references such as
/// `handleReturnKey`, or `vm` read through `self`), each one dragged a whole
/// AIChatView copy into a heap context; SwiftUI graph teardown then destroyed
/// that stale copy after its @State storage was gone — the
/// `objectdestroy.NNTm` use-after-free seen under `destroy for
/// PastableTextView`. Routing through a class with a stable lifetime means the
/// stored closures capture only this one reference.
@MainActor
final class ComposerActionChannel {
    enum Action { case returnKey, arrowUp, arrowDown, tab, caret(Int) }
    var handler: ((Action) -> Bool)?
    /// Returns the handler's "consumed" answer (false when not wired yet, so
    /// an early arrow/tab key keeps its default text-view behaviour).
    @discardableResult
    func send(_ action: Action) -> Bool { handler?(action) ?? false }
}

private struct MinisSessionSearchRow: Identifiable {
    let id: String
    let role: String
    let text: String
}

private struct MinisSessionSearchSheet: View {
    let rows: [MinisSessionSearchRow]
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var matches: [MinisSessionSearchRow] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        return rows.filter { $0.text.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        MinisNavigationContainer {
            List {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Enter text to search this conversation.")
                } else if matches.isEmpty {
                    Text("No matching messages")
                } else {
                    ForEach(matches) { row in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(row.role).font(.caption).foregroundColor(.secondary)
                            Text(row.text).textSelection(.enabled)
                        }
                    }
                }
            }
            .searchable(text: $query)
            .navigationTitle("Search in Conversation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct MinisSessionActionsMenu: View {
    let keepAwake: Bool
    let screenSaverNow: Bool
    let onShare: () -> Void
    let onSearch: () -> Void
    let onToggleAwake: () -> Void
    let onToggleScreenSaver: () -> Void

    var body: some View {
        Menu {
            Button(action: onShare) {
                Label("Share Conversation", systemImage: "square.and.arrow.up")
            }
            Button(action: onSearch) {
                Label("Search in Conversation", systemImage: "magnifyingglass")
            }
            Button(action: onToggleAwake) {
                Label("Keep Screen Awake", systemImage: keepAwake ? "checkmark.circle.fill" : "sun.max")
            }
            Button(action: onToggleScreenSaver) {
                Label("Use Screen Saver", systemImage: screenSaverNow ? "checkmark.circle.fill" : "moon")
            }
        } label: { Image(systemName: "ellipsis.circle") }
    }
}

private struct MinisSessionPresentationModifier: ViewModifier {
    @Binding var showingSearch: Bool
    @Binding var exportURL: URL?
    @Binding var exportError: String?
    let rows: [MinisSessionSearchRow]

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingSearch) {
                MinisSessionSearchSheet(rows: rows)
            }
            .sheet(item: $exportURL) { url in
                MinisShareSheet(url: url)
            }
            .alert("Export Failed", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("OK") { exportError = nil }
            } message: { Text(exportError ?? "") }
    }
}

// iOS 15 starts at the newest edge of the transcript. Native offset zero is
// already the latest position: cold load and preview → full history never
// issue scrollTo/contentOffset commands or wait for estimated row heights.
struct MinisLegacyTranscript: View, Equatable {
    // Both hosts already observe the VM. The equatable boundary is fed only
    // structural changes; each row and block still observes its own object.
    let vm: AIChatViewModel
    let bottomInset: CGFloat
    let readOnly: Bool
    let chatSearch: ChatSearchController?
    let groupSoul: GroupSoulIdentity?
    let navigationUnderlap: Bool
    let navigationUnderlapHeight: CGFloat
    let pinsReplyStart: Bool
    private struct Inputs: Equatable {
        let messages: UInt64
        let snapshots: UInt64
        let anchorRequest: UInt
        let sessionID: String?
        let processing: Bool
        let compacting: Bool
        let loading: Bool
        let restoring: Bool
        let historyReady: Bool
        let commandStartTime: Date?
        let browserPool: ObjectIdentifier
    }
    private let inputs: Inputs

    @MainActor
    init(vm: AIChatViewModel, bottomInset: CGFloat, readOnly: Bool = false,
         chatSearch: ChatSearchController? = nil, groupSoul: GroupSoulIdentity? = nil,
         navigationUnderlap: Bool = false, navigationUnderlapHeight: CGFloat = 0,
         pinsReplyStart: Bool = true) {
        self.vm = vm
        self.bottomInset = bottomInset
        self.readOnly = readOnly
        self.chatSearch = chatSearch
        self.groupSoul = groupSoul
        self.navigationUnderlap = navigationUnderlap
        self.navigationUnderlapHeight = navigationUnderlapHeight
        self.pinsReplyStart = pinsReplyStart
        inputs = Inputs(messages: vm.legacyMessageListRevision, snapshots: vm.legacyToolSnapshotRevision,
                        anchorRequest: vm.latestSessionAnchorRequest, sessionID: vm.sessionId,
                        processing: vm.isProcessing, compacting: vm.isCompacting,
                        loading: vm.isLoadingSession, restoring: vm.isRestoringFullHistory,
                        historyReady: vm.agentHistoryLoaded,
                        commandStartTime: vm.commandStartTime, browserPool: ObjectIdentifier(vm.browserTabPool))
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.vm === rhs.vm && lhs.bottomInset == rhs.bottomInset && lhs.readOnly == rhs.readOnly
            && lhs.chatSearch === rhs.chatSearch && lhs.groupSoul == rhs.groupSoul
            && lhs.navigationUnderlap == rhs.navigationUnderlap
            && lhs.navigationUnderlapHeight == rhs.navigationUnderlapHeight
            && lhs.pinsReplyStart == rhs.pinsReplyStart && lhs.inputs == rhs.inputs
    }
    @State private var searchNavigationGeneration = 0
    @State private var toolDetail: MinisLegacyToolDetailTarget?
    @State private var displayStart = 0
    @State private var browseEndIndex: Int?
    @State private var legacyFollowing = true
    @State private var browseStatus: (running: Bool, compacting: Bool)?
    @State private var pendingHistoryJump: UUID?
    @State private var pageAnchors = MinisLegacyPageAnchors()
    @State private var pageRevision: UInt = 0
    @State private var loadingDatabasePage = false
    // Keep the iOS 15 transcript window to 32 messages. This path uses
    // a SwiftUI LazyVStack of UIKit text views; smaller windows bound live
    // TextKit/CoreGraphics glyph state without truncating persisted history.
    private let displayPageSize = 32
    private let displayPageStep = 32

    /// The SwiftUI iOS 15 renderer uses the same complete VM history as the
    /// model, but only builds row views for the selected display window.
    private var displayMessages: [ChatMessage] {
        let count = vm.messages.count
        guard count > 0 else { return [] }
        if legacyFollowing {
            let lower = max(0, count - displayPageSize)
            return Array(vm.messages[lower..<count])
        }
        let end = min(count - 1, max(0, browseEndIndex ?? count - 1))
        let start = min(max(0, displayStart), end)
        return Array(vm.messages[start...end])
    }

    private func resetDisplayWindowToLatest() {
        displayStart = max(0, vm.messages.count - displayPageSize)
        browseEndIndex = vm.messages.count - 1
        legacyFollowing = true
        browseStatus = nil
        pendingHistoryJump = nil
    }

    private func beginHistoryBrowse() {
        if legacyFollowing {
            displayStart = max(0, vm.messages.count - displayPageSize)
            browseEndIndex = vm.messages.count - 1
            browseStatus = (vm.isProcessing || vm.isCompacting, vm.isCompacting)
            legacyFollowing = false
        }
    }

    private func revealHistoryMessage(_ id: UUID) {
        guard let index = vm.messages.firstIndex(where: { $0.id == id }) else { return }
        beginHistoryBrowse()
        displayStart = min(index, displayStart)
        browseEndIndex = max(index, browseEndIndex ?? index)
        if vm.isNearBottom { vm.isNearBottom = false }
        if vm.isAtFirstTurn { vm.isAtFirstTurn = false }
        pendingHistoryJump = id
    }

    private func loadOlderDisplayPageIfNeeded(isAtOldestEdge: Bool) -> Bool {
        guard isAtOldestEdge, !legacyFollowing, !vm.isLoadingSession, !vm.messages.isEmpty else { return false }
        let resolvedStart = min(max(0, displayStart), vm.messages.count - 1)
        if resolvedStart == 0 {
            guard vm.historyPageOlderCursor != nil else {
                if !vm.isAtFirstTurn { vm.isAtFirstTurn = true }
                return false
            }
            guard !loadingDatabasePage, !vm.isLoadingOlderHistoryPage else { return false }
            loadingDatabasePage = true
            Task { @MainActor in
                let oldCount = vm.messages.count
                let loaded = await vm.loadOlderDisplayPage()
                loadingDatabasePage = false
                guard loaded else { return }
                let inserted = max(0, vm.messages.count - oldCount)
                guard inserted > 0 else { return }
                // Keep one overlap from the prior window so its captured native
                // anchor remains in the diff and UIKit can preserve the viewport.
                displayStart = 0
                browseEndIndex = min(vm.messages.count - 1, max(displayPageSize - 1, inserted))
                pageRevision &+= 1
                vm.isAtFirstTurn = vm.historyPageOlderCursor == nil
            }
            return true
        }
        let target = max(0, resolvedStart - displayPageStep)
        let lower = max(0, target - 24)
        let aligned = (lower..<target).last(where: { vm.messages[$0].isUserTurnAnchor }) ?? target
        guard aligned < resolvedStart else { return false }
        // Append at the native far edge of the inverted stack, without
        // issuing an automatic scroll command or replacing existing IDs.
        displayStart = aligned
        pageRevision &+= 1
        if vm.isAtFirstTurn { vm.isAtFirstTurn = false }
        return true
    }
    private let bottomAnchor = "legacyTranscriptBottom"

    var body: some View {
        let rows = displayMessages
        let status = browseStatus ?? (running: vm.isProcessing || vm.isCompacting, compacting: vm.isCompacting)
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // Native TOP is the visual BOTTOM after inversion.
                        // bottomInset already includes the measured composer,
                        // tool preview and 8pt clearance. Do not add the 20pt
                        // message spacing to this tail spacer a second time.
                        Color.clear.frame(height: max(1, bottomInset))
                            .id(bottomAnchor)
                        if status.running {
                            HStack(spacing: 8) {
                                ThinkingOrb(status.compacting ? .weaving : .working,
                                            size: .small, speed: 0.8)
                                    .accessibilityHidden(true)
                                Text(status.compacting ? "正在整理上下文…" : "模型任务运行中（请求或工具处理中）…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            .rotationEffect(.degrees(180))
                        }
                        ForEach(rows.reversed()) { message in
                            MinisLegacyTranscriptRow(
                                message: message, vm: vm, readOnly: readOnly,
                                detailTarget: $toolDetail, groupSoul: groupSoul,
                                messageIdentity: ObjectIdentifier(message),
                                sessionID: inputs.sessionID,
                                actionsBlocked: inputs.processing || inputs.restoring || !inputs.historyReady,
                                isActiveMessage: inputs.processing && vm.messages.last?.id == message.id,
                                commandStartTime: inputs.commandStartTime,
                                snapshotsRevision: inputs.snapshots, browserPoolID: inputs.browserPool,
                                messageListRevision: message.error == nil ? nil : inputs.messages
                            )
                                .equatable()
                                .environment(\.chatSearchHighlights, chatSearch?.highlights)
                                .environment(\.chatSearchMessageId, message.id)
                                .rotationEffect(.degrees(180))
                                // Native top is visual bottom. Keep 20pt
                                // between messages, not after the newest edge.
                                .padding(.top, (message.id == rows.last?.id && !status.running) ? 0 : 20)
                                .background(MinisLegacyPageRowMarker(id: message.id, anchors: pageAnchors))
                                .id(message.id)
                        }
                        // The legacy viewport underlaps the navigation blur.
                        // Keep the oldest edge below the bar while allowing
                        // intermediate messages to actually pass behind it.
                        Color.clear.frame(height: 32 + (navigationUnderlap ? max(0, navigationUnderlapHeight) : 0))
                    }
                    .frame(width: max(0, viewport.size.width - 36), alignment: .leading)
                    .padding(.horizontal, 18)
                    .background(MinisLegacyScrollFollow(
                        replyID: pinsReplyStart && inputs.processing && !inputs.restoring && vm.messages.last?.role == .assistant ? vm.messages.last?.id : nil,
                        canRevealOlder: vm.historyPageOlderCursor != nil || (legacyFollowing
                            ? max(0, vm.messages.count - displayPageSize) : displayStart) > 0,
                        anchors: pageAnchors,
                        pageRevision: pageRevision,
                        onInteractionBegan: {
                            if pendingHistoryJump != nil {
                                searchNavigationGeneration &+= 1
                                pendingHistoryJump = nil
                            }
                        },
                        onFollowingChanged: { follows in
                            guard inputs.anchorRequest == vm.latestSessionAnchorRequest else { return }
                            if legacyFollowing != follows {
                                if follows {
                                    resetDisplayWindowToLatest()
                                } else {
                                    beginHistoryBrowse()
                                }
                            }
                            if vm.isNearBottom != follows { vm.isNearBottom = follows }
                            if follows && vm.isAtFirstTurn { vm.isAtFirstTurn = false }
                        },
                        onOlderEdge: { atOlderEdge in loadOlderDisplayPageIfNeeded(isAtOldestEdge: atOlderEdge) }
                    ))
                }
                // The inverted viewport is a layout transform, not a user
                // transition. Keep context-menu dismissal and navigation
                // re-entry from animating the entire transcript back upright.
                .rotationEffect(.degrees(180))
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                .frame(width: viewport.size.width, height: viewport.size.height)
                .clipped()
                // Re-entry recreates only this native scroll viewport at offset
                // zero. It never animates a preserved top/mid-history offset.
                .id(vm.latestSessionAnchorRequest)
                .onAppear {
                    resetDisplayWindowToLatest()
                    if !vm.isNearBottom { vm.isNearBottom = true }
                    chatSearch?.onNavigate = { hit in
                        revealHistoryMessage(hit.key.messageId)
                    }
                }
                .onDisappear {
                    chatSearch?.onNavigate = nil
                    pendingHistoryJump = nil
                    searchNavigationGeneration &+= 1
                }
                .onChange(of: pendingHistoryJump) { target in
                    guard let target else { return }
                    let generation = searchNavigationGeneration
                    DispatchQueue.main.async {
                        guard pendingHistoryJump == target, generation == searchNavigationGeneration else { return }
                        guard !pageAnchors.userOwnsScroll,
                              vm.messages.contains(where: { $0.id == target }) else {
                            pendingHistoryJump = nil
                            return
                        }
                        pageAnchors.cancelPageCorrection?()
                        proxy.scrollTo(target, anchor: target == vm.messages.first?.id ? .bottom : .center)
                        pendingHistoryJump = nil
                    }
                }
                .onChange(of: vm.latestSessionAnchorRequest) { _ in
                    resetDisplayWindowToLatest()
                    if !vm.isNearBottom { vm.isNearBottom = true }
                }
                // User actions can interrupt momentum; an active touch on
                // the transcript still takes priority over a jump.
                .onReceive(vm.forceScrollToBottom) { _ in
                    guard !pageAnchors.userIsDragging else { return }
                    pageAnchors.cancelPageCorrection?()
                    resetDisplayWindowToLatest()
                    if !vm.isNearBottom { vm.isNearBottom = true }
                    withAnimation(MinisMotion.transition) {
                        proxy.scrollTo(bottomAnchor, anchor: .top)
                    }
                }
                .onReceive(vm.forceScrollToTop) { _ in
                    if let first = vm.messages.first?.id { revealHistoryMessage(first) }
                }
            }
        }
        // Lazy rows are recycled while streaming/resizing. A sheet owned by
        // a row could lose its presenter as the child task publishes. Own the
        // selection and a nonempty snapshot at the stable transcript instead.
        .sheet(item: $toolDetail) { target in
            ToolLiveSheet(toolBlocks: target.blocks,
                          initialIdx: target.index,
                          toolSnapshots: vm.toolSnapshots, browserPool: vm.browserTabPool)
                .environmentObject(vm)
                .environment(\.chatSessionId, vm.sessionId)
        }
    }
}

private struct MinisLegacyToolDetailTarget: Identifiable {
    let id: UUID
    let blocks: [AssistantBlock]
    let index: Int
}

private struct MinisContextMenuAction {
    let title: String
    let image: String?
    let isEnabled: Bool
    let action: () -> Void
}

/// iOS 15 bridge for the inverted transcript. SwiftUI's contextMenu preview is
/// composed inside the double-rotated tree; UIContextMenuInteraction presents
/// its platter in UIKit's detached menu window, so the lift and release stay
/// upright and are not coupled to the transcript transform.
private struct MinisInvertedContextMenuBridge: UIViewRepresentable {
    let actions: [MinisContextMenuAction]
    let previewText: String

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> ContextMenuHostView {
        let view = ContextMenuHostView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        view.attach(to: context.coordinator)
        return view
    }

    func updateUIView(_ view: ContextMenuHostView, context: Context) {
        context.coordinator.parent = self
    }

    final class ContextMenuHostView: UIView {
        private weak var coordinator: Coordinator?
        private var interaction: UIContextMenuInteraction?

        func attach(to coordinator: Coordinator) {
            guard self.coordinator !== coordinator else { return }
            if let interaction { removeInteraction(interaction) }
            self.coordinator = coordinator
            let interaction = UIContextMenuInteraction(delegate: coordinator)
            self.interaction = interaction
            addInteraction(interaction)
        }
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: MinisInvertedContextMenuBridge

        init(parent: MinisInvertedContextMenuBridge) {
            self.parent = parent
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            let actions = parent.actions.map { item in
                let perform = item.action
                return UIAction(
                    title: item.title,
                    image: item.image.flatMap { UIImage(systemName: $0) },
                    attributes: item.isEnabled ? [] : [.disabled]
                ) { _ in
                    perform()
                }
            }
            let menu = UIMenu(title: "", options: .displayInline, children: actions)
            let previewText = parent.previewText
            return UIContextMenuConfiguration(
                identifier: nil,
                previewProvider: {
                    let controller = UIHostingController(
                        rootView: MinisInvertedContextMenuPreviewCard(text: previewText)
                    )
                    controller.view.backgroundColor = .clear
                    return controller
                },
                actionProvider: { _ in menu }
            )
        }
    }
}

private struct MinisInvertedContextMenuPreviewCard: View {
    let text: String

    var body: some View {
        Text(text.isEmpty ? " " : String(text.prefix(600)))
            .font(.system(size: 15.5))
            .foregroundStyle(ChatColors.primaryText)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 320, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(UIColor.tertiarySystemFill))
            )
            .shadow(color: .black.opacity(0.14), radius: 14, x: 0, y: 8)
            .environment(\.layoutDirection, .leftToRight)
    }
}

private struct MinisLegacyUserMessageActions: ViewModifier {
    let messageID: UUID
    let text: String
    let isQueued: Bool
    let readOnly: Bool
    let actionsBlocked: Bool
    let vm: AIChatViewModel
    @State private var showDeleteConfirm = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .contentShape(Rectangle())
                .contextMenu {
                    messageButtons
                }
                .alert("删除消息？", isPresented: $showDeleteConfirm) {
                    Button("取消", role: .cancel) {}
                    Button("删除", role: .destructive) { vm.deleteFromMessage(messageID) }
                } message: {
                    Text("此消息及其后的消息将被删除，且无法撤销。")
                }
        } else {
            content
                .contentShape(Rectangle())
                .overlay {
                    MinisInvertedContextMenuBridge(
                        actions: [
                            MinisContextMenuAction(title: "添加到待办", image: "checklist",
                                isEnabled: !readOnly && !text.isEmpty) {
                                MinisTodoRouter.shared.capture(text, session: vm.sessionId)
                            },
                            MinisContextMenuAction(
                                title: "编辑并重发（替换后续记录）",
                                image: "pencil",
                                isEnabled: !readOnly && !actionsBlocked && !isQueued
                            ) { vm.editMessage(messageID) },
                            MinisContextMenuAction(
                                title: "从此处重发（替换后续记录）",
                                image: "arrow.clockwise",
                                isEnabled: !readOnly && !actionsBlocked && !isQueued
                            ) { vm.retryFromMessage(messageID) },
                            MinisContextMenuAction(
                                title: "删除消息",
                                image: "trash",
                                isEnabled: !readOnly && !actionsBlocked && !isQueued
                            ) { showDeleteConfirm = true },
                            MinisContextMenuAction(
                                title: "拷贝",
                                image: "doc.on.doc",
                                isEnabled: !text.isEmpty
                            ) { UIPasteboard.general.string = text }
                        ],
                        previewText: text
                    )
                    .allowsHitTesting(true)
                }
                .alert("删除消息？", isPresented: $showDeleteConfirm) {
                    Button("取消", role: .cancel) {}
                    Button("删除", role: .destructive) { vm.deleteFromMessage(messageID) }
                } message: {
                    Text("此消息及其后的消息将被删除，且无法撤销。")
                }
        }
    }

    @ViewBuilder
    private var messageButtons: some View {
        if !readOnly && !text.isEmpty {
            Button { MinisTodoRouter.shared.capture(text, session: vm.sessionId) } label: {
                Label("添加到待办", systemImage: "checklist")
            }
        }
        Button {
            vm.editMessage(messageID)
        } label: {
            Label("编辑并重发（替换后续记录）", systemImage: "pencil")
        }
        .disabled(readOnly || actionsBlocked || isQueued)
        Button {
            vm.retryFromMessage(messageID)
        } label: {
            Label("从此处重发（替换后续记录）", systemImage: "arrow.clockwise")
        }
        .disabled(readOnly || actionsBlocked || isQueued)
        Button(role: .destructive) {
            showDeleteConfirm = true
        } label: {
            Label("删除消息", systemImage: "trash")
        }
        .disabled(readOnly || actionsBlocked || isQueued)
        Button {
            UIPasteboard.general.string = text
        } label: {
            Label("拷贝", systemImage: "doc.on.doc")
        }
        .disabled(text.isEmpty)
    }
}

// Lightweight row markers are owned by SwiftUI. The registry never retains a
// row or subscribes to per-frame layout/scroll notifications.
private final class MinisLegacyPageAnchors {
    weak var scrollView: UIScrollView?
    var cancelPageCorrection: (() -> Void)?
    var userOwnsScroll: Bool { userIsDragging || scrollView?.isDecelerating == true }
    var userIsDragging: Bool {
        guard let scroll = scrollView else { return false }
        return scroll.isTracking || scroll.isDragging
            || scroll.panGestureRecognizer.state == .began
            || scroll.panGestureRecognizer.state == .changed
    }

    private let rows = NSMapTable<NSUUID, UIView>(keyOptions: .strongMemory, valueOptions: .weakMemory)

    func replyTop(_ id: UUID, in scroll: UIScrollView) -> CGFloat? {
        guard let row = rows.object(forKey: id as NSUUID), row.isDescendant(of: scroll) else { return nil }
        return row.convert(row.bounds, to: scroll).maxY
    }
    func register(_ id: UUID, view: UIView) { rows.setObject(view, forKey: id as NSUUID) }
    func unregister(_ id: UUID, view: UIView) {
        let key = id as NSUUID
        if rows.object(forKey: key) === view { rows.removeObject(forKey: key) }
    }
    func capture(in scroll: UIScrollView) -> (id: UUID, y: CGFloat)? {
        let low = scroll.contentOffset.y + scroll.adjustedContentInset.top
        let high = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom
        var best: (id: UUID, y: CGFloat, edge: CGFloat)?
        for case let key as NSUUID in rows.keyEnumerator().allObjects {
            guard let row = rows.object(forKey: key), row.isDescendant(of: scroll) else { continue }
            let rect = row.convert(row.bounds, to: scroll)
            guard rect.height > 0, rect.maxY > low, rect.minY < high else { continue }
            // The viewport is inverted: largest native Y is visually highest.
            if best.map({ $0.edge < rect.maxY }) ?? true {
                best = (key as UUID, rect.minY - scroll.contentOffset.y, rect.maxY)
            }
        }
        return best.map { (id: $0.id, y: $0.y) }
    }
    func restore(_ anchor: (id: UUID, y: CGFloat), in scroll: UIScrollView) {
        guard let row = rows.object(forKey: anchor.id as NSUUID), row.isDescendant(of: scroll) else { return }
        let rect = row.convert(row.bounds, to: scroll)
        let low = -scroll.adjustedContentInset.top
        let high = max(low, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let offset = min(high, max(low, rect.minY - anchor.y))
        let pixel = 1 / (scroll.window?.screen.scale ?? 2)
        if abs(scroll.contentOffset.y - offset) > pixel {
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: offset), animated: false)
        }
    }
}

private struct MinisLegacyPageRowMarker: UIViewRepresentable {
    let id: UUID
    let anchors: MinisLegacyPageAnchors
    final class Coordinator {
        var id: UUID?
        weak var anchors: MinisLegacyPageAnchors?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.id != id || coordinator.anchors !== anchors {
            if let previous = coordinator.id { coordinator.anchors?.unregister(previous, view: view) }
            coordinator.id = id
            coordinator.anchors = anchors
            anchors.register(id, view: view)
        }
    }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        if let id = coordinator.id { coordinator.anchors?.unregister(id, view: view) }
    }
}

// Observe SwiftUI's native scroll view without replacing its delegate. The
// inverted list follows the newest edge naturally. This probe only allows
// an anchor correction for a committed older-page insertion.
private func legacyShouldFollowNewest(atNewest: Bool, atOldest: Bool,
                                      hasOlderPage: Bool, draggedTowardHistory: Bool) -> Bool {
    // Edge thresholds can overlap on a short page. A pull toward history
    // must not be mistaken for a return to the latest messages.
    atNewest && !(atOldest && hasOlderPage && draggedTowardHistory)
}

private struct MinisLegacyScrollFollow: UIViewRepresentable {
    let replyID: UUID?
    let canRevealOlder: Bool
    let anchors: MinisLegacyPageAnchors
    let pageRevision: UInt
    let onInteractionBegan: () -> Void
    let onFollowingChanged: (Bool) -> Void
    let onOlderEdge: (Bool) -> Bool

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.replyID = replyID
        view.canRevealOlder = canRevealOlder
        view.anchors = anchors
        view.onInteractionBegan = onInteractionBegan
        view.commitPage(pageRevision)
        view.onFollowingChanged = onFollowingChanged
        view.onOlderEdge = onOlderEdge
        view.connectIfNeeded()
    }
    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.stop()
        view.onInteractionBegan = nil
        view.onFollowingChanged = nil
        view.onOlderEdge = nil
    }

    final class Probe: UIView {
        var replyID: UUID? {
            didSet { if oldValue != replyID { heldReply = nil; releasedReply = nil } }
        }
        private var heldReply: UUID?
        private var releasedReply: UUID?

        private func holdReplyStart() {
            guard let scroll = scrollView, let replyID, releasedReply != replyID,
                  scroll.bounds.height > 0, !userInteractionActive, anchors?.userOwnsScroll == false,
                  let top = anchors?.replyTop(replyID, in: scroll) else { return }
            let y = top - scroll.bounds.height + scroll.adjustedContentInset.bottom
            let newest = -scroll.adjustedContentInset.top
            guard y >= newest, heldReply == replyID || abs(scroll.contentOffset.y - newest) <= 2 else { return }
            if heldReply == nil {
                heldReply = replyID
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window != nil, self.heldReply == replyID else { return }
                    self.onFollowingChanged?(false)
                }
            }
            if abs(scroll.contentOffset.y - y) > 0.5 { scroll.contentOffset.y = y }
        }
        var canRevealOlder = false {
            didSet { if canRevealOlder != oldValue { updateBounce() } }
        }
        var anchors: MinisLegacyPageAnchors? {
            didSet {
                guard oldValue !== anchors else { return }
                if let scroll = scrollView, oldValue?.scrollView === scroll {
                    oldValue?.scrollView = nil
                    oldValue?.cancelPageCorrection = nil
                }
                bindAnchors()
            }
        }
        private func bindAnchors() {
            guard let scroll = scrollView else { return }
            anchors?.scrollView = scroll
            anchors?.cancelPageCorrection = { [weak self] in
                self?.invalidatePageCorrection()
            }
        }

        private func invalidatePageCorrection() {
            gestureGeneration &+= 1
            pendingPageAnchor = nil
            olderEdgePending = false
        }

        var onInteractionBegan: (() -> Void)?
        private var nativeAlwaysBounce = false
        private var draggedTowardHistory = false

        private func updateBounce() {
            guard let scroll = scrollView else { return }
            let enabled = nativeAlwaysBounce || canRevealOlder
            if scroll.alwaysBounceVertical != enabled { scroll.alwaysBounceVertical = enabled }
        }
        private var appliedPageRevision: UInt?
        private var pendingPageAnchor: (id: UUID, y: CGFloat)?
        private var gestureGeneration: UInt = 0

        // A correction is only allowed for an explicit older-page insertion.
        // The same marker has to survive the commit in the same scroll view.
        func commitPage(_ revision: UInt) {
            guard appliedPageRevision != revision else { return }
            appliedPageRevision = revision
            guard let anchor = pendingPageAnchor else { return }
            pendingPageAnchor = nil
            let generation = gestureGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.appliedPageRevision == revision,
                      self.gestureGeneration == generation, self.window != nil,
                      let scroll = self.scrollView,
                      !self.userInteractionActive, self.anchors?.userOwnsScroll == false else { return }
                scroll.layoutIfNeeded()
                guard self.gestureGeneration == generation, self.anchors?.userOwnsScroll == false else { return }
                self.anchors?.restore(anchor, in: scroll)
            }
        }
        var onFollowingChanged: ((Bool) -> Void)?
        var onOlderEdge: ((Bool) -> Bool)?
        private weak var scrollView: UIScrollView?
        private var userInteractionActive = false
        private var updateScheduled = false
        private var olderEdgePending = false
        // Only checks for the terminal UIKit drag/deceleration event; idle
        // screens have no timer and this never moves the content.
        private var interactionEndCheck: DispatchWorkItem?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { stop() } else { connectIfNeeded() }
        }
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            connectIfNeeded()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            connectIfNeeded()
            holdReplyStart()
        }
        func connectIfNeeded() {
            guard window != nil, scrollView == nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            guard let scroll = ancestor as? UIScrollView else { return }
            scrollView = scroll
            bindAnchors()
            nativeAlwaysBounce = scroll.alwaysBounceVertical
            updateBounce()
            scroll.keyboardDismissMode = .interactive
            // Do not observe contentOffset: KVO fires every display frame and
            // queues a main-actor sample while the user is dragging. The pan
            // recognizer plus the existing short deceleration-end probe are
            // sufficient to determine the final following state.
            scroll.panGestureRecognizer.addTarget(self, action: #selector(panChanged(_:)))
        }
        func stop() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(panChanged(_:)))
            interactionEndCheck?.cancel()
            interactionEndCheck = nil
            if let scroll = scrollView {
                if scroll.alwaysBounceVertical != nativeAlwaysBounce {
                    scroll.alwaysBounceVertical = nativeAlwaysBounce
                }
                if anchors?.scrollView === scroll {
                    anchors?.scrollView = nil
                    anchors?.cancelPageCorrection = nil
                }
            }
            scrollView = nil
            invalidatePageCorrection()
            userInteractionActive = false
        }
        @objc private func panChanged(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began, .changed:
                if pan.state == .began || !userInteractionActive {
                    invalidatePageCorrection()
                    releasedReply = replyID
                    heldReply = nil
                    draggedTowardHistory = false
                    let wasInteracting = userInteractionActive
                    userInteractionActive = true
                    onInteractionBegan?()
                    if !wasInteracting { onFollowingChanged?(false) }
                }
            case .ended, .cancelled, .failed:
                if let window = scrollView?.window {
                    // The transcript is inverted, not the screen. Pulling
                    // down on screen moves the viewport toward older rows.
                    draggedTowardHistory = pan.state == .ended && pan.translation(in: window).y > 3
                }
                // Do not enqueue a main-actor sample for every changed event.
                // The UIScrollView will continue decelerating; sample() polls
                // only after the gesture ends until UIKit reports it settled.
                scheduleUpdate()
            default:
                break
            }
        }
        private func scheduleUpdate() {
            guard !updateScheduled else { return }
            updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateScheduled = false
                self.sample()
            }
        }
        private func checkInteractionEnd() {
            guard interactionEndCheck == nil else { return }
            let check = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.interactionEndCheck = nil
                self.sample()
            }
            interactionEndCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0, execute: check)
        }
        private func sample() {
            guard window != nil, let scroll = scrollView, scroll.bounds.height > 0 else { return }
            let moving = scroll.isTracking || scroll.isDragging || scroll.isDecelerating
                || anchors?.userOwnsScroll == true
            if moving {
                if userInteractionActive { checkInteractionEnd() }
                return
            }
            interactionEndCheck?.cancel()
            interactionEndCheck = nil
            guard userInteractionActive else { return }
            userInteractionActive = false
            // In inverted native coordinates, the newest edge is the TOP.
            let newestOffset = -scroll.adjustedContentInset.top
            let oldestOffset = max(newestOffset,
                                   scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            let atNewest = abs(scroll.contentOffset.y - newestOffset) <= 24
            let isAtOldestEdge = scroll.contentOffset.y >= oldestOffset - 8
            let shouldFollow = legacyShouldFollowNewest(atNewest: atNewest, atOldest: isAtOldestEdge,
                                                        hasOlderPage: canRevealOlder, draggedTowardHistory: draggedTowardHistory)
            onFollowingChanged?(shouldFollow)
            if isAtOldestEdge, !olderEdgePending {
                olderEdgePending = true
                // The real oldest edge still updates the top-arrow state.
                // Only an actual insertion may arm a correction.
                pendingPageAnchor = canRevealOlder ? anchors?.capture(in: scroll) : nil
                if onOlderEdge?(true) != true { pendingPageAnchor = nil }
            } else if !isAtOldestEdge {
                pendingPageAnchor = nil
                olderEdgePending = false
            }
        }
    }
}

private struct MinisLegacyTranscriptRow: View, Equatable {
    @ObservedObject var message: ChatMessage
    // Only captured renderer inputs participate in parent-driven refreshes.
    let vm: AIChatViewModel
    var readOnly = false
    @ObservedObject private var fontSettings = FontSettings.shared
    @State private var highlightedBlockId: UUID?
    @Binding var detailTarget: MinisLegacyToolDetailTarget?
    var groupSoul: GroupSoulIdentity? = nil
    let messageIdentity: ObjectIdentifier
    let sessionID: String?
    let actionsBlocked: Bool
    let isActiveMessage: Bool
    let commandStartTime: Date?
    let snapshotsRevision: UInt64
    let browserPoolID: ObjectIdentifier
    let messageListRevision: UInt64?
    @State private var groupIcon: String?

    private var detailBlock: Binding<AssistantBlock?> {
        Binding(
            get: { detailTarget?.blocks.first(where: { $0.id == detailTarget?.id }) },
            set: { selected in
                guard let selected else { detailTarget = nil; return }
                var tools = message.blocks.filter { $0.toolStatus != nil }
                // Synthetic callbacks and blocks being reclassified may not
                // have toolStatus yet. The selected block must always survive.
                if !tools.contains(where: { $0.id == selected.id }) { tools.append(selected) }
                detailTarget = MinisLegacyToolDetailTarget(
                    id: selected.id, blocks: tools,
                    index: tools.firstIndex(where: { $0.id == selected.id }) ?? 0
                )
            }
        )
    }

    // The same message instance publishes its own mutations. Compare only
    // captured inputs here, not two reads of the same mutable model object.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.vm === rhs.vm && lhs.messageIdentity == rhs.messageIdentity
            && lhs.readOnly == rhs.readOnly && lhs.groupSoul == rhs.groupSoul
            && lhs.sessionID == rhs.sessionID && lhs.actionsBlocked == rhs.actionsBlocked
            && lhs.isActiveMessage == rhs.isActiveMessage && lhs.commandStartTime == rhs.commandStartTime
            && lhs.snapshotsRevision == rhs.snapshotsRevision && lhs.browserPoolID == rhs.browserPoolID
            && lhs.messageListRevision == rhs.messageListRevision
    }

    /// The user turn that produced this assistant message. Error retry uses
    /// this stable anchor instead of assuming the error row is the final UI row.
    private var retryAnchorUserID: UUID? {
        guard let index = vm.messages.firstIndex(where: { $0.id == message.id }), index > 0 else { return nil }
        return vm.messages[..<index].last(where: { $0.role == .user && !$0.isQueued })?.id
    }

    // Match the official user row: attachment metadata is not visible text.
    private var userDisplayText: String {
        var text = message.content
        if let start = text.range(of: "<user-attached-files>") {
            let end = text.range(of: "</user-attached-files>", range: start.upperBound..<text.endIndex)
            let endBound = end?.upperBound ?? text.endIndex
            text = String(text[text.startIndex..<start.lowerBound] + text[endBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    @ViewBuilder
    private var userBubble: some View {
        if !userDisplayText.isEmpty {
            Text(userDisplayText)
                .overlay(alignment: .bottomTrailing) { ChatSearchUserBubbleOverlay(message: message) }
                .font(.system(size: fontSettings.scaledMessage(16.5)))
                .foregroundStyle(message.isQueued ? ChatColors.secondaryText : ChatColors.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 18)
                        .fill(message.isQueued ? Color.clear : ChatColors.userBubble)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .foregroundStyle(ChatColors.secondaryText.opacity(message.isQueued ? 0.5 : 0))
                )
        }
    }

    @ViewBuilder
    private var systemDivider: some View {
        HStack(spacing: 10) {
            Divider()
            HStack(spacing: 5) {
                if message.isCompactLoading {
                    ThinkingOrb(.weaving, size: .small, diameter: 12, speed: 0.8)
                        .frame(width: 12, height: 12)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: message.role == .compactDivider
                          ? "arrow.down.right.and.arrow.up.left" : (message.systemIcon ?? "info.circle"))
                        .font(.system(size: 10))
                }
                Text(message.content)
                    .font(.system(size: 12, weight: .medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .foregroundStyle(.secondary)
            .layoutPriority(1)
            Divider()
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, message.role == .compactDivider ? 16 : 6)
    }

    @ViewBuilder
    var body: some View {
        tracedContent
    }

    @ViewBuilder private var tracedContent: some View {
        if message.role == .compactDivider || message.role == .systemInfo {
            systemDivider
        } else {
            conversationRow
        }
    }

    private var conversationRow: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading,
               spacing: message.role == .user ? 6 : 8) {
            if message.role == .assistant {
                HStack(spacing: 6) {
                    SoulIconView(icon: (groupSoul == nil ? groupIcon : groupSoul?.icon) ?? SoulStore.cachedMetadata.icon, size: 26)
                        .accessibilityHidden(true)
                        .task(id: sessionID) {
                            guard groupSoul == nil, let id = sessionID else { groupIcon = nil; return }
                            let folder = await ChatStore.shared.getSession(id)?.folderId
                            groupIcon = folder.flatMap { MinisGroupConfigurationStore.soulIdentity(for: $0).icon }
                        }
                    AssistantSoulName(overrideName: groupSoul?.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(ChatColors.primaryText)
                }
                .padding(.top, 4)
            }
            // Match the normal transcript: persisted metadata wins over the
            // temporary input cache, so drain/reload never duplicates a file.
            if !message.attachments.isEmpty {
                UserAttachmentList(attachments: message.attachments)
            } else if !message.inputAttachments.isEmpty {
                QueuedAttachmentPreview(attachments: message.inputAttachments)
            }
            if message.role == .user {
                userBubble
                    // Keep the system context-menu lift attached to the user
                    // bubble; the surrounding transcript inversion is handled
                    // by the fixed, non-animated rotation layer.
                    .modifier(MinisLegacyUserMessageActions(
                        messageID: message.id,
                        text: userDisplayText,
                        isQueued: message.isQueued,
                        readOnly: readOnly,
                        actionsBlocked: actionsBlocked,
                        vm: vm
                    ))
            } else if !message.content.isEmpty && !message.blocks.contains(where: { $0.kind == .text && !$0.content.isEmpty }) {
                // [T-ios15-markdown-verbatim] This used to be
                // `Text(verbatim:)`, which renders the model's markdown as
                // literal text: `**bold**`, backticks and `- ` bullets all
                // showed up as raw characters, and Text gives no text
                // selection. Route through the same SelectableMarkdownView
                // the modern transcript uses so iOS 15 gets identical
                // markdown rendering plus long-press selection/copy.
                SelectableMarkdownView(
                    markdown: message.content,
                    messageId: message.id
                )
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
                // [T-ios15-openurl-bridge] A UIViewRepresentable hosting a
                // UITextView does NOT route link taps through SwiftUI's
                // `\.openURL` by itself: the coordinator copies whatever
                // `@Environment(\.openURL)` resolves to. Without this modifier
                // that is the SYSTEM action, and a `minis://…` link has no
                // registered system handler — so tapping a file or deep link
                // in the model's reply did nothing at all. The modern
                // transcript gets this through AssistantBlockView; the legacy
                // transcript has no such wrapper, which is why the failure was
                // iOS-15-only.
                .modifier(MinisOpenURLHandler())
                // [T-ios15-longpress-blank-menu] No SwiftUI `.contextMenu`
                // here. On iOS 15 it installs its own long-press gesture and,
                // when it fires, presents an empty SwiftUI menu (a
                // UIViewRepresentable contributes no items) while swallowing
                // the press — so the UITextView's own edit menu never opened
                // and the reply could not be selected or copied at all.
                // The text view already supplies the full native menu
                // ("Copy Full Reply" → markdown / rich / plain, plus the
                // read-aloud entries), so nothing is lost by dropping it.
            }
            if message.role == .assistant && isActiveMessage && message.shouldShowTypingIndicator {
                HStack(spacing: 8) {
                    ThinkingOrb(.working, size: .small, speed: 0.8)
                        .accessibilityHidden(true)
                    Text("正在等待模型响应…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(message.blocks) { block in
                AssistantBlockView(
                    block: block,
                    message: message,
                    isActiveMessage: isActiveMessage,
                    commandStartTime: commandStartTime,
                    onStop: { [vm] in vm.cancel() },
                    browserPool: vm.browserTabPool,
                    toolSnapshots: vm.toolSnapshots,
                    highlightedBlockId: $highlightedBlockId,
                    detailBlock: detailBlock
                )
                .environmentObject(vm)
            }
            if message.role == .assistant, let error = message.error {
                VStack(alignment: .leading, spacing: 8) {
                    Label("请求未完成", systemImage: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                    Text(error).font(.caption).textSelection(.enabled)
                    Text("请根据错误检查模型配置或网络，再重新发送。")
                        .font(.caption).foregroundColor(.secondary)
                    if let anchor = retryAnchorUserID, !readOnly {
                        Button {
                            vm.retryFromMessage(anchor)
                            vm.forceScrollToBottom.send()
                        } label: {
                            Label("重试", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(actionsBlocked)
                        .accessibilityHint("从产生此错误的用户消息重新请求模型")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            } else if message.role == .assistant && !isActiveMessage
                        && message.content.isEmpty && message.blocks.isEmpty {
                Text("此条回复没有可显示的内容，请检查模型配置后重试。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Match the official user row's 60pt leading gutter. The transcript
        // already supplies horizontal margins; do not inset the trailing edge
        // again or expand the bubble's own background to the full row width.
        .padding(.leading, message.role == .user ? 60 : 0)
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
        .environment(\.chatSearchDimmed, message.isCompactedHistory)
    }
}
