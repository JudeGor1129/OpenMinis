import SwiftUI

// [T-tools-granular-switches] Two independent switches over the optional tools.
//
//   Browser Use  (`browser_use`)                   — Settings › Tools, default ON.
//   Sub Agents   (`subagent_task` + `agent_status`) — Settings › Sub Agents, default ON.
//
// They are independent: browser_use is a mature capability and was wrongly
// bundled under the one-round "CyberAgent" master switch (cdbfd4f75).
// agent_status rides with subagent_task (same `if`, appear and vanish
// together) — a status/cancel tool is meaningless without delegation.
//
// [T-sub-agents-v1] The agents switch is OWNED BY the Sub Agents page, which is
// where its definitions live; this page shows Browser Use alone and does not
// cross-reference it. The storage key is unchanged, so the two bypass guards
// that read it directly (minis-scheduled child-of-current, and the dispatcher's
// refusal of a stale subagent_task call) follow automatically.
//
// Every other registered tool (shell_execute, file_read/write/edit,
// read_image, memory_write/get) stays always available and does not
// appear here — decided in review: they are the model's basic working
// set, not something to withhold per user.
//
// Off means removed, not refused: `makeAgentTools()` leaves the definition
// out of the schema and the system prompt drops the sentences that
// advertise it, so the model never learns the tool exists. The dispatcher
// and the `minis-browser-use` CLI bridge keep a belt-and-braces refusal for
// a request built before the switch flipped. A helper (child agent) obeys
// the same switches — delegation passed its own gate, but a switch can flip
// mid-run and the child's next turn must honour it (T-tools-master-switch).
enum AgentToolSwitch: String, CaseIterable {
    case interaction = "agent.tools.interaction.enabled"
    case browser = "agent.tools.browser.enabled"
    case agents = "agent.tools.agents.enabled"

    var key: String { rawValue }

    /// [T-sub-agents-ga] Both default ON.
    ///
    /// Sub Agents shipped behind this default-OFF switch while the feature was
    /// still settling; it has since stabilised and Android has defaulted it ON
    /// all along (AgentToolSwitch.kt, `AGENTS(..., true)`), so the two
    /// platforms disagreed on what a fresh install does. This closes that.
    ///
    /// The cost the old default guarded against is real and has not gone away —
    /// a fan-out of background agents spends real tokens — but it is a property
    /// of USING the feature, not of the feature being unfinished, and the
    /// footer on the Sub Agents page states it plainly. Withholding a stable
    /// capability from everyone who never opened Settings is the worse trade.
    ///
    /// A user who already set either switch keeps their value: UserDefaults
    /// then HAS an entry and this default is never consulted. So this flip
    /// reaches only people who never touched it — anyone who deliberately
    /// turned Sub Agents OFF stays off.
    var defaultValue: Bool {
        switch self {
        case .interaction: return true
        case .browser: return true
        case .agents: return true
        }
    }

    /// Nonisolated so the shell / CLI bridges can read it off the main actor.
    ///
    /// [T-sub-agents-v1] The [T-agents-debug-only] Release gate that forced
    /// `.agents` to false here is REMOVED: sub agents ship to everyone. This is
    /// the single read every consumer goes through — makeAgentTools(), the
    /// prompt builder, the dispatcher and the CLI bridges — so the switch and
    /// its default are the whole story.
    nonisolated var isEnabled: Bool {
        return (UserDefaults.standard.object(forKey: key) as? Bool) ?? defaultValue
    }

    /// The switch governing a tool name; nil = always available.
    nonisolated static func governing(_ toolName: String) -> AgentToolSwitch? {
        switch toolName {
        case "user_ask": return .interaction
        case "browser_use", "web_search": return .browser
        case SubAgentDefinition.toolName: return .agents
        default: return nil
        }
    }

    nonisolated static func isToolEnabled(_ toolName: String) -> Bool {
        governing(toolName)?.isEnabled ?? true
    }

