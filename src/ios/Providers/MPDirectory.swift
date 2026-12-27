import SwiftUI
import UniformTypeIdentifiers

@MainActor final class MPComputers: ObservableObject {
    static let shared = MPComputers()
    @Published var labels: [String:String] = UserDefaults.standard.dictionary(forKey:"mp.computers") as? [String:String] ?? [:] {
        didSet { UserDefaults.standard.set(labels,forKey:"mp.computers") }
    }
    @Published var selections: [String:String] = UserDefaults.standard.dictionary(forKey:"mp.sessions") as? [String:String] ?? [:] {
        didSet { UserDefaults.standard.set(selections,forKey:"mp.sessions") }
    }
    var running: [String:MPRun] = [:]
    func execute(id: String, session: String, command: String, timeout: Double, output: @escaping (String)->Void) async throws -> Int {
        guard labels[id] != nil, selections[session] == id, running[session] == nil else { throw MPFailure("计算机不可用或正在运行，请检查会话的计算机选择。") }
        let run = MPRun(try MPProfile.load(id), id)
        running[session] = run; defer { running[session] = nil }
        var exit: Int?
        let limit = Int(min(86400,max(1,timeout)))
        let req: MPObject = ["command":command,"session":session,"timeout":limit,"env":[String:String]()]
        try await run.start("exec", req:req, timeout:limit) { event in
            guard let e = event as? MPObject, exit == nil else { throw MPFailure() }
            if let text = e["stdout"] as? String { output(text) }
            if let text = e["stderr"] as? String { output(text) }
            exit = e["exit"] as? Int
        }
        guard let exit else { throw MPFailure("未收到退出码，命令可能已执行。") }; return exit
    }
}

struct MPChooser: View {
    let session: String?
    let ensure: (() async -> String)?
    @ObservedObject private var computers = MPComputers.shared
    var body: some View {
        Section {
            let selected = session.flatMap { computers.selections[$0] }
            Button { if let session { computers.selections[session] = nil } } label: {
                Label("本机 iSH", systemImage:selected == nil ? "checkmark.circle.fill" : "circle")
            }
            ForEach(computers.labels.keys.sorted(),id:\.self) { key in
                Button {
                    Task {
                        if let session { computers.selections[session] = key }
                        else if let sid = await ensure?(), !sid.isEmpty { computers.selections[sid] = key }
                    }
                } label: { Label(computers.labels[key] ?? key, systemImage:selected == key ? "checkmark.circle.fill" : "circle") }
            }
            NavigationLink("管理计算机与模型定义") { MPDirectory() }
        } header: { Text("此会话的计算机") } footer: {
            Text("选中后，shell_execute 的命令将发往该计算机。文件工具和构建器仍在本机运行。连接失败不会改为本地执行。")
        }
    }
}

struct MPDirectory: View {
    @ObservedObject private var computers = MPComputers.shared
    @State private var file = false
    @State private var link = ""
    @State private var message = ""
    @State private var draft: MPProfile?
    @State private var busy = false
    private let models = ["ollama-native", "openai-relay-with-headers"]
    private let machines = ["http-sandbox", "ssh-with-phone-commands", "microterm-for-minis"]
    var body: some View {
        List {
            if !computers.labels.isEmpty {
                Section("我的计算机") {
                    ForEach(computers.labels.keys.sorted(), id:\.self) { key in
                        NavigationLink(computers.labels[key] ?? key) { MPDetail(id:key) }
                    }.onDelete { offsets in
                        let keys = computers.labels.keys.sorted()
                        for index in offsets {
                            let id = keys[index]
                            for r in computers.running.values where r.instance == id { r.stop() }
                            computers.labels[id] = nil
                            ProviderKeychainHelper.deleteDefinitionKey(instanceId:id)
                        }
                    }
                }
            }
            Section("模型定义") { entries(models, kind:"model") }
            Section("计算机定义") { entries(machines, kind:"computer") }
            Section {
                Button("从文件导入 provider.js") { file = true }
                Button("从剪贴板读取") { read { (UIPasteboard.general.string ?? "", "剪贴板") } }
                TextField("https://…/provider.js",text:$link).textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("从 HTTPS 获取供审核") { let url = link; read { (try await MPRun.download(url),url) } }.disabled(link.isEmpty)
            } footer: { Text("最多 256 KB。仅在确认后添加，脚本更新不会自动安装。") }
            if busy { ProgressView() }
            if !message.isEmpty { Text(message) }
            Link("OpenMinis / MinisProviders · MIT", destination:URL(string:"https://github.com/OpenMinis/MinisProviders")!)
        }
        .navigationTitle("MinisProviders").disabled(busy)
        .sheet(isPresented:Binding(get:{draft != nil},set:{if !$0 {draft=nil}})) {
            if let draft { NavigationView { MPForm(profile:draft) }.navigationViewStyle(.stack) }
        }
        .fileImporter(isPresented:$file,allowedContentTypes:[.javaScript,.plainText]) { result in
            guard case .success(let url) = result else { return }
            read {
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let f = try FileHandle(forReadingFrom:url); defer { try? f.close() }
                guard let b = try f.read(upToCount:262145), let text = String(data:b,encoding:.utf8) else { throw MPFailure() }
                return (text,url.lastPathComponent)
            }
        }
    }
    private func entries(_ list: [String], kind: String) -> some View {
        ForEach(list,id:\.self) { item in
            Button { read { (try MPProfile.resource("\(kind)-providers/\(item)/provider.js"),"OpenMinis · 9315cc2") } } label: {
                Label(item, systemImage:kind == "model" ? "cpu" : "desktopcomputer")
            }
        }
    }
    private func read(_ action: @escaping () async throws -> (String,String)) {
        busy = true; message = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                let (code, origin) = try await action()
                var p = MPProfile(source:code,origin:origin)
                try await MPRun(p).start("inspect",timeout:10) { value in
                    let m = try JSONDecoder().decode(MPManifest.self,from:JSONSerialization.data(withJSONObject:value))
                    guard p.manifest == nil, m.fields.count <= 64, Set(m.fields.map(\.key)).count == m.fields.count else { throw MPFailure() }
                    p.manifest = m
                    for f in m.fields { p.config[f.key] = f.type == "secret" ? "" : f.initial }
                }
                guard p.manifest != nil else { throw MPFailure() }; draft = p
            } catch { message = "无法读入定义，请检查文件大小、地址和 API 版本。" }
        }
    }
}

