import SwiftUI
import UniformTypeIdentifiers

private func grantLabel(_ grant: String) -> String {
    switch grant {
    case "script": return "执行受限 JavaScript（仅本机）"
    case "command": return "运行本地命令"
    case "storage": return "读写本组插件状态"
    case "draft": return "填入草稿（不会发送）"
    case "event": return "接收回合结束状态"
    case "model": return "向模型提供工具和结果（可能含设置值）"
    default: return grant
    }
}

struct PluginSummary: View {
    let m: PluginManifest
    var origin: String? = nil
    var body: some View {
        Section("包信息") {
            Text(verbatim: m.name).font(.headline)
            Text(verbatim: "\(m.id) · v\(m.version) · API \(m.api)")
            Text(verbatim: "作者声明：" + m.author)
            if let origin { Label(origin, systemImage: "checkmark.seal").font(.footnote) }
            else { Label("本地导入 · 未验证来源", systemImage: "exclamationmark.triangle").foregroundColor(.orange) }
        }
        Section("提供的功能") {
            ForEach(m.commands, id: \.name) { c in Text(verbatim: "/\(c.name) · \(c.description) → \(c.action.kind)") }
            ForEach(m.tools, id: \.name) { t in Text(verbatim: "AI · \(t.name) · \(t.description)") }
            ForEach(m.events, id: \.name) { e in Text(verbatim: "回合结束 · \(e.when) → \(e.action.kind)") }
        }
        if m.permissions.contains("script") {
            Section("代码审阅 · SDK 2") {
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
                Button { selecting = true } label: { Label("从文件导入", systemImage: "square.and.arrow.down") }.disabled(busy)
                if busy { ProgressView("校验插件包…") }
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
    @State private var input = ""
    @State private var message = ""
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
        fields = [:]; message = ""
        do {
            let values = try center.disk.values(item.id, ctx.scope)
            for f in manifest?.settings ?? [] { fields[f.key] = values.fields[f.key] ?? f.value }
        } catch { message = error.localizedDescription }
    }
    private func run(_ trigger: PluginCenter.Trigger, _ text: String = "") {
        guard let b = center.registrations(ctx).first(where: { $0.m.id == item.id }) else {
            message = "请先在选定范围启用插件并关闭全局暂停。"; return
        }
        Task { @MainActor in
            do {
                let (kind, value) = try await center.invoke(b, trigger: trigger, input: text, preview: true) { ctx == b.context }
                if ctx == b.context { message = "模拟 \(kind) · \(value)" }
            } catch { message = error.localizedDescription }
        }
    }
    private func remove(_ erase: Bool) {
        do { try center.uninstall(item, erase: erase); dismiss() } catch { message = error.localizedDescription }
    }
    private func access(_ m: PluginManifest) -> some View {
        Section {
            Toggle("所有会话组（包括未分组）", isOn: $draft.global)
            if !draft.global { ForEach(folders) { f in Toggle(f.name, isOn: membership(\.groups, f.id)) } }
            ForEach(m.permissions, id: \.self) { p in Toggle(grantLabel(p), isOn: membership(\.grants, p)) }
            Button("确认权限并启用") {
                do {
                    var updated = draft; updated.enabled = true; updated.isolated = false
                    try center.configure(updated); draft = updated; message = "授权已保存"
                } catch { message = error.localizedDescription }
            }
            if draft.enabled {
                Button("停用并撤销权限", role: .destructive) {
                    do {
                        var updated = draft; updated.enabled = false; updated.grants = []
                        try center.configure(updated); draft = updated; message = "已停用，保留设置与数据"
                    } catch { message = error.localizedDescription }
                }
            }
        } header: { Text("授权范围") } footer: { Text("修改后请点确认。除模型权限外，声明的能力均为必需。会话中可通过 / 菜单临时暂停，子代理不继承。") }
    }
    private func preferences(_ m: PluginManifest) -> some View {
        Section("分组设置") {
            Picker("编辑和试运行范围", selection: $group) {
                Text("未分组").tag("")
                ForEach(folders) { f in Text(f.name).tag(f.id) }
            }.onChange(of: group) { _ in reload() }
            ForEach(m.settings, id: \.key) { f in
                VStack(alignment: .leading) {
                    Text(f.label).font(.caption).foregroundColor(.secondary)
                    TextField(f.label, text: Binding(get: { fields[f.key] ?? f.value }, set: { fields[f.key] = $0 }))
                }
            }
            if !m.settings.isEmpty {
                Button("保存本组设置") {
                    do { try center.settings(item.id, scope: ctx.scope, fields: fields); message = "已保存" }
                    catch { message = error.localizedDescription }
                }
            }
        }
    }
    private func simulation(_ m: PluginManifest) -> some View {
        Section {
            TextField("测试输入", text: $input)
            ForEach(m.commands, id: \.name) { c in Button("/" + c.name) { run(.command(c.name), c.input ? input : "") } }
            ForEach(m.tools, id: \.name) { t in Button("AI · " + t.name) {
                if let b = center.registrations(ctx).first(where: { $0.m.id == item.id }) { run(.tool(b.toolID(t.name)), input) }
                else { message = "该范围未启用" }
            } }
            if let e = m.events.first {
                if e.when != "stopped" { Button("模拟完成") { run(.event("finished")) } }
                if e.when != "finished" { Button("模拟停止") { run(.event("stopped")) } }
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
                            catch { message = error.localizedDescription }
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
        .sheet(item: $rollback) { p in PluginInstallSheet(preview: p, title: "回退预览") }
        .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if !message.isEmpty {
                HStack {
                    ScrollView { Text(verbatim: message).textSelection(.enabled) }.frame(maxHeight: 90)
                    Button("关闭") { message = "" }
                }.padding().background(.regularMaterial)
            }
        }
        .task {
            do { manifest = try center.manifest(item); reload() }
            catch { message = error.localizedDescription }
            folders = await ChatStore.shared.listFolders()
        }
        .confirmationDialog("卸载插件？不会删除历史聊天。", isPresented: $removal, titleVisibility: .visible) {
            Button("卸载，保留数据", role: .destructive) { remove(false) }
            Button("卸载并清除数据", role: .destructive) { remove(true) }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清除所有会话组的插件配置与状态？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                do { try center.clear(item.id); reload() } catch { message = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        }
    }
}
