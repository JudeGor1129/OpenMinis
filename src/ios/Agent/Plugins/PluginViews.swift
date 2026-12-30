import SwiftUI
import UIKit
import UniformTypeIdentifiers

private func grantLabel(_ grant: String) -> String {
    switch grant {
    case "handoff": return "自动交接：暂停任务，将当前会话摘录发给当前模型总结（可能计费），保存本机文档"
    case "file": return "仅读取每次手选文本的前 1 KiB 与字节数（仅本地卡片）"
    case "script": return "执行受限 JavaScript（仅本机）"
    case "command": return "运行本地命令"
    case "context": return "读取当前会话的消息数、排队数、运行状态和令牌统计，不含正文"
    case "export": return "点击后复制或分享卡片文本，不读取剪贴板"
    case "storage": return "读写插件私有的分组或会话状态"
    case "draft": return "填入草稿（不会发送）"
    case "event": return "接收所列状态事件或刷新已打开的实时卡片（不含正文）"
    case "model": return "向模型提供工具和结果（可能含设置值）"
    default: return grant
    }
}

struct PluginSummary: View {
    let m: PluginManifest
    var origin: String? = nil
    private func schemaLine(_ row: PluginManifest.Field, _ direction: String) -> some View {
        let tag = row.required ? "必填" : "可选"
        return VStack(alignment: .leading) {
            Text(verbatim: direction + " · " + row.name + " · " + row.type + " · " + tag)
            Text(verbatim: row.description).font(.caption).foregroundColor(.secondary)
        }
    }
    var body: some View {
        Section("包信息") {
            Text(verbatim: m.name).font(.headline)
            Text(verbatim: "\(m.id) · v\(m.version) · API \(m.api)")
            Text(verbatim: "作者声明：" + m.author)
            if let origin { Label(origin, systemImage: "checkmark.seal").font(.footnote) }
            else { Label("本地导入 · 未验证来源", systemImage: "exclamationmark.triangle").foregroundColor(.orange) }
        }
        if let h = m.handoff {
            Section("自动交接 · 单独授权") {
                let threshold = m.settings.first { $0.key == h.thresholdKey }?.value ?? "—"
                let unit = m.settings.first { $0.key == h.unitKey }?.value == "step" ? "模型轮次" : "完成的对话回合"
                Text("默认每个会话累计 \(threshold) 个\(unit)后，在当前批次工具结束后暂停。可在分组设置修改；step 包含工具轮，turn 只计最终答复。")
                Text("Minis 会把本会话的文本摘录和工具名称、成败发给当前模型，可能额外计费。摘要存为本机 PROJECT_STATE.md，下一次成功后替换。插件脚本不能读取正文或摘要。默认只填草稿；另在本组手动开启自动续发后，将在原会话发送指定文本。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        Section("提供的功能") {
            ForEach(m.commands, id: \.name) { c in Text(verbatim: "/\(c.name) · \(c.description) → \(c.action.kind)") }
            ForEach(m.tools, id: \.name) { t in Text(verbatim: "AI · \(t.name) · \(t.description)") }
            ForEach(m.events, id: \.name) { e in Text(verbatim: "\(e.name) · \(e.when) → \(e.action.kind)") }
            ForEach(m.tools, id: \.name) { t in
                if t.parameters != nil || t.output != nil {
                    DisclosureGroup("字段 · " + t.name) {
                        ForEach(t.parameters ?? [], id: \.name) { row in schemaLine(row, "输入") }
                        ForEach(t.output ?? [], id: \.name) { row in schemaLine(row, "输出") }
                    }
                }
            }
        }
        if m.permissions.contains("script") {
            Section("代码审阅 · SDK " + String(m.api)) {
                let scripts = m.commands.compactMap { $0.action.script } + m.tools.compactMap { $0.action.script } + m.events.compactMap { $0.action.script }
                ForEach(scripts.indices, id: \.self) { i in
                    DisclosureGroup("脚本 \(i + 1)") { Text(verbatim: scripts[i]).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                }
            }
        }
        Section("数据去向") {
            ForEach(m.permissions, id: \.self) { Text(grantLabel($0)) }
            Text("默认仅本机处理。模型权限需单独勾选，结果可能进入对话历史。请勿填写密钥。")
                .font(.footnote).foregroundColor(.secondary)
        }
    }
}

@MainActor
struct PluginCenterView: View {
    @ObservedObject private var center = PluginCenter.shared
    @State private var search = ""
    @State private var selecting = false
    @State private var preview: PluginPreview?
    @State private var busy = false
    @State private var error = ""
    private func status(_ item: PluginEntry) -> String {
        if item.isolated { return "已隔离" }
        if !item.enabled { return "未启用" }
        if center.index.suspended { return "已暂停" }
        return item.global ? "全局" : "\(item.groups.count) 个组"
    }
    private var items: [PluginEntry] {
        center.index.entries.values.filter { search.isEmpty || ($0.name + $0.id + $0.author).localizedCaseInsensitiveContains(search) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    var body: some View {
        List {
            Section {
                Toggle("暂停全部第三方插件", isOn: Binding(get: { center.index.suspended }, set: { value in
                    do { try center.suspend(value) } catch { self.error = error.localizedDescription }
                }))
                Text("无法正常进入应用时，可在 iOS 设置 → Minis 开启插件安全启动，彻底退出后重开。")
                    .font(.caption).foregroundColor(.secondary)
                Button { selecting = true } label: { Label("从文件导入", systemImage: "square.and.arrow.down") }.disabled(busy)
                if busy { ProgressView("校验插件包…") }
                if center.skippedEvents > 0 { Text("资源限制下跳过的事件：" + String(center.skippedEvents)).font(.caption) }
                if let warning = center.warning { Text(warning).foregroundColor(.orange) }
                if !error.isEmpty { Text(error).foregroundColor(.red) }
            } footer: { Text("支持声明式与受限脚本 .minisplugin。安装或换版后默认关闭，暂停不会清除数据。") }
            Section {
                NavigationLink("插件市场与签名源") { PluginMarket() }
                NavigationLink("组合预设") { PluginPresets() }
            }
            Section("已安装 · \(items.count)") {
                if items.isEmpty { Text("没有匹配的插件").foregroundColor(.secondary) }
                ForEach(items) { item in
                    NavigationLink(destination: PluginDetail(item: item).id(item.digest)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.name).font(.headline)
                            let state = status(item)
                            Text(verbatim: "v\(item.version) · \(state) · \(item.author)").font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Section {
                Picker("事件卡片优先项", selection: Binding(get: { center.index.preferred ?? "" }, set: { id in
                    do { try center.prefer(id.isEmpty ? nil : id) } catch { self.error = error.localizedDescription }
                })) {
                    Text("冲突时不显示").tag("")
                    ForEach(center.index.entries.values.filter { $0.enabledSomewhere && $0.grants.contains("event") }.sorted { $0.id < $1.id }) { Text($0.name).tag($0.id) }
                }
                NavigationLink("运行记录") { PluginHistory(id: nil) }
            } footer: { Text("多个插件争用事件卡片时，仅显示指定插件的卡片。日志不保存输入、结果或设置值。") }
        }
        .navigationTitle("插件中心")
        .searchable(text: $search, prompt: "名称、作者或 ID")
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .failure(let issue) = result { self.error = issue.localizedDescription; return }
            guard case .success(let urls) = result, let url = urls.first else { return }
            busy = true; error = ""
            Task { @MainActor in
                defer { busy = false }
                do { preview = try await Task.detached(priority: .userInitiated) { try PluginPreview.read(url) }.value }
                catch { self.error = error is PluginFailure ? error.localizedDescription : PluginFailure.io.localizedDescription }
            }
        }
        .sheet(item: $preview) { p in PluginInstallSheet(preview: p, title: "安装预览") }
    }
}

@MainActor
private struct PluginHistory: View {
    let id: String?
    @ObservedObject private var center = PluginCenter.shared
    var body: some View {
        List {
            let logs = center.records.filter { id == nil || $0.plugin == id }
            if logs.isEmpty { Text("本次启动暂无记录").foregroundColor(.secondary) }
            ForEach(logs) { r in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "\(r.plugin) v\(r.version) · \(r.reason)")
                    HStack { Text(r.at, style: .time); Text("\(r.result) · \(r.ms) ms") }.font(.caption).foregroundColor(.secondary)
                }
            }
        }.navigationTitle("运行记录")
    }
}

@MainActor
private struct PluginDetail: View {
    let item: PluginEntry
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var center = PluginCenter.shared
    @State private var draft: PluginEntry
    @State private var manifest: PluginManifest?
    @State private var folders = [ChatFolder]()
    @State private var group = ""
    @State private var fields = [String:String]()
    @State private var flowEnabled = false
    @State private var flow = PluginHandoffFlow()
    @State private var unitBeforeFlow: String?
    @State private var input = ""
    private struct Feedback: Identifiable {
        enum Kind { case saved, preview, failure }
        let id = UUID()
        let text: String
        let kind: Kind
    }
    @State private var feedback: Feedback?
    private func report(_ text: String, _ kind: Feedback.Kind = .failure) {
        feedback = Feedback(text: text, kind: kind)
    }
    private func banner(_ item: Feedback) -> some View {
        HStack(spacing: 10) {
            Group {
                switch item.kind {
                case .saved: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                case .preview: Image(systemName: "play.circle.fill").foregroundColor(.accentColor)
                case .failure: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                }
            }.accessibilityHidden(true)
            MinisFittingScroll(limit: 132, estimate: 22) {
                Text(verbatim: item.text).font(.subheadline).textSelection(.enabled)
            }
            Button { feedback = nil } label: {
                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("关闭提示")
        }
        .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.secondary.opacity(0.2)))
        .padding(.horizontal, 16).padding(.bottom, 8)
        .id(item.id)
        .task(id: item.id) {
            guard item.kind == .saved, !UIAccessibility.isVoiceOverRunning,
                  !UIAccessibility.isSwitchControlRunning else { return }
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            if feedback?.id == item.id { feedback = nil }
        }
    }
    @State private var fileRequest: PluginFileRequest?
    @State private var rollback: PluginPreview?
    @State private var removal = false
    @State private var clearing = false
    init(item: PluginEntry) { self.item = item; _draft = State(initialValue: item) }
    private var ctx: PluginContext { PluginContext(session: "preview", group: group.isEmpty ? nil : group) }
    private func membership(_ path: WritableKeyPath<PluginEntry, Set<String>>, _ key: String) -> Binding<Bool> {
        Binding(get: { draft[keyPath: path].contains(key) }, set: { enabled in
            if enabled { draft[keyPath: path].insert(key) } else { draft[keyPath: path].remove(key) }
        })
    }
    private func reload() {
        fields = [:]; feedback = nil
        flowEnabled = false; flow = PluginHandoffFlow(); unitBeforeFlow = nil
        do {
            let values = try center.disk.values(item.id, ctx.scope)
            for f in manifest?.settings ?? [] { fields[f.key] = f.resolved(values.fields) }
            guard manifest?.handoff != nil else { return }
            let savedFlow = values.authorizedFlow(for: center.index.entries[item.id])
            if let savedFlow {
                flow = savedFlow; flowEnabled = true
            } else if let preferred = SkillStore.shared.skills.first(where: { $0.id == "project-handoff" }) {
                flow.skillID = preferred.id
            }
        } catch { report(error.localizedDescription) }
    }
    private func run(_ trigger: PluginCenter.Trigger, _ text: String = "") {
        guard let b = center.registrations(ctx).first(where: { $0.m.id == item.id }) else {
            report("请先在选定范围启用插件并关闭全局暂停。"); return
        }
        Task { @MainActor in
            do {
                let (kind, value) = try await center.invoke(b, trigger: trigger, input: text, preview: true) { ctx == b.context }
                if ctx == b.context { report("模拟 \(kind) · \(value)", .preview) }
            } catch { report(error.localizedDescription) }
        }
    }
    private func remove(_ erase: Bool) {
        do { try center.uninstall(item, erase: erase); dismiss() } catch { report(error.localizedDescription) }
    }
    private func access(_ m: PluginManifest) -> some View {
        Section {
            Toggle("所有会话组（包括未分组）", isOn: $draft.global)
            if !draft.global { ForEach(folders) { f in Toggle(f.name, isOn: membership(\.groups, f.id)) } }
            ForEach(m.permissions, id: \.self) { p in Toggle(grantLabel(p), isOn: membership(\.grants, p)) }
            Button("确认权限并启用") {
                do {
                    var updated = draft; updated.enabled = true; updated.isolated = false
                    try center.configure(updated); draft = updated
                    let scope = updated.global ? "所有会话组" : "已选 \(updated.groups.count) 个会话组"
                    report(center.index.suspended ? "授权已保存，插件仍处于全局暂停状态" : "已启用 · " + scope, .saved)
                } catch { report(error.localizedDescription) }
            }
            if draft.enabled {
                Button("仅停用，保留授权") {
                    do {
                        guard var saved = center.index.entries[item.id], saved.digest == item.digest else { throw PluginFailure.stale }
                        saved.enabled = false; try center.configure(saved); draft = saved; report("已停用，授权已保留", .saved)
                    } catch { report(error.localizedDescription) }
                }
            }
            if draft.enabled || !draft.grants.isEmpty {
                Button("停用并撤销权限", role: .destructive) {
                    do {
                        var updated = draft; updated.enabled = false; updated.grants = []
                        try center.configure(updated); draft = updated; report("已停用并撤销权限，设置和数据已保留", .saved)
                    } catch { report(error.localizedDescription) }
                }
            }
        } header: { Text("授权范围") } footer: { Text("修改后请点确认。除模型权限外，声明的能力均为必需。会话中可通过 / 菜单临时暂停，子代理不继承。") }
    }
    private func flowSwitch(_ handoff: PluginManifest.Handoff) -> Binding<Bool> {
        Binding(get: { flowEnabled }, set: { enabled in
            if enabled {
                unitBeforeFlow = fields[handoff.unitKey]
                fields[handoff.unitKey] = "turn"
            } else if let unitBeforeFlow {
                // Undo an unsaved switch without changing the group's original counter.
                fields[handoff.unitKey] = unitBeforeFlow
                self.unitBeforeFlow = nil
            }
            flowEnabled = enabled
        })
    }
    private var messageIssue: String? {
        if flow.message.utf8.count > 4096 { return "续发内容不能超过 4096 个 UTF-8 字节。" }
        if flow.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请输入续发内容，不能只填空白。"
        }
        return nil
    }
    private func savePreferences(_ m: PluginManifest) {
        let enabled = m.handoff != nil && flowEnabled
        if enabled, let handoff = m.handoff {
            guard fields[handoff.unitKey] == "turn" else {
                report("自动续发只支持完整问答，请将计数单位设为 turn。"); return
            }
            if let messageIssue { report(messageIssue); return }
            guard flow.modelID.isEmpty || PluginHandoffFlow.compactModels.contains(where: { $0.id == flow.modelID }) else {
                report("所选压缩模型不可用，请重新选择。"); return
            }
            if flow.skillID.isEmpty {
                flow.skillHash = ""
            } else {
                guard let skill = SkillStore.shared.skills.first(where: { $0.id == flow.skillID }),
                      !skill.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    report("所选 Skill 已卸载或正文为空，请检查或重新选择。"); return
                }
                guard skill.body.utf8.count <= 32768 else { report("Skill 正文超过 32 KiB，请选择较短的技能。"); return }
                flow.skillHash = PluginDisk.hash(Data(skill.body.utf8))
            }
        }
        do {
            try center.settings(item.id, scope: ctx.scope, fields: fields, flow: enabled ? flow : nil, digest: item.digest)
            unitBeforeFlow = nil
            report("本组设置已保存", .saved)
        } catch { report(error.localizedDescription) }
    }
    @ViewBuilder
    private func handoffPreferences(_ handoff: PluginManifest.Handoff) -> some View {
        Toggle("Skill → 压缩 → 自动续发", isOn: flowSwitch(handoff))
        if flowEnabled {
            Text("只计完整问答（turn），自动回复不计数。保存前需在上方为本组授权“自动交接”，已授权无需重复。此流程只能在插件中心设置，插件脚本不能提供。")
                .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            PluginHandoffPickers(skillID: $flow.skillID, modelID: $flow.modelID)
            VStack(alignment: .leading, spacing: 6) {
                Text("自动续发内容（必填）")
                TextEditor(text: $flow.message)
                    .frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)))
                    .accessibilityLabel("自动续发内容，必填")
                    .id(group)
                Text(verbatim: "\(flow.message.utf8.count) / 4096 UTF-8 字节")
                    .font(.caption).foregroundColor(.secondary)
                if let messageIssue { Text(messageIssue).font(.footnote).foregroundColor(.red) }
                Text("压缩成功后，Minis 会在原会话按正常权限自动发送一次上述文本，可能调用工具。模型请求可能额外计费。")
                    .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("默认关闭，沿用原交接方式，不自动续发。开启时会将计数单位改为完整问答（turn）。")
                .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func preferences(_ m: PluginManifest) -> some View {
        Section("分组设置") {
            Picker("编辑和试运行范围", selection: $group) {
                Text("未分组").tag("")
                ForEach(folders) { f in Text(f.name).tag(f.id) }
            }.onChange(of: group) { _ in reload() }
            ForEach(m.settings, id: \.key) { f in
                PluginSettingRow(field: f, fields: $fields)
                    .disabled(flowEnabled && f.key == m.handoff?.unitKey && fields[f.key] == "turn")
            }
            if let handoff = m.handoff { handoffPreferences(handoff) }
            if !m.settings.isEmpty { Button("保存本组设置") { savePreferences(m) } }
        }
    }
    private func simulation(_ m: PluginManifest) -> some View {
        Section {
            TextField("测试输入或 JSON 对象", text: $input).disableAutocorrection(true).autocapitalization(.none)
            ForEach(m.commands, id: \.name) { c in
                Button("/" + c.name) {
                    if c.file == true {
                        guard let b = center.registrations(ctx).first(where: { $0.m.id == item.id }) else {
                            report("该范围未启用"); return
                        }
                        fileRequest = PluginFileRequest(binding: b, command: c.name)
                    } else if PluginManifest.handoffCommands.contains(c.action.kind) {
                        report("仅在实际会话中可用。试运行不会修改计数、调用模型或读取摘要。", .preview)
                    } else { run(.command(c.name), c.input ? input : "") }
                }
            }
            ForEach(m.tools, id: \.name) { t in Button("AI · " + t.name) {
                if let b = center.registrations(ctx).first(where: { $0.m.id == item.id }) { run(.tool(b.toolID(t.name)), input) }
                else { report("该范围未启用") }
            } }
            ForEach(m.events, id: \.name) { e in
                let states = e.when == "always" ? (PluginManifest.eventStates[e.name] ?? []) : [e.when]
                ForEach(states, id: \.self) { status in
                    Button("模拟 " + e.name + " · " + status) { run(.event(status, name: e.name)) }
                }
            }
        } header: { Text("试运行") } footer: { Text("使用已保存的设置，仅显示结果，不发送、不改草稿、不写状态。") }
    }
    var body: some View {
        List {
            if let m = manifest {
                PluginSummary(m: m, origin: item.provenance)
                access(m)
                preferences(m)
                simulation(m)
            }
            if let versions = center.index.history?[item.id], !versions.isEmpty {
                Section("历史版本 · 预览后回退") {
                    ForEach(versions, id: \.digest) { version in
                        Button("v" + version.version + " · " + String(version.digest.prefix(12))) {
                            do { rollback = try center.rollbackPreview(version) }
                            catch { report(error.localizedDescription) }
                        }
                    }
                }
            }
            if let last = center.records.first(where: { $0.plugin == item.id }) {
                Text(verbatim: "最近 · \(last.reason) · \(last.result) · \(last.ms) ms")
            }
            NavigationLink("运行记录") { PluginHistory(id: item.id) }
            Section {
                Button("清除全部组的配置与状态", role: .destructive) { clearing = true }
                Button("卸载插件", role: .destructive) { removal = true }
            }
        }
        .sheet(item: $fileRequest) { request in
            PluginFilePicker(request: request, preview: true) { ctx == request.binding.context }
        }
        .sheet(item: $rollback) { p in PluginInstallSheet(preview: p, title: "回退预览") }
        .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let current = feedback { banner(current) }
        }
        .task {
            do { manifest = try center.manifest(item); reload() }
            catch { report(error.localizedDescription) }
            folders = await ChatStore.shared.listFolders()
        }
        .confirmationDialog("卸载插件？不会删除历史聊天。", isPresented: $removal, titleVisibility: .visible) {
            Button("卸载，保留数据", role: .destructive) { remove(false) }
            Button("卸载并清除数据", role: .destructive) { remove(true) }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清除所有会话组的插件配置与状态？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                do { try center.clear(item.id); reload() } catch { report(error.localizedDescription) }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct PluginSettingRow: View {
    let field: PluginManifest.Setting
    @Binding var fields: [String:String]
    private var value: Binding<String> {
        Binding(get: { fields[field.key] ?? field.value }, set: { fields[field.key] = $0 })
    }
    var body: some View {
        switch field.kind ?? "text" {
        case "toggle":
            Toggle(field.label, isOn: Binding(get: { value.wrappedValue == "true" },
                                             set: { value.wrappedValue = $0 ? "true" : "false" }))
        case "choice":
            Picker(field.label, selection: value) {
                ForEach(field.options ?? [], id: \.self) { option in Text(verbatim: option).tag(option) }
            }.pickerStyle(.menu)
        case "integer":
            if let lower = field.min, let upper = field.max, lower <= upper {
                let number = Binding<Int>(get: { Int(value.wrappedValue) ?? lower }, set: { value.wrappedValue = String($0) })
                Stepper(value: number, in: lower...upper) {
                    VStack(alignment: .leading) {
                        Text(verbatim: field.label + " · " + value.wrappedValue)
                        Text(verbatim: "\(lower) … \(upper)").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        default:
            VStack(alignment: .leading) {
                Text(verbatim: field.label).font(.caption).foregroundColor(.secondary)
                TextField(field.label, text: value)
            }
        }
    }
}

struct PluginFileRequest: Identifiable {
    let id = UUID()
    let binding: PluginBinding
    let command: String
}

@MainActor
struct PluginFilePicker: View {
    let request: PluginFileRequest
    let preview: Bool
    let current: @MainActor () async -> Bool
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var center = PluginCenter.shared
    @State private var choosing = false
    @State private var running = false
    @State private var visible = true
    @State private var response = ""
    @State private var job: Task<Void,Never>?
    private func receive(_ selection: Result<[URL], Error>) {
        guard case .success(let list) = selection, let url = list.first, !running, visible else { return }
        let b = request.binding
        let lease = PluginFileLease(url: url, binding: b, command: request.command)
        running = true; response = ""
        job = Task { @MainActor in
            defer { running = false }
            do {
                guard visible, !Task.isCancelled, await current() else { throw PluginFailure.stale }
                let (_, text) = try await center.invoke(b, trigger: .command(request.command), preview: preview, lease: lease) {
                    guard visible else { return false }; return await current()
                }
                if visible && !Task.isCancelled { response = text }
            } catch {
                if visible && !Task.isCancelled { response = (error as? PluginFailure ?? PluginFailure.io).localizedDescription }
            }
        }
    }
    var body: some View {
        MinisNavigationContainer {
            List {
                Section {
                    Text(verbatim: request.binding.m.name + " · /" + request.command).font(.headline)
                    Text("选择后立即运行。插件仅获得前 1024 字节的 UTF-8 文本、字节总数和截断标记。单次授权 60 秒到期，不传文件名和路径，不写入会话或发给模型。")
                    Button("选择文本并运行") { choosing = true }.disabled(running)
                    if running { ProgressView() }
                }
                if !response.isEmpty { Section("本机结果") { Text(verbatim: response).textSelection(.enabled) } }
            }
            .navigationTitle(preview ? "文件试运行" : "仅本机处理").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.plainText], allowsMultipleSelection: false, onCompletion: receive)
        }
        .onChange(of: center.revision) { _ in job?.cancel(); response = ""; dismiss() }
        .onAppear { visible = true }
        .onDisappear { if !choosing { visible = false; job?.cancel(); response = "" } }
    }
}


@MainActor
private struct PluginHandoffPickers: View {
    @Binding var skillID: String
    @Binding var modelID: String
    @ObservedObject private var skills = SkillStore.shared
    @ObservedObject private var providers = ProviderConfigStore.shared

    var body: some View {
        let models = PluginHandoffFlow.compactModels
        Picker("交接 Skill", selection: $skillID) {
            Text("内置交接摘要").tag("")
            ForEach(skills.skills) { skill in
                Text(verbatim: skill.name).tag(skill.id)
            }
            if !skillID.isEmpty && !skills.skills.contains(where: { $0.id == skillID }) {
                Text("已卸载，请重选").tag(skillID)
            }
        }
        Text("Skill 正文和会话摘录会发给本轮模型，只生成交接资料，不调用工具。请确保本会话已启用所选 Skill；正文变更后需重新保存。")
            .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        Picker("压缩模型", selection: $modelID) {
            Text("跟随本轮模型").tag("")
            ForEach(models) { entry in
                let label = providers.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                Text(verbatim: entry.model.displayName + " · " + label).tag(entry.id)
            }
            if !modelID.isEmpty && !models.contains(where: { $0.id == modelID }) {
                Text("模型不可用，请重选").tag(modelID)
            }
        }
        Text("压缩模型会收到历史文本、工具摘要、旧摘要和 Skill 结果，可能是另一服务商。只用于压缩，不更改会话模型。失败不自动换模型或续发。")
            .font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