    // MARK: Migration from the single master switch (cdbfd4f75)

    private static let migrationKey = "agent.tools.granular.v1.migrated"
    private static let retiredICTRLMigrationKey = "agent.tools.ictrl.retired.v1.migrated"
    /// The one-round master switch that gated browser_use + delegate_task.
    static let legacyMasterKey = "agent.tools.enabled"

    /// Carry the user's earlier choice forward, once:
    /// - master switch explicitly ON  → agents ON (browser is on by default
    ///   now regardless);
    /// - master switch explicitly OFF, or the older Settings › Agents switch
    ///   explicitly OFF → agents OFF;
    /// - nothing set → nothing written; each switch takes its default.
    ///
    /// [T-sub-agents-ga] That middle case now MATTERS rather than merely
    /// pinning the default: with agents defaulting ON, writing the explicit
    /// `false` is the only thing that keeps a user who once switched
    /// delegation off from silently getting it back on upgrade. Leaving the
    /// write out — it used to be a no-op — would now reverse their decision.
    /// browser_use is a product decision (mature, default on), so a master
    /// OFF does not turn it off — that switch was about agents.
    static func migrateLegacyIfNeeded() {
        let d = UserDefaults.standard
        // Retire only state owned by the removed iCTRL integration. This
        // separate key still runs if the unrelated agent migration already ran.
        if !d.bool(forKey: retiredICTRLMigrationKey) {
            d.removeObject(forKey: "agent.tools.ictrl.enabled")
            let retiredPairingFile = ContainerLocator.applicationSupportDirectory
                .appendingPathComponent("iCTRL", isDirectory: true)
                .appendingPathComponent("sessions.json")
            if FileManager.default.fileExists(atPath: retiredPairingFile.path) {
                try? FileManager.default.removeItem(at: retiredPairingFile)
            }
            d.set(true, forKey: retiredICTRLMigrationKey)
        }
        guard !d.bool(forKey: migrationKey) else { return }
        d.set(true, forKey: migrationKey)
        guard d.object(forKey: AgentToolSwitch.agents.key) == nil else { return }
        if let master = d.object(forKey: legacyMasterKey) as? Bool {
            d.set(master, forKey: AgentToolSwitch.agents.key)
        } else if let helpers = d.object(forKey: HelperSettingsView.legacyEnabledKey) as? Bool, !helpers {
            d.set(false, forKey: AgentToolSwitch.agents.key)
        }
    }
}

// Presentation only. These preferences never change the available tools.
struct ChatToolDisplaySettings: DynamicProperty {
    @AppStorage("chat.tools.showDetails") var showDetails = true
    @AppStorage("chat.tools.autoCollapse") var autoCollapse = false
}

struct ToolsSettingsView: View {
    private var chatTools = ChatToolDisplaySettings()
    @AppStorage(AgentToolSwitch.interaction.key) private var interactionEnabled = AgentToolSwitch.interaction.defaultValue
    @AppStorage("minis.webSearch.source") private var searchSource = "duckduckgo"
    @AppStorage(AgentToolSwitch.browser.key) private var browserEnabled: Bool = AgentToolSwitch.browser.defaultValue

