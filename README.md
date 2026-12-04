# bots

原生 macOS 远程 Bot 工作台。新建 Bot 时选择 **Codex** 或 **DeepSeek Harness（DSH ACP）**，通过系统 SSH 在服务器的真实项目目录中对话和执行任务。

界面分为 Bot 与会话导航、对话工作区、运行详情三栏，显示当前 Bot、模型、任务状态、工具记录和待审批数量。可以创建多个 Bot，每个 Bot 独立保持连接，可同时执行各自任务。

## 使用

1. 在远端安装 Codex 或 DSH，完成对应后端的模型配置/登录。
2. 在 Mac 终端先通过 SSH 登录服务器，核对主机指纹，确保密钥认证可用。
3. 运行 `make run` 或双击 `dist/bots.app`，点击「新建 Bot」。
4. 选择运行引擎，填写 Bot 名称、SSH 别名、远端可执行路径和工作目录。DSH 默认 profile 为 `acp`。
5. 保存并连接后，直接发送消息，或从会话列表恢复已有上下文。Enter 发送、Shift+Enter 换行，⌘N 新建 Bot，⇧⌘N 新建会话；执行中可点击停止。
6. 点击左侧其他 Bot 只切换显示，原 Bot 的连接和任务继续；首次点击尚未启动的 Bot 时建立连接。每个 Bot 分别保存输入草稿，侧栏显示后台状态和待审批数量。

已保存的 Codex 连接会继续读取，缺少 backend 字段的旧配置默认按 Codex 处理。程序改名为 bots，同时保留旧版 bundle identifier 和配置路径以兼容现有连接。

推荐在 `~/.ssh/config` 配置别名：

```sshconfig
Host my-dev
    HostName 192.168.1.10
    User developer
    IdentityFile ~/.ssh/id_ed25519
```

主机字段填写 `my-dev`，用户名、端口和私钥路径可留空，遵从系统 SSH 配置。仅支持无需交互的密钥/agent 登录，不支持密码、密钥口令弹窗或交互 MFA。首次连接先在终端核对主机指纹。

通过 nvm 安装的程序推荐填写远端绝对路径。客户端会把可执行文件所在目录加入远端 PATH，使同目录的 node 可用。工作目录必须是远端绝对路径，不使用 `~`。

本次 DSH 连接使用 `/data/lyy/.nvm/versions/node/v24.21.0/bin/dsh`，工作目录为 `/data/lyy/opensource`。这些值属于服务器，其他环境应替换为实际路径。

新建 Bot 可在已连接或任务执行期间使用。新 Bot 默认复用当前服务器、引擎和工作目录，但使用独立身份，不继承最近会话。创建时保留当前活动 Bot 和任务；离线创建后选中新 Bot。修改已有 Bot 的运行配置需先断开目标 Bot，其他 Bot 可继续运行。审批到达时优先显示审批面板，处理后继续编辑 Bot 草稿。

## 后端能力

| 功能 | Codex | DSH ACP |
| --- | --- | --- |
| 启动 | `codex app-server --listen stdio://` | `dsh --profile acp` |
| 文本对话 | 流式消息增量 | 按已提交的消息内容块更新 |
| 工具记录 | 命令输出、文件变更、累计 diff | 通用工具名、输入、结果和状态 |
| 权限审批 | 命令/文件审批及补充问题 | 后端提供的本次允许/拒绝选项 |
| 历史 | 远端列表、恢复、历史条目 | 根据 capabilities 列表/恢复，显示本地已见消息，不回放远端旧消息 |
| 停止 | turn/interrupt | session/cancel，并等待原 prompt 结算 |
| 模型 | 沿用远端会话配置 | 显示 profile 配置及返回的当前模型 |

Codex 新建/恢复会话使用 `on-request` 审批和 `workspace-write` 沙箱。DSH 的权限由远端 profile 决定，不把 cwd 或 ACP 能力协商当成沙箱。`danger-full-access` 等申请会在审批面板中展示工具参数，客户端不会自动批准。

DSH 长任务不使用管理请求的 30 秒超时；任务进行中仍可处理审批和停止。恢复时明确提示“上下文已恢复，历史消息不回放”，只显示本客户端已接收的内容。同连接内切换会话保留已见消息，跨连接不额外读取私有历史文件。

当前 DSH 客户端只支持文本对话和通用工具内容，不提供模型切换控件、图片、交互式终端、文件代理或 DSH 专用计划/展示卡片。未知客户端请求返回错误，不在 Mac 上代执行远端工具。

## 构建与验证

需要 macOS 14+、Swift 6 工具链和 Command Line Tools；无第三方包依赖。所有构建与检查通过 make：

```sh
make check
make test-long
make smoke
```