private struct MPForm: View {
    @Environment(\.dismiss) private var dismiss
    @State var profile: MPProfile
    @State private var label = ""
    @State private var notice = ""
    @State private var approved = false
    @State private var busy = false
    var body: some View {
        Form {
            if let m = profile.manifest {
                Section {
                    Text(m.id + " · " + m.version)
                    Text(profile.origin).font(.footnote)
                    NavigationLink("查看源代码") { ScrollView { Text(verbatim:profile.source).font(.system(.caption, design:.monospaced)).textSelection(.enabled) } }
                    Text(m.capabilities).font(.caption)
                }
                Section {
                    TextField(m.name,text:$label)
                    ForEach(m.fields,id:\.key) { field($0) }
                    if !profile.ssh && !profile.micro && profile.config["url"] == nil && profile.config["baseURL"] == nil {
                        TextField("HTTPS 服务地址",text:$profile.endpoint).textInputAutocapitalization(.never)
                    }
                    if profile.ssh {
                        Button("获取 SSH 指纹（不登录）") { probe() }
                        Text(profile.pin).font(.caption).textSelection(.enabled)
                        Text("请与服务器管理员核对指纹后再确认。测试将写入 ~/.cache/minis/bin。")
                    }
                }
                Section {
                    Text(m.computer ? "脚本可读取所选会话的命令和本配置。" : "脚本可读取模型请求和本配置的密钥。")
                    if profile.micro || profile.ssh {
                        Text("允许此计算机调用只读的 apple-time、minis-info；不共享手机目录或网络代理。")
                        if profile.micro { Text("首次启动将下载模拟器和 Alpine，需支持共享内存的 WebKit。") }
                    } else { Text("允许访问：" + profile.server) }
                    Toggle("已审核来源、地址和权限",isOn:$approved)
                    Button("确认并添加") { save(m) }.disabled(!approved)
                    if !notice.isEmpty { Text(notice) }
                }
            }
        }.navigationTitle(profile.manifest?.name ?? "Provider").disabled(busy)
        .toolbar { Button("取消") { dismiss() } }
        .onChange(of:profile.config) { _ in approved = false; profile.pin = "" }
        .onChange(of:profile.endpoint) { _ in approved = false }
    }
    @ViewBuilder private func field(_ f: MPManifest.Field) -> some View {
        let v = Binding<String>(get:{profile.config[f.key] ?? ""},set:{profile.config[f.key]=$0})
        switch f.type {
        case "toggle": Toggle(f.label,isOn:Binding(get:{v.wrappedValue == "true"},set:{v.wrappedValue=String($0)}))
        case "select": Picker(f.label,selection:v) { ForEach(f.options ?? [],id:\.self) { Text($0).tag($0) } }
        case "secret": SecureField(f.label,text:v).textContentType(.oneTimeCode)
        default: VStack(alignment:.leading) { Text(f.label).font(.caption); TextField(f.label,text:v).textInputAutocapitalization(.never).disableAutocorrection(true) }
        }
        if let help = f.help { Text(help).font(.caption).foregroundStyle(.secondary) }
    }
    private func probe() {
        busy = true; approved = false; profile.pin = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                let a: MPObject = ["op":"probe","host":profile.config["host"] ?? "","port":Int(profile.config["port"] ?? "22") ?? 22]
                let r = try await MPNative.call(a) as? MPObject
                profile.pin = r?["pin"] as? String ?? ""; notice = ""
            } catch { notice = error.localizedDescription }
        }
    }
    private func save(_ m: MPManifest) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try profile.validate()
                let name = label.isEmpty ? m.name : label
                if m.computer {
                    let key = UUID().uuidString
                    guard ProviderKeychainHelper.storeNewDefinitionKey(try profile.encoded,instanceId:key) else { throw MPFailure() }
                    MPComputers.shared.labels[key] = name
                } else { try await ProviderConfigStore.shared.addDefinition(label:name,profile:profile) }
                dismiss()
            } catch { notice = error.localizedDescription }
        }
    }
}

