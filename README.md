# Remote Codex

原生 macOS SSH 对话客户端。界面运行在 Mac 上，Codex、项目文件、命令执行和模型服务配置位于远端机器。

## 使用

1. 远端安装支持 `app-server --listen stdio://` 的 Codex，完成模型配置或登录。
2. 在 Mac 终端先通过 SSH 登录目标机器，核对主机指纹，并确保密钥认证可用。
3. 运行 `make run`，点击“添加服务器”。填写 SSH 主机别名、远端工作目录和 Codex 路径，保存后连接。
4. 直接输入消息即可创建会话；也可以从侧栏选择历史会话。使用 ⌘ Return 发送、停止按钮中断当前任务。

已构建的程序位于 `dist/Remote Codex.app`，可直接双击打开。菜单中的“新建会话”快捷键为 ⌘N。

推荐在 `~/.ssh/config` 配置别名，程序会复用其中的用户名、端口、IdentityFile、ProxyJump 等系统 SSH 配置：

```sshconfig
Host my-dev
    HostName 192.168.1.10
    User developer
    IdentityFile ~/.ssh/id_ed25519
```

先在终端执行 `ssh my-dev` 核对指纹并验证登录，程序的主机字段填写 `my-dev`。端口、用户名、私钥路径可以留空。程序使用 BatchMode，仅支持无需交互的密钥/agent 登录，不支持密码、密钥口令弹窗和交互 MFA。

远端 Codex 通过 nvm 等方式安装时，非交互 SSH 的 PATH 可能不同。此时填写远端 Codex 的绝对可执行路径。客户端会把该路径所在目录加入远端 PATH，使同一 nvm 安装目录中的 node 可用。工作目录使用远端绝对路径，例如 `/data/lyy/project`；不要使用 `~`。历史列表按工作目录精确筛选，建议始终使用相同的目录路径。

## 已实现

- 多个服务器配置，系统 SSH 密钥认证、主机指纹校验、超时和 keepalive。
- 流式多轮对话、命令输出、文件修改与累计 diff。
- 本次命令/文件审批、补充问题表单，以及未知后端请求的明确拒绝。
- 远端历史会话分页、恢复、最近会话记忆；沿用会话模型/provider。
- 连接诊断、错误提示、停止任务、退出时的活动任务提示。

新建或恢复会话时设置 `on-request` 审批和 `workspace-write` 沙箱。审批是否触发由远端 Codex 的策略决定，并非每条命令都会询问。额外权限申请和 MCP 交互表单暂不支持，客户端回传拒绝；动态工具等未知服务端请求返回协议错误，不会自动批准。

## 构建与验证

需要 macOS 14+、Swift 6 工具链和 Command Line Tools。无第三方包依赖。

```sh
make app
make test
make smoke
```

- `make app`：Release 构建、打包并进行本机 ad-hoc 签名；输出 `dist/Remote Codex.app`。
- `make test`：运行独立的 Swift 核心检查程序，覆盖 SSH 参数、真实进程管道、协议分片、超时、断线、审批、历史恢复和事件顺序。无需 XCTest 或完整 Xcode。
- `make smoke`：在临时 CODEX_HOME 中连接本机真实 Codex，检查初始化和历史列表读取，不启动模型任务。可通过 `make smoke CODEX=/absolute/path/to/codex` 指定路径。
- `make check`：核心检查和 Release .app 构建。
- `make run`：构建并打开程序。

本机验证环境为 arm64 macOS 26.0.1、Swift 6.2.3、codex-cli 0.173.0。已在一台 Linux 服务器验证 SSH 连接、app-server 初始化及历史列表读取。模型回复和服务器沙箱执行仍需使用目标工作流验证，尚未列为已通过项。

## DeepSeek Harness 接入规划

计划在 remote 模式中增加 DeepSeek Harness 后端，通过 SSH 连接远端 `dsh --profile acp`。协议差异、能力边界、兼容迁移和实施验收见 [DSH ACP 接入设计](docs/deepseek-harness-acp-design.md)。目前仅有设计文档，尚未实现客户端接入。可先参照 [DSH ACP 手动测试指南](docs/deepseek-harness-acp-manual-verification.md)，直接在终端验证远端 DSH。该终端链路已由用户手动验证模型回复、远端查询命令及单次允许审批；当前远端 workspace-write 沙箱不可用，详见指南中的验收记录。

## 终端手动验证

可以不启动 macOS 客户端，在 Mac 终端通过 SSH 启动远端 app-server，手工验证握手、多轮对话、命令执行、审批、停止和会话恢复。完整步骤见 [终端手动验证指南](docs/manual-verification.md)。

协议按一行一条 JSON 解析。粘贴时不要带代码框标记、空行或 JSON 中间的真实换行；指南提供了短初始化消息，并说明 `EOF while parsing a string` 等解析错误的处理方式。

## 数据与连接生命周期

服务器配置和每个配置最近的会话 ID 存在 `~/Library/Application Support/RemoteCodex/servers.json`，不保存私钥内容、密码或模型凭据。对话历史保存在远端 Codex。

第一版直接通过 SSH 启动 stdio app-server，不采用常驻 proxy 模式。断网或退出程序后，不保证正在执行的任务继续；“断开连接”不等于可靠取消任务。需要停止时，先点击停止，等待“已停止”状态。断线或请求超时后重连会恢复最近会话，不自动重发用户输入，以避免重复执行副作用操作。

客户端限制单条输入为 256 KB、单条协议消息为 16 MB，并截断超长输出的显示；远端保留的历史不受显示截断影响。

## 代码结构

```text
Sources/
  RemoteCodex/           SwiftUI 界面和应用生命周期
  RemoteCodexCore/
    ServerProfile.swift  SSH 参数与配置存储
    Transport.swift      子进程、输入输出、退出回调
    RPCClient.swift      双向 JSON-RPC、超时和断线
    SessionStore.swift   会话、任务、历史与审批状态
    Timeline.swift       历史/流式条目的合并
    JSON.swift           JSON 值和逐行字节解析
Tests/RemoteCodexCoreTests/  独立核心检查程序
scripts/                    .app 元数据和真实后端握手检查
```

完整设计见 [DESIGN.md](DESIGN.md)。
