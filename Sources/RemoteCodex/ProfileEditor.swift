import SwiftUI
import RemoteCodexCore

struct ProfileEditor: View {
    @Binding var profile: ServerProfile
    var isNew: Bool
    var close: () -> Void
    var save: (ServerProfile) throws -> Void
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(isNew ? "添加成员" : "编辑成员").font(.title2.weight(.semibold))
            Form {
                Picker("运行引擎", selection: $profile.backend) {
                    ForEach(AgentKind.allCases) { kind in Text(kind.title).tag(kind) }
                }.pickerStyle(.segmented)
                TextField("成员姓名", text: $profile.name)
                Picker("组织角色", selection: $profile.identity.role) {
                    ForEach(MemberRole.allCases) { role in Text(role.title).tag(role) }
                }
                TextField("专业职责", text: $profile.identity.specialty, prompt: Text("例如：后端开发、测试、项目规划"))
                TextField("主机 / SSH 别名", text: $profile.host, prompt: Text("例如 dev-server 或 192.168.1.10"))
                TextField("用户名（可选）", text: $profile.user)
                TextField("端口（可选）", text: $profile.port, prompt: Text("留空使用 SSH 配置"))
                TextField("私钥路径（可选）", text: $profile.identityFile, prompt: Text("例如 ~/.ssh/id_ed25519"))
                TextField("远端可执行路径", text: Binding(get: { profile.executablePath }, set: { profile.executablePath = $0 }), prompt: Text(profile.backend == .codex ? "codex 或绝对路径" : "dsh 或绝对路径"))
                if profile.backend == .dsh { TextField("DSH profile", text: $profile.dshProfile) }
                Toggle("远端常驻执行", isOn: $profile.persistent)
                if profile.persistent {
                    TextField("Supervisor 脚本路径", text: $profile.supervisorPath)
                    Text("需先在远端安装并启动 bots-supervisor。退出本客户端只暂离，任务可继续运行。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("远端工作目录", text: $profile.directory, prompt: Text("例如 /data/lyy/project"))
            }.textFieldStyle(.roundedBorder)
            Text("使用系统 ~/.ssh/config、密钥和 ssh-agent。首次连接请先在终端 SSH 登录并核对主机指纹；当前版本不支持交互式密码或 MFA。远端需已安装所选 Agent 并配置好模型服务。DSH 使用 ACP profile，实际权限由远端配置决定。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { close() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "添加成员" : "保存修改") {
                    do { try save(profile); close() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 600)
    }
}