struct MPDetail: View {
    let id: String
    @State private var profile: MPProfile?
    @State private var output = ""
    @State private var line = ""
    @State private var active: MPRun?
    @State private var terminal = false
    var body: some View {
        Form {
            if let p = profile, let m = p.manifest {
                Section { Text(m.name); Text(p.origin); Text(m.version); Text(p.ssh ? p.pin : p.server) }
                NavigationLink("查看定义") { ScrollView { Text(verbatim:p.source).textSelection(.enabled) } }
                if active == nil {
                    Button(m.computer ? "测试连接" : "测试模型列表") { run(p,mode:m.computer ? "test" : "models") }
                    if m.terminal { Button("打开行终端") { run(p,mode:"terminal") } }
                } else {
                    Button("停止") { active?.stop() }
                    if terminal {
                        TextField("输入命令",text:$line).textInputAutocapitalization(.never).disableAutocorrection(true)
                        Button("发送") { active?.write(line + "\n"); line = "" }
                        Button("Ctrl+C") { active?.write("\u{3}") }
                    }
                }
            }
            Text(verbatim:output).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
        }.onAppear { do { profile = try MPProfile.load(id) } catch { output = error.localizedDescription } }
        .onDisappear { active?.stop() }
    }
    private func run(_ p: MPProfile, mode: String) {
        output = ""; terminal = mode == "terminal"
        let r = MPRun(p,id); active = r
        Task { @MainActor in
            defer { active = nil }
            do {
                try await r.start(mode,req:["session":id,"cols":80,"rows":24,"env":[String:String]()],timeout: terminal ? 3600 : 300) { value in
                    let obj = value as? MPObject
                    let text = obj?["stdout"] as? String ?? obj?["stderr"] as? String ?? String(describing:value)
                    output = String((output + text).suffix(16000))
                }
            } catch { output += "\n" + error.localizedDescription }
        }
    }
}

struct MPModelProvider: LLMProvider {
    let instance: ProviderInstance
    let profile: MPProfile
    var providerInstanceId: String? { instance.id }
    var name: String { instance.label }
    var model: LLMModel
    var customBaseURL: String? { profile.server }
    var appendV1Suffix = false
    var isOAuth = false
    var isAzure = false
    var forceResponsesAPI: Bool { profile.manifest?.format == "openai-responses" }
    var usesChatCompletionsAPI: Bool { !forceResponsesAPI }
    var supportsImages: Bool { false }
    var supportsStreaming: Bool { true }
    var supportsTools: Bool { true }
    init(_ instance: ProviderInstance, _ profile: MPProfile, _ model: LLMModel) { self.instance=instance;self.profile=profile;self.model=model }
    func sendMessage(messages:[LLMMessage],systemPrompt:String?,maxTokens:Int,temperature:Double?) async throws -> LLMResponse {
        var text="";let source = try await streamMessage(messages:messages,systemPrompt:systemPrompt,maxTokens:maxTokens,temperature:temperature)
        for try await line in source {if case .text(let s)=line{text += s}}
        return LLMResponse(text:text,stopReason:nil,usage:nil)
    }
    func streamMessage(messages:[LLMMessage],systemPrompt:String?,maxTokens:Int,temperature:Double?) async throws -> AsyncThrowingStream<LLMStreamChunk,Error> {
        let body: MPObject = ["model":model.id,"messages":messages.map { ["role":$0.role.rawValue,"content":$0.content] },"stream":true,"max_tokens":maxTokens]
        var merged=body
        if let systemPrompt,!systemPrompt.isEmpty { merged["messages"] = [["role":"system","content":systemPrompt]] + (body["messages"] as? [MPObject] ?? []) }
        if let temperature { merged["temperature"] = temperature }
        if forceResponsesAPI {
            merged["input"] = merged.removeValue(forKey:"messages")
            merged["max_output_tokens"] = merged.removeValue(forKey:"max_tokens")
        }
        return AsyncThrowingStream { c in
            let task=Task {
                do { c.yield(.started)
                    for try await line in MPRun.stream(profile,id:instance.id,body:merged) {
                        let payload=String(line.dropFirst(6)).trimmingCharacters(in:.whitespaces)
                        if payload == "[DONE]" { c.yield(.finished(stopReason:nil));break }
                        guard let d=payload.data(using:.utf8),let json=try? JSONSerialization.jsonObject(with:d) as? MPObject else { continue }
                        if json["type"] as? String == "response.output_text.delta", let value = json["delta"] as? String { c.yield(.text(value)); continue }
                        guard let choices=json["choices"] as? [MPObject], let first=choices.first,let delta=first["delta"] as? MPObject else {continue}
                        if let value=delta["content"] as? String,!value.isEmpty { c.yield(.text(value)) }
                    };c.finish()
                } catch {c.finish(throwing:error)}
            };c.onTermination={_ in task.cancel()}
        }
    }
}
