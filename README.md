# BotDone

**You Set Goals. We Get Things Done.**

An Organized Team of Autonomous Agents.

- Define your agents.
- Organize their work.
- Let them collaborate.
- Get things done.

仓库：[historyliao/botdone](https://github.com/historyliao/botdone)。BotDone 面向固定 Agent 团队的项目协作；当前版本由用户确认工作分派与验收。macOS 构建产物为 `dist/botdone.app`，运行路径与现有数据目录见下文。

原生 macOS 多 Agent 团队工作台。固定成员使用 **Codex** 或 **DeepSeek Harness（DSH ACP）**，在远端项目目录中协作执行任务。

## 工作台与项目

- **工作台**：待审批、待验收工作项、进行中的项目、成员忙闲与最近动态。
- **项目**：任务目标、验收条件、工作目录、一名 manager 和若干 worker；提供概览、工作项、成员与独立对话。
- **成员**：长期存在的 Bot，配置固定角色（manager / worker）、专业职责、Agent 引擎和 SSH 环境，可加入多个项目。
- **设置**：存储路径、运行边界和远端服务部署说明。

同一成员在不同项目使用独立会话、目录和历史，个人对话也独立保留。项目成员配置是加入时的快照，修改团队成员不会暗中切换项目运行环境。第一版每个成员一次执行一项任务，同一项目共享目录串行执行，尚未自动分配 Git worktree。

## 使用

1. 在远端安装 Codex 或 DSH，完成模型配置；botdoned 将在首次连接时按[部署说明](docs/persistent-connections-operations.md)自动安装、启动。Mac 终端先 SSH 登录并核对主机指纹，确保密钥认证可用。
2. 运行 `make run` 或双击 `dist/botdone.app`，在“成员”页添加 manager 和 worker，设置专业职责及执行配置。⌘N 添加成员。
3. 新建项目，填写名称、目标、验收条件与远端绝对工作目录，选择 manager 和同 SSH 环境的 worker。创建后也可在项目“成员”页添加已有 worker。
4. 项目“概览”中点击“与负责人讨论计划”，连接成员后对话。Enter 发送、Shift+Enter 换行，⌘Enter 不发送。
5. 根据确认的计划创建工作项，指定 worker 和验收要求，点击“分派执行”。执行结束进入待验收；检查输出后填写证据，通过或退回。
6. 全部工作项通过后可完成项目；空闲时可归档或重新打开。项目和历史保留，成员身份不删除。

manager 提供项目规划和验收建议；第一版分派及验收由用户明确操作，不自动把自然语言计划当成系统派单。失败/中断显示结果待确认，不自动重发任务。后台审批在工作台和项目成员状态中提示，进入对应对话处理。个人对话可刷新/切换后端历史会话；项目固定使用成员的项目会话。

已有 Bot 升级后保留 ID、连接配置与个人会话，默认角色为 worker；断开后可编辑为 manager。数据库结构为 v6，升级前保留备份；所有旧成员统一改为常驻连接，保留原身份、配置与最近会话。角色不改变远端沙箱和审批权限。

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

需要 macOS 14+、Swift 6、Command Line Tools 和 Go 1.23+。Swift 客户端无第三方包依赖；botdoned 使用 gorilla/websocket 和纯 Go SQLite。所有构建与检查通过 make：

```sh
make check
make test-long
make smoke
```

- `make app`：Release 构建、打包并 ad-hoc 签名，输出 `dist/botdone.app`。
- `make test`：核心检查，包含原 Codex 回归、旧配置迁移、ACP 信封、审批、取消、消息合并和恢复边界。无需 XCTest 或完整 Xcode。
- `make test-long`：保持 ACP prompt 超过 30 秒，验证不会被管理请求超时误杀，约需 31 秒。
- `make smoke`：临时 CODEX_HOME 中的真实本机 Codex 握手及列表检查，不调用模型。
- `make check`：Swift 核心检查、botdoned 集成测试、Go race 检查与 Release .app 构建。
- `make test-daemon-integration`：真实 WSS/常驻任务与自动安装流程检查，不调用模型。
- `make test-daemon`：Go 并发 race 检查。
- `make install-daemon`：Linux 开发环境使用同一自动安装器部署本机构建。普通成员连接无需手动安装。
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

项目与成员版通过 44 项核心检查、5 项 Supervisor 集成测试及 Release 构建；窗口控制服务不可用，本轮未进行原生界面实测。

## 手动验证与设计

- [Codex 终端手动验证](docs/manual-verification.md)
- [DSH ACP 终端手动测试](docs/deepseek-harness-acp-manual-verification.md)
- [DSH ACP 协议设计及源码依据](docs/deepseek-harness-acp-design.md)
- [项目、成员与工作台设计](docs/projects-members-design.md)
- [当前客户端架构](DESIGN.md)
- [Bot 持久连接与重启恢复方案](docs/persistent-connections-design.md)
- [持久连接使用与远端服务部署](docs/persistent-connections-operations.md)
- [botdoned 自动部署设计](docs/botdoned-deployment-design.md)

JSON 协议按一行一条消息解析，粘贴时不要带 Markdown 围栏、空行或中间的真实换行。

## 数据与连接生命周期

Bot 配置及两个后端各自的最近会话 ID 保存在 SQLite 数据库 `~/Library/Application Support/RemoteCodex/bots.sqlite`。首次打开新版时，自动从同目录的 `servers.json` 事务迁移，保留 Bot ID、顺序和最近会话；原 JSON 不修改，作为迁移前备份。迁移成功后只读写数据库，即使删空 Bot 也不会重新导入旧数据。迁移失败时显示错误并回滚，可修复原 JSON 后重试。数据库文件权限为 0600，不保存私钥内容、密码或模型凭据。实际对话上下文仍保存在远端，本地同时保存已见消息、工具记录、输入草稿、最近选中 Bot 及退出前的连接状态。正常退出会提交缓存，重启后恢复页面，并限并发重连此前在线的 Bot；旧任务未确认时显示“结果待确认”，不会自动重发。流式缓存最多有约 150ms 的未提交窗口，崩溃可能丢失该尾批。

所有成员由 `~/.botdone/botdoned` 管理，首次连接自动通过 SSH 检查并部署；程序只保留最新版，不使用 releases/current。数据经 WSS（可直连或通过 SSH 隧道），独立 proxy 已删除。Mac 暂离/退出只关闭订阅，botdoned 持有后端继续运行并记录事件。重连不自动重发未确认任务，升级遇忙时延后。

单条输入限 256 KB，单条协议消息限 16 MB；界面截断超长输出，远端记录不因显示截断而被删除。

## 代码结构

```text
Sources/
  RemoteCodex/              SwiftUI 工作台与应用生命周期（构建产品为 botdone）
  RemoteCodexCore/
    ServerProfile.swift     成员身份、后端类型、兼容与 SSH 参数
    Project.swift           项目、成员关系、工作项和活动模型
    TeamStore.swift         团队、项目运行作用域及分派/验收
    ProfileStorage.swift    SQLite 配置、项目与消息缓存
    Transport.swift         子进程及双向管道
    RPCClient.swift         JSON-RPC 信封、请求匹配、控制请求超时
    DshACPClient.swift      ACP 握手、会话、长 prompt、取消和关闭
    SessionStore.swift      Codex 流程与 DSH 会话/审批的界面状态
    Timeline.swift          消息和工具条目的合并
    JSON.swift              JSON 值与逐行解析
Tests/RemoteCodexCoreTests/  独立检查程序及可选真实 DSH 检查
scripts/                    .app 元数据和 Codex 握手检查
```
