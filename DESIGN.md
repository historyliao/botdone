# 当前架构：Web / Server / 执行节点

0.7 起采用 React + TypeScript 前端、Go 业务 Server 和 Electron macOS 壳。业务规则、持久化、SSH 部署、会话协议、调度与审批在 Server；Electron 只管理窗口并连接独立 Server，不包含或管理服务进程，Web 页面不直接连接 botdoned。当前接口、数据归属、迁移和构建方案见 [前后端设计](docs/server-web-electron-design.md) 与 [README](README.md)。

以下保留旧 Swift 实现的设计记录，涉及 SwiftUI、SessionStore、旧库 v6 的部分为迁移参考，不再描述默认产品运行路径。

---

# BotDone：macOS 项目与 Agent 团队工作台

## 目标与界面

使用原生 SwiftUI，通过系统 SSH 操作远端 Codex / DSH。TeamWorkspace 提供工作台、项目、成员、设置；Bot 是固定团队成员，有 manager / worker 角色与专业职责。Project 绑定目标、验收条件、远端目录和参与者。详细产品设计与实施范围见 [项目与成员设计](docs/projects-members-design.md)。

TeamStore 持有团队个人 BotsStore 及每个项目的 BotsStore；各作用域下仍由 SessionStore 独立管理执行。成员加入项目时生成独立运行身份和配置快照，不复用个人会话。项目参与者须同 SSH 环境，发送前校验跨项目成员忙闲和共享目录串行约束。工作项经用户分派，后端完成后待验收，不自动宣称验收通过。失败或重启后未确认任务不自动重发。

项目和个人对话复用工具记录、停止、审批、缓存及常驻恢复；切换页面不关闭后台运行实例。退出应用经 TeamStore 汇总全部作用域，统一暂离。

## 架构

```text
SwiftUI 团队工作台
        │
TeamStore：项目、固定成员、工作项、分派/验收
        │
每作用域 BotsStore：Bot 配置、选中项、运行实例集合
        │
每 Bot SessionStore：活动会话、任务、审批及连接代际
        ├─ 原 Codex 会话与事件流程
        └─ DshACPClient：ACP 会话和任务语义
                     │
RPCClient：逐行 JSON、双向请求、按后端选择 JSON-RPC 2.0 信封
                     │
DaemonTransport：包装 bots/* 管理协议
                     │
DaemonWebSocketTransport：WSS 直连或 SSH 端口转发
                     │
Go botdoned：独立常驻、进程管理、事件日志、审批
                     ├─ SSH 管理：自动安装、升级、健康检查、空闲重启
                     ├─ codex app-server --listen stdio://
                     └─ dsh --profile acp
```

文件、shell 和模型调用都由远端后端负责。客户端不提供 Mac 文件或终端代理，不安装远端后端，也不修改其模型凭据。

## 配置兼容与身份

项目品牌为 BotDone，GitHub 仓库为 `historyliao/botdone`。品牌定位为“An Organized Team of Autonomous Agents.”，主张“You Set Goals. We Get Things Done.”。macOS 应用名、窗口标题和可执行文件统一为 botdone，构建输出为 `dist/botdone.app`。为继续识别已有安装与连接，保留原 bundle identifier 和 Application Support/RemoteCodex 配置目录。

ServerProfile 增加 backend、dshPath、dshProfile 和 lastDshSessionID。旧配置缺少新字段时，显式解码为 Codex，保留 codexPath 和 lastThreadID。后端、SSH 身份、工作目录、profile 或可执行路径变化时清理最近会话引用，避免恢复到不同配置空间。

可执行路径为绝对路径时，将其父目录加入远端 PATH，以支持 nvm 的 env node 启动脚本。主机、用户名、端口、profile 和路径均校验，远端命令参数使用 POSIX 单引号转义。

存储使用系统 libsqlite3，`bots` 表按字段保存配置并以 position 保留顺序。数据库路径为 Application Support/RemoteCodex/bots.sqlite，沿用原目录。`PRAGMA user_version = 6` 标记当前结构；建表、JSON 迁移及版本标记在同一事务内完成。配置以 upsert 和按 ID 删除事务更新，保留关联缓存；runtime_cache 保存每个 Bot 的会话视图、草稿、在线及结果待确认快照，app_state 保存选中项。v1/v2/v3/v4/v5 升级前分别写入对应版本的 .vN-backup。后台串行执行器批量写缓存，退出前刷新，重启限并发恢复原在线 Bot。失败不会留下部分删除或插入。JSON 保留不再更新，不作为数据库初始化完成后的回退数据源；未知新版本数据库拒绝写入。v4 metadata 保存角色、职责与项目作用域，project_records 保存项目、成员绑定、工作项和活动；加入项目时运行配置及项目记录同事务保存。

## Codex 生命周期

每次连接执行 initialize → initialized。通过 thread/start、thread/list、thread/resume 和历史分页管理会话；turn/start 返回任务 ID 后依靠 item/turn 通知更新状态，turn/interrupt 请求停止。