- `make app`：Release 构建、打包并 ad-hoc 签名，输出 `dist/bots.app`。
- `make test`：核心检查，包含原 Codex 回归、旧配置迁移、ACP 信封、审批、取消、消息合并和恢复边界。无需 XCTest 或完整 Xcode。
- `make test-long`：保持 ACP prompt 超过 30 秒，验证不会被管理请求超时误杀，约需 31 秒。
- `make smoke`：临时 CODEX_HOME 中的真实本机 Codex 握手及列表检查，不调用模型。
- `make check`：核心检查、Supervisor 集成测试与 Release .app 构建。
- `make test-supervisor`：本地 Unix Socket、代理及常驻后端生命周期测试，不调用模型。
- `make install-supervisor`：在远端 Linux 仓库副本中显式安装并启动用户服务。
- `make run`：构建并打开程序。

可显式运行真实远端 DSH 检查：

```sh
make smoke-dsh DSH_HOST=anvildev DSH_PATH=/data/lyy/.nvm/versions/node/v24.21.0/bin/dsh DSH_CWD=/data/lyy/opensource
```

此检查使用实际 SessionStore 和 SSH 创建一个持久化测试会话，调用模型只回复标记，再关闭会话；不会自动批准任何权限，也不要求执行工具。检查失败或意外出现权限申请时尝试取消并关闭连接。

2026-12-03 验证环境为 arm64 macOS 26.0.1、Swift 6.2.3。本次 bots 改名及新建流程通过 32 项核心检查和 Release 构建；此前 DSH 接入已通过 31 秒长请求检查及真实 DSH SSH 模型对话检查。实际界面验证了创建 DSH 连接、模型回复、运行中停止、优雅断开及重连后的上下文恢复，旧 Codex 连接保留。Codex 既有回归继续通过，模型/工具测试按各自指南中的记录区分覆盖范围。

本次实际窗口另验证了已连接 DSH 时创建 Bot、保留原活动会话、新 Bot 不继承会话、切换、编辑名称及 ⌘N 打开创建表单。

本次 SQLite 存储改造通过 35 项核心检查及 Release 构建，覆盖事务回滚、旧 JSON 迁移、迁移失败重试和删空后不重复导入。

2026-12-04 持久连接三个阶段通过 41 项 Swift 核心检查、5 项 Supervisor 集成测试、31 秒长请求检查及 Release 构建。测试不调用真实模型，远端服务需按部署指南安装。本轮原生界面控制服务不可用，未实测窗口交互。

## 手动验证与设计

- [Codex 终端手动验证](docs/manual-verification.md)
- [DSH ACP 终端手动测试](docs/deepseek-harness-acp-manual-verification.md)
- [DSH ACP 协议设计及源码依据](docs/deepseek-harness-acp-design.md)
- [当前客户端架构](DESIGN.md)
- [Bot 持久连接与重启恢复方案](docs/persistent-connections-design.md)
- [持久连接使用与远端服务部署](docs/persistent-connections-operations.md)

JSON 协议按一行一条消息解析，粘贴时不要带 Markdown 围栏、空行或中间的真实换行。

## 数据与连接生命周期

Bot 配置及两个后端各自的最近会话 ID 保存在 SQLite 数据库 `~/Library/Application Support/RemoteCodex/bots.sqlite`。首次打开新版时，自动从同目录的 `servers.json` 事务迁移，保留 Bot ID、顺序和最近会话；原 JSON 不修改，作为迁移前备份。迁移成功后只读写数据库，即使删空 Bot 也不会重新导入旧数据。迁移失败时显示错误并回滚，可修复原 JSON 后重试。数据库文件权限为 0600，不保存私钥内容、密码或模型凭据。实际对话上下文仍保存在远端，本地同时保存已见消息、工具记录、输入草稿、最近选中 Bot 及退出前的连接状态。正常退出会提交缓存，重启后恢复页面，并限并发重连此前在线的 Bot；旧任务未确认时显示“结果待确认”，不会自动重发。流式缓存最多有约 150ms 的未提交窗口，崩溃可能丢失该尾批。

每个 Bot 可选直接连接或远端常驻模式。直接模式通过 SSH stdio 启动后端，断线后任务不保证继续；常驻模式需要显式部署远端 Supervisor，Mac 暂离/退出只关闭订阅，后端继续运行并记录事件。两个模式都不自动重发未确认任务；切换 Bot 都不关闭旧连接。部署、升级与边界见上述使用指南。

单条输入限 256 KB，单条协议消息限 16 MB；界面截断超长输出，远端记录不因显示截断而被删除。

## 代码结构

```text
Sources/
  RemoteCodex/              SwiftUI 工作台与应用生命周期（构建产品为 Bots）
  RemoteCodexCore/
    ServerProfile.swift     后端类型、旧配置兼容与 SSH 启动参数
    Transport.swift         子进程及双向管道
    RPCClient.swift         JSON-RPC 信封、请求匹配、控制请求超时
    DshACPClient.swift      ACP 握手、会话、长 prompt、取消和关闭
    SessionStore.swift      Codex 流程与 DSH 会话/审批的界面状态
    Timeline.swift          消息和工具条目的合并
    JSON.swift              JSON 值与逐行解析
Tests/RemoteCodexCoreTests/  独立检查程序及可选真实 DSH 检查
scripts/                    .app 元数据和 Codex 握手检查
```
