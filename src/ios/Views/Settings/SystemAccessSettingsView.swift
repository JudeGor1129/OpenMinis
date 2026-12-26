import SwiftUI

struct SystemAccessSettingsView: View {
    @AppStorage(SystemAccessBootstrapMode.preferenceKey) private var bootstrapMode = "rootless"
    @State private var status = "尚未验证 helper 身份"
    @State private var identityDetails = ""
    @State private var isVerifyingIdentity = false
    private var helperPackaged: Bool { OpenMinisPrivilegedHelperPackaged() }

    var body: some View {
        List {
            Section("越狱环境") {
                Picker("路径映射", selection: Binding(
                    get: { bootstrapMode },
                    set: { value in
                        guard value != bootstrapMode else { return }
                        SystemAccessBootstrapContext.invalidate()
                        bootstrapMode = SystemAccessBootstrapMode(rawValue: value) == nil ? "rootless" : value
                    })) {
                    Text("普通 Rootless").tag("rootless")
                    Text("RootHide").tag("roothide")
                }
                .pickerStyle(.segmented)
                Text((SystemAccessBootstrapMode(rawValue: bootstrapMode) ?? .rootless).subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                Text("只改变路径映射，不会开启或扩大本会话权限；切换会取消在途请求。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Label("系统目录权限按会话控制", systemImage: "lock.shield")
                Text("默认关闭。请进入目标会话，在消息页右上角 More 菜单中打开“本会话权限”。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !helperPackaged {
                    Label("当前安装包不包含系统 helper。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            } footer: {
                Text("权限不会从一个会话继承到另一个会话。写入和回滚仍需要前台确认、旧哈希校验、备份、审计和原子替换。")
            }

            Section("能力状态") {
                Button("验证 root helper 身份") { verifyIdentity() }
                    .disabled(!helperPackaged || isVerifyingIdentity)
                if isVerifyingIdentity {
                    HStack { ProgressView(); Text("正在验证 helper 身份…") }
                }
                Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if !identityDetails.isEmpty {
                    Text(identityDetails).font(.caption.monospaced()).textSelection(.enabled)
                }
                Text(OpenMinisNativeIdentity()).font(.caption2).textSelection(.enabled)
            }

            Section("路径范围") {
                Text("只读：系统日志、越狱日志、dpkg 元数据、PreferenceLoader、PreferenceBundles、MobileSubstrate 配置与 APT 配置中的小型 UTF-8 文本。")
                Text("有限写入：所选越狱环境的临时目录、PreferenceLoader、PreferenceBundles、MobileSubstrate 动态库与移动偏好。")
                Text("专家写入：专家模式额外开放所选越狱环境的 etc、usr/local、Library/LaunchDaemons。")
                Text("始终禁止：Keychain、设备节点、trust/dyld 缓存、/System、系统 /usr、/bin、/sbin、原始 preboot 和 /private/var/db。")
                    .foregroundStyle(.red)
            }

        }
        .navigationTitle("系统目录访问")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func verifyIdentity() {
        guard !isVerifyingIdentity else { return }
        isVerifyingIdentity = true
        Task { @MainActor in
            defer { isVerifyingIdentity = false }
            let response = await SystemHelperClient.probeIdentity()
            status = response.ok
                ? "身份已验证：helper 的 uid/euid/gid/egid 均为 0。文件读写能力仍需单独验证。"
                : "验证失败：\(response.error ?? response.code ?? "未知错误")"
            identityDetails = response.diagnosticSummary
        }
    }

}