保留 on-request 审批及 workspace-write 沙箱设置。历史条目与实时事件按 ID 合并；分页时缓冲实时通知，防止旧快照覆盖新消息。完成事件早于请求响应时，不会把已完成任务重新标为运行中。

## DSH ACP 生命周期

握手使用 JSON-RPC 2.0 和 ACP v1，不发送 Codex initialized。按 capabilities 决定是否调用 session/list、session/resume 和 session/close；客户端声明不支持本地 fs/terminal。

session/prompt 是长请求，直到本轮结算才返回 stopReason。SessionStore 在后台任务中等待它，running 与管理操作 busy 分离，运行中仍可审批或停止。控制请求保留有限超时，prompt 不沿用 30 秒超时。

session/update 展示已提交的消息内容块及通用工具记录，不宣称逐 token、专用终端或文件 diff 能力。多个内容块顺序累积，tool_call_update 缺失字段保留原工具参数。

权限请求保留原始请求 ID，只提供后端实际给出的单次允许/拒绝选项。每个审批另有本地唯一上下文标识，防止连接或任务更换后复用数字 ID 的旧弹窗误授权。申请 danger-full-access 时展示工具参数，不自动扩大权限。

session/cancel 是通知，停止后等待原 prompt 结算；同时以 cancelled 回应未决权限请求，避免工具卡在审批等待中。正常会话切换先关闭旧会话，再创建/恢复目标；关闭不删除持久化记录。

DSH resume 只恢复上下文，不回放历史。客户端给出明确提示，同连接缓存已见会话视图，跨连接不读取 DSH 私有文件来补全文。

## 故障、关闭与副作用

所有异步回调检查连接代际；断线使待处理 RPC 失败并清理任务与审批。用户输入在 DSH 本地提交后显示，断线不自动重发。未知后端请求返回错误，不在 Mac 上执行远端工具。

所有成员通过 DaemonTransport / DaemonWebSocketTransport 连接 botdoned。BotdonedDeployment 通过 SSH 自动准备服务，应用包提供独立 Linux 程序；暂离和应用退出仅关闭 WSS 与本客户端 SSH 隧道，绝不发送取消或 session/close；只有显式停止任务、停止 Bot 或切换同 Bot 的会话才执行相应后端操作。旧 JSON 的 persistent 字段被忽略，SQLite v5 将兼容列 persistent 统一置 1，不改成员 ID、项目绑定或最近会话。服务未安装时自动部署，用户服务环境不可用时明确失败，不回退到直接执行后端。v6 将旧脚本路径固定迁移到 ~/.botdone/botdoned，新增 daemon_url 支持私网 WSS 地址。

## 调用链核对

- ProfileStorage.load → SQLite 初始化/旧 JSON 事务迁移 → SessionStore 初始化：保持旧 Bot 身份与顺序，新后端 ID 分开保存。
- connect → SSH 启动 → RPCClient → 后端握手：ACP 所有消息增加 jsonrpc 字段，Codex 保持原信封。
- send → DSH prompt 后台任务 → session/update / stopReason：不把整个执行期标为 busy，避免停止按钮失效。
- serverRequest → PromptView → answer：按原请求 ID 回传；本地上下文不匹配的旧审批不发送。
- stop → session/cancel → 未决审批取消 → 原 prompt 结算：只结束当前会话的任务。
- disconnectGracefully → session/close → ProcessTransport.close：先由后端释放会话，异常路径仍由连接代际隔离迟到结果。

## 验证

构建与检查均通过 make。现有 Codex 回归之外，检查旧配置迁移、ACP JSON-RPC 信封、数值审批 ID、内容块与部分工具更新、取消、能力降级、关闭恢复及迟到消息。另有超过 30 秒的长请求检查和可显式运行的真实 DSH 对话检查。

2026-12-03 已在实际 SwiftUI 窗口验证 DSH 对话、停止、断开和重连后上下文恢复，保留原 Codex 连接。具体命令与功能边界见 README 及 docs 下的两份手动指南。

## 持久连接与常驻执行

多 Bot 独立连接、SQLite 恢复及远端常驻执行的分阶段设计见 [Bot 持久连接与重启恢复方案](docs/persistent-connections-design.md)。三个阶段已实现；使用与 Linux 用户服务部署见 [操作指南](docs/persistent-connections-operations.md)。

DaemonTransport 将后端 RPC 包装为 bots 管理请求。独立 Go botdoned 持有后端 stdio，SQLite 记录事件和请求结果；WSS 固定校验通过 SSH 获取的服务证书，并使用内存中的访问 token 认证。SSH 负责部署、运维和必要的端口转发，不再有独立 proxy。客户端重连附着原 run_id，按已持久化游标补事件；审批请求映射到本次运行的上下文并校验控制租约。退出只关闭订阅，停止 Bot 才结束后端。后端调用与本地事务不能原子提交，提交确认不明时不自动重试。配置修订号阻止旧运行实例的迟到快照覆盖新配置缓存。

自动部署、单版本目录与升级保护详见 [botdoned 部署设计](docs/botdoned-deployment-design.md)。