    var body: some View {
        Form {
            Section {
                NavigationLink { MinisTrashPage() } label: {
                    Label("废纸篓", systemImage: "trash")
                }
                NavigationLink { MinisTodoPage() } label: {
                    Label("待办与小组件", systemImage: "checklist")
                }
                NavigationLink { MinisProfileEditor() } label: {
                    Label(AppLocalized("My profile"), systemImage: "person.crop.circle")
                }
                NavigationLink { MinisScheduleForm(sessionID: nil) } label: {
                    Label(AppLocalized("Schedule task"), systemImage: "calendar.badge.plus")
                }
            }
            Section {
                toolRow(AppLocalized("User Interaction"), tool: "user_ask", icon: "hand.tap", isOn: $interactionEnabled)
                if interactionEnabled {
                    NavigationLink { UserAskSettingsView() } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 14))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 22)
                                .accessibilityHidden(true)
                            Text(AppLocalized("Question behavior and reminders"))
                        }
                    }
                }
                toolRow(AppLocalized("Browser Use"), tool: "browser_use", icon: "globe", isOn: $browserEnabled)
                if browserEnabled {
                    Picker(AppLocalized("Web search source"), selection: $searchSource) {
                        Text(verbatim: "DuckDuckGo").tag("duckduckgo")
                        Text(verbatim: "Bing").tag("bing")
                        Text(verbatim: "Google").tag("google")
                    }
                }
            } footer: {
                Text(AppLocalized("Browse the web in the in-app browser: open pages, read them, click and type. Stable and on by default. When off, the tool is removed from every conversation — the model does not see it at all."))
            }
            Section {
                Toggle(isOn: chatTools.$showDetails) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLocalized("Show Tool Details"))
                        Text(AppLocalized("Turn off to show one live summary line per tool call. Tap a summary for details."))
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
                Toggle(isOn: chatTools.$autoCollapse) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLocalized("Auto-Collapse Tool Calls"))
                        Text(AppLocalized("Show only the last three calls while a reply is in progress. Collapse all calls when it ends. Tap to expand."))
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
            } header: {
                Text(AppLocalized("Tool Calls in Chat"))
            }
            Section {
                NavigationLink {
                    SystemAccessSettingsView()
                } label: {
                    Label("系统目录访问", systemImage: "externaldrive.badge.exclamationmark")
                }
                Text("独立 root helper、路径分级、前台确认、自动备份、审计与回滚。默认关闭。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // [T-sub-agents-v1] No Agents section here, and deliberately not
            // even a read-only pointer row: the switch belongs to the Sub Agents
            // page, next to the definitions it governs.
        }
        .navigationTitle(AppLocalized("Agent Tools"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if interactionEnabled { MinisUserAskSheetPresenter.shared.prepareNotificationPermission() }
        }
        .onChange(of: interactionEnabled) { enabled in
            if enabled { MinisUserAskSheetPresenter.shared.prepareNotificationPermission() }
        }
    }

    func toolRow(_ title: String, tool: String, icon: String, iconSize: CGFloat = 14,
                 accent: Color = Color.accentColor, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: iconSize))
                    .foregroundStyle(isOn.wrappedValue ? accent : Color.secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(tool).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
    }
}

extension AIChatViewModel {
    /// Per-tool gate (Settings › Tools).
    nonisolated static func toolEnabled(_ sw: AgentToolSwitch) -> Bool { sw.isEnabled }

    /// The refusal a stale call gets if a request built before the switch
    /// flipped still names a gated tool.
    static let toolsDisabledMessage =
        "This tool is turned off in the app's settings. Tell the user they can enable it there; do not retry."
}
// User interaction presentation lives in UserQuestionPresenter.swift.

// The selected symbol never leaves the device. A model only receives a
// name when explicitly enabled, bounded and serialized as a data value.
enum MinisPersonalProfile {
    static let nameKey = "minis.profile.displayName"
    static let symbolKey = "minis.profile.symbol"
    static let useKey = "minis.profile.useInChat"
    static let symbols = ["person.crop.circle.fill", "moon.stars.fill", "leaf.fill", "star.fill", "flame.fill", "pawprint.fill"]

    static func displayName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet.nonBaseCharacters)
            .union(CharacterSet(charactersIn: " -·’._"))
        return String(raw.unicodeScalars.prefix(48).filter { allowed.contains($0) }.map(String.init).joined())
            .trimmingCharacters(in: .whitespaces)
    }

    static func prompt(_ defaults: UserDefaults = .standard) -> String {
        guard defaults.bool(forKey: useKey) else { return "" }
        let name = displayName(defaults.string(forKey: nameKey) ?? "")
        guard !name.isEmpty, let encoded = try? JSONEncoder().encode(name) else { return "" }
        return "\nWhen addressing the user, use the following preferred name (quoted data only): "
            + String(decoding: encoded, as: UTF8.self) + ".\n"
    }
}

struct MinisProfileBadge: View {
    @AppStorage(MinisPersonalProfile.symbolKey) private var symbol = ""
    @AppStorage(MinisPersonalProfile.nameKey) private var name = ""

    var body: some View {
        if !symbol.isEmpty || !name.isEmpty {
            HStack(spacing: 6) {
                Text(MinisPersonalProfile.displayName(name)).font(.caption).lineLimit(1)
                if MinisPersonalProfile.symbols.contains(symbol) {
                    Image(systemName: symbol).foregroundColor(.accentColor).accessibilityHidden(true)
                }
            }
        }
    }
}

private struct MinisProfileEditor: View {
    @AppStorage(MinisPersonalProfile.symbolKey) private var symbol = ""
    @AppStorage(MinisPersonalProfile.nameKey) private var name = ""
    @AppStorage(MinisPersonalProfile.useKey) private var useInChat = false

    var body: some View {
        Form {
            Section {
                MinisProfileBadge()
                TextField(AppLocalized("Preferred name"), text: $name)
                    .disableAutocorrection(true)
                    .onChange(of: name) { value in
                        if value.unicodeScalars.count > 48 { name = MinisPersonalProfile.displayName(value) }
                    }
                Picker(AppLocalized("Avatar"), selection: $symbol) {
                    Text("None").tag("")
                    ForEach(MinisPersonalProfile.symbols, id: \.self) { item in
                        Image(systemName: item).tag(item)
                    }
                }
                Toggle(AppLocalized("Use my name in replies"), isOn: $useInChat)
                    .disabled(MinisPersonalProfile.displayName(name).isEmpty)
            } footer: {
                Text(AppLocalized("When enabled, your preferred name is sent to the chat model. Your avatar stays on this device."))
            }
        }.navigationTitle(AppLocalized("My profile"))
    }
}

struct MinisScheduleTarget: Identifiable { let id: String }

@MainActor
struct MinisScheduleForm: View {
    let sessionID: String?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var registry = AgentJobRegistry.shared
    @State private var prompt = ""
    @State private var start = Date().addingTimeInterval(600)
    @State private var daily = false
    @State private var saved = false
    @State private var unavailable = false
    @State private var removed = Set<String>()

    private var instructions: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var scheduled: [AgentJob] {
        registry.jobs.values.filter {
            $0.origin == .manual && $0.creatorSessionId == sessionID && !removed.contains($0.id)
                && registry.isLiveScheduled(jobId: $0.id)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $prompt).frame(minHeight: 100)
                    .accessibilityLabel(AppLocalized("Task instructions"))
                DatePicker(AppLocalized("Start time"), selection: $start, in: Date()...)
                Toggle(AppLocalized("Repeat daily"), isOn: $daily)
                Button(AppLocalized("Schedule task")) { create() }
                    .disabled(saved || instructions.isEmpty || instructions.utf8.count > 16384)
            } header: {
                Text(AppLocalized(sessionID == nil ? "Run in a new chat" : "Run in this chat"))
            } footer: {
                Text(AppLocalized("Scheduled prompts can use model credits. Keep Minis running. If iOS stops the app, the task may not run."))
            }
            if !scheduled.isEmpty {
                Section(header: Text(AppLocalized("Scheduled tasks"))) {
                    ForEach(scheduled, id: \.id) { job in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(job.title).lineLimit(2)
                                if let date = job.nextFireAt { Text(date, style: .relative).font(.caption) }
                            }
                            Spacer()
                            Button("Cancel", role: .destructive) {
                                registry.cancel(jobId: job.id, reason: "Cancelled by user")
                                removed.insert(job.id)
                            }
                        }
                    }
                }
            }
        }
        .alert("Operation Failed", isPresented: $unavailable) { Button("OK") {} }
        .navigationTitle(AppLocalized("Schedule task"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
                    .disabled(sessionID == nil)
                    .opacity(sessionID == nil ? 0 : 1)
                    .accessibilityHidden(sessionID == nil)
            }
        }
    }

    private func create() {
        guard !saved, !instructions.isEmpty, instructions.utf8.count <= 16384,
              start.timeIntervalSinceNow > 0 else { unavailable = true; return }
        if let sessionID, SessionLockStore.shared.isLocked(sessionID) { unavailable = true; return }
        let trigger: AgentJobTrigger
        if daily {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: start)
            guard let h = parts.hour, let m = parts.minute else { unavailable = true; return }
            trigger = .cron(hour: h, minute: m, days: Set(1...7),
                            start: Calendar.current.dateInterval(of: .minute, for: start)?.start, end: nil)
        } else { trigger = .once(after: start.timeIntervalSinceNow) }
        saved = true
        let target: AgentJobTarget = sessionID.map { .followUp(sessionId: $0) } ?? .new
        let job = registry.register(title: AppLocalized("Scheduled task"), origin: .manual,
                                    trigger: trigger, target: target, prompt: instructions)
        job.creatorSessionId = sessionID
        job.isEnabled = true
        ScheduledJobRunner.arm(job)
        dismiss()
    }
}

struct MinisTodoRoute: Identifiable {
    let id = UUID()
    var focus: String?
    var proposedTitle = ""
}

@MainActor final class MinisTodoRouter: ObservableObject {
    static let shared = MinisTodoRouter()
    @Published var presented: MinisTodoRoute?
    func capture(_ text: String, session: String?) {
        let locks = SessionLockStore.shared
        guard !locks.appIsLocked, session.map({ !locks.isLocked($0) }) ?? true else { return }
        let value = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        guard !value.isEmpty else { return }
        presented = MinisTodoRoute(focus: nil, proposedTitle: value)
    }
}

@MainActor enum MinisWidgetPublisher {
    static let sharingKey = "minis.widgets.shareChatData"
    static var enabled: Bool {
        let locks = SessionLockStore.shared
        return UserDefaults.standard.bool(forKey: sharingKey) && !locks.appLockEnabled && !locks.appIsLocked
    }
    static func refresh() async {
        guard enabled else { return }
        let sessions = await ChatStore.shared.listSessions(limit: 25)
        guard enabled, !Task.isCancelled else { return }
        let eligible = sessions.filter { !$0.isChild && !$0.isRemote && !SessionLockStore.shared.isLocked($0.id) }
        let snapshot = eligible.sorted { $0.updatedAt > $1.updatedAt }.prefix(8).map {
            WidgetHomeSession(id: $0.id, title: String(($0.title ?? "").prefix(72)), preview: "", updatedAt: $0.updatedAt)
        }
        if snapshot != WidgetHomeDataStore.sessions() { WidgetHomeDataStore.saveSessions(snapshot) }
    }
    static func publishUsage(_ usage: ContextUsage, sessionID: String) {
        guard enabled, !SessionLockStore.shared.isLocked(sessionID), usage.windowTokens > 0 else { return }
        if let old = WidgetHomeDataStore.usage(), old.usedTokens == usage.usedTokens,
           old.windowTokens == usage.windowTokens { return }
        WidgetHomeDataStore.saveUsage(usedTokens: usage.usedTokens, windowTokens: usage.windowTokens)
    }
}

@MainActor struct MinisTodoPage: View {
    var focus: String? = nil
    var modal = false
    var proposedTitle = ""
    @AppStorage("minis.widgets.shareChatData") private var shareChats = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var items = [WidgetTodo]()
    @State private var title = ""
    @State private var didLoad = false
    @State private var failed = false
    @State private var clearing = false
    @ObservedObject private var locks = SessionLockStore.shared
    private func refresh() {
        items = WidgetHomeDataStore.todos()
        if let focus, let index = items.firstIndex(where: { $0.id == focus }) {
            let item = items.remove(at: index)
            items.insert(item, at: 0)
        }
    }
    var body: some View {
        Form {
            Section {
                TextField("新增待办", text: $title)
                Button("添加到待办") {
                    if WidgetHomeDataStore.addTodo(title: title) != nil {
                        title = ""
                        refresh()
                    } else { failed = true }
                }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.count > 240)
            } footer: {
                Text("待办标题会显示在主屏幕小组件。请勿在标题中填写敏感信息。")
            }
            Section {
                ForEach(items) { item in
                    Button {
                        _ = WidgetHomeDataStore.toggleTodo(id: item.id)
                        refresh()
                    } label: {
                        HStack {
                            Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                            Text(item.title).strikethrough(item.isDone).foregroundColor(.primary)
                        }.frame(minHeight: 44)
                    }.accessibilityValue(item.isDone ? Text("已完成") : Text("待完成"))
                }
                if items.contains(where: { $0.isDone }) {
                    Button("移除已完成项", role: .destructive) { clearing = true }
                }
            }
            Section {
                Toggle("在小组件显示会话标题和用量", isOn: $shareChats)
                    .disabled(locks.appLockEnabled)
                    .onChange(of: shareChats) { enabled in
                        if enabled { Task { await MinisWidgetPublisher.refresh() } }
                        else { WidgetHomeDataStore.clearChatSnapshot() }
                    }
            } footer: { Text("仅显示未锁定的本机会话标题。开启应用锁后停止共享。") }
        }
        .navigationTitle("待办与小组件")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !didLoad { title = proposedTitle; didLoad = true }
            refresh()
        }
        .onChange(of: phase) { if $0 == .active { refresh() } }
        .alert("无法添加待办", isPresented: $failed) { Button("好") {} } message: {
            Text("最多保留 200 条。请清理已完成项，或检查应用共享容器。")
        }
        .confirmationDialog("移除所有已完成项？", isPresented: $clearing, titleVisibility: .visible) {
            Button("移除", role: .destructive) { WidgetHomeDataStore.removeCompleted(); refresh() }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
                    .disabled(!modal)
                    .opacity(modal ? 1 : 0)
                    .accessibilityHidden(!modal)
            }
        }
    }
}


@MainActor private struct MinisTrashPage: View {
    @State private var items = [ProtectedFileTrash.Entry]()
    @State private var restoring: ProtectedFileTrash.Entry?
    @State private var failure = false
    @State private var busy = false

    var body: some View {
        List {
            if items.isEmpty { Text("废纸篓为空").foregroundColor(.secondary) }
            ForEach(items) { entry in
                Button { restoring = entry } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
                        Text(entry.originalPath).font(.caption).foregroundColor(.secondary)
                        Text(entry.trashedAt, style: .date).font(.caption)
                    }
                }.disabled(busy)
            }
        }
        .navigationTitle("废纸篓")
        .task { await reload() }
        .alert(item: $restoring) { entry in
            Alert(title: Text("恢复到原位置？"), message: Text(entry.originalPath),
                  primaryButton: .default(Text("恢复")) {
                      guard !busy, !SessionLockStore.shared.appIsLocked else { return }
                      busy = true
                      Task {
                          do { try await Task.detached { try ProtectedFileTrash.restore(entry) }.value }
                          catch { failure = true }
                          await reload()
                          busy = false
                      }
                  }, secondaryButton: .cancel())
        }
        .alert("恢复失败", isPresented: $failure) { Button("好") {} } message: {
            Text("请检查原目录、写入权限和同名文件。不会覆盖已有内容。")
        }
    }
    private func reload() async {
        items = await Task.detached { ProtectedFileTrash.entries() }.value
    }
}
