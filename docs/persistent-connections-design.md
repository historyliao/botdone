# Bot 持久连接与重启恢复方案

状态：三个阶段已实现，使用与部署见 [操作指南](persistent-connections-operations.md)。本文件保留实施前设计依据；实际本地存储采用每 Bot 会话视图快照，未拆分为下文列出的全部逻辑表。现状依据为 main 的 `7db2682`；下文类型、表和管理方法属于设计描述，实际接口以代码和操作指南为准，不代表 Codex 或 ACP 自身提供了 bots 管理协议。

本文保留分阶段实施时的历史设计。当前产品已删除直接模式，现已演进为 SSH 自动部署、WSS 数据通道与独立 Go botdoned，原 Python Supervisor/proxy 已删除；以[当前操作指南](persistent-connections-operations.md)为准。

## 1. 目标与交付边界

“持久连接”分为三个层次，分别验收：

| 层次 | 用户得到的行为 | 实现位置 |
| --- | --- | --- |
| 多 Bot 保持在线 | 切换页面不关闭旧连接，多个 Bot 可同时执行各自任务 | Mac 每 Bot 独立运行实例 |
| 应用重启恢复 | Bot、已见消息、选中项保留，重连原会话 | Mac SQLite 与恢复流程 |
| 离开客户端仍执行 | Mac 退出、睡眠或断网后，远端任务继续，回来可追踪结果 | 远端常驻 Supervisor 与事件日志 |

当前切换 Bot 即断开的需求，先实现第一层即可；第三层是后续可选能力，需要额外部署远端服务。建议按上述顺序交付。前两层不承诺断网期间任务继续；第三层也不承诺服务器重启后从中断指令继续执行。SSH 连接本身不能跨应用退出或网络中断保存，持久的是 Bot 身份、后端运行实例和可恢复状态。

## 2. 当前实现及限制

| 代码事实 | 影响 | 依据 |
| --- | --- | --- |
| SessionStore 只有一组 rpc、dsh、任务和消息状态 | 多个 Bot 配置共用一个运行槽位 | [SessionStore.swift](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/SessionStore.swift#L20-L38) |
| switchConnection 先 disconnectGracefully，再 select、connect | 切回旧 Bot 必须重连；运行中不允许切换 | [切换逻辑](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/SessionStore.swift#L100-L115) |
| disconnect 关闭 RPC 并清空任务、审批和会话视图缓存 | 不能靠缓存连接对象完成恢复 | [断开逻辑](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/SessionStore.swift#L186-L204) |
| SSH 直接 exec codex app-server 或 dsh | 后端 stdio 与该 SSH 通道绑定 | [SSH 参数](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/ServerProfile.swift#L86-L98) |
| ProcessTransport.close 终止本地 SSH 子进程 | 当前关闭流程不具备 detach 语义 | [Transport.swift](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/Transport.swift#L108-L119) |
| 退出程序只关闭一个 SessionStore | 多运行实例改造后需调整全部退出路径 | [应用退出](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodex/RemoteCodexApp.swift#L5-L24) |
| SQLite 只存 Bot 配置及最近会话 ID | 未保存消息、选中项、任务快照或事件游标 | [ProfileStorage.swift](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/ProfileStorage.swift#L7-L14)、[建表和迁移](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/ProfileStorage.swift#L66-L95) |
| DSH 的恢复、列表、关闭按能力协商；恢复提示不回放历史 | 需要本地已见消息缓存；不能假设任意 ACP 后端都支持恢复 | [DshACPClient.swift](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/DshACPClient.swift#L29-L72)、[会话安装](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/SessionStore.swift#L542-L550) |

当前 DSH 正常断开会尝试取消任务、等待结算并关闭会话，见 [disconnectGracefully](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/SessionStore.swift#L620-L643)。远端常驻模式不能复用这条路径来实现“退出但继续运行”。

## 3. Mac 多 Bot 运行架构

```text
BotsStore：Bot 配置、排序、selectedBotID、运行实例集合
    |
    +-- BotRuntime[botA]：连接、会话、任务、消息、审批、重连计时器
    |       +-- CodexBackend / DSHBackend
    |               +-- RPCClient -> ProcessTransport -> SSH
    |
    +-- BotRuntime[botB]：独立的同类状态
    |
    +-- BotRepository / HistoryRepository -> 本地 bots.sqlite

SwiftUI
    +-- 侧栏订阅所有 Runtime 的摘要
    +-- 对话区订阅选中 Runtime
    +-- Bot 创建/编辑表单独立于任何运行实例
```

- `BotsStore` 强持有 `[BotID: BotRuntime]`。视图销毁或切换不能释放运行实例。连接、未决请求、任务、消息、审批、错误及连接代际都归属于具体 Runtime。
- `BotRuntime` 初期仍用 MainActor 管理界面状态；数据库读写放到串行存储执行器，避免多 Bot 写入和锁等待阻塞界面。连接生命周期串行化只锁本 Bot。
- `BotBackend` 适配现有 Codex/DSH 语义，提供启动、恢复、发送、停止、关闭及能力摘要。保留协议差异，不把 DSH 的长 prompt 当成 Codex turn/start 的短请求。
- 新建 Bot 只保存配置，不抢占当前视图。点击已在线 Bot 仅修改 selectedBotID；点击未启动 Bot 立即展示其页面，并调用该 Runtime 的幂等 ensureConnected。同一个 Bot 的重复点击合并为一次连接操作。
- 每个 Bot 首期限制一个活动任务；不同 Bot 可以并发。同一服务器上的两个 Bot 也必须有独立身份和会话。同一工作目录并发修改文件仍可能冲突，连接隔离不提供文件锁或工作区隔离。
- 在线 Bot 默认不因空闲而断开。编辑 SSH、引擎或工作目录需先停止并关闭目标实例；删除也只能在该实例完成关闭后执行，不能顺带关闭其他 Bot。

### 3.1 状态与操作

连接状态与任务状态分开，避免“网络断了，所以任务已停止”的错误推断。

| 状态维度 | 值 |
| --- | --- |
| 连接 | 未启动、连接中、在线、重连中、离线、连接失败 |
| 任务 | 空闲、提交中、执行中、待审批、停止中、完成、失败、结果待确认 |

断网时连接变为重连中；尚未确认结束的任务变为结果待确认。只有后端终态或有效状态查询才能确认任务完成或停止。

| 操作 | 副作用范围 |
| --- | --- |
| 切换 Bot | 只切换选中项；未启动的目标可启动，不触碰原实例 |
| 停止任务 | 只对目标 Bot 当前任务发取消并等待确认 |
| 断开（直接连接模式） | 提示影响，按该后端流程关闭目标连接；不保证任务继续 |
| 暂离（远端常驻模式） | 关闭客户端订阅，不取消远端任务、不关闭后端会话 |
| 停止 Bot | 显式取消任务、关闭会话、结束该 Bot 的后端进程 |
| 删除 Bot | 先停止目标实例，成功后删除本地配置；不删除远端项目或历史 |

### 3.2 界面与审批

侧栏每个 Bot 显示在线/执行状态、未读结果和待审批数量。后台任务继续接收事件，视图切换时不重新加载全部远端历史。

审批只在对应 Bot 的页面处理，后台请求显示徽标和全局待办入口，不自动抢占正在编辑的表单。审批归属键至少包含 `(botID, connectionEpoch, sessionID, promptContextID)`，保留原始 JSON-RPC ID；旧弹窗、旧连接或其他 Bot 的审批不得写入新通道。切换 Bot 不视为允许或拒绝。

## 4. SQLite 扩展与应用重启恢复

继续使用 `~/Library/Application Support/RemoteCodex/bots.sqlite`，旧 JSON 迁移保持不变。以下是下一版逻辑表结构，具体 SQL 在实现阶段确定：

| 表 | 主键与主要内容 |
| --- | --- |
| bots（已有） | bot_id 沿用当前 id；增加连接模式、自动恢复开关、配置修订号 |
| app_state | 上次 selectedBotID、界面偏好 |
| bot_sessions | `(bot_id, session_id)`；引擎、标题、模型、最近访问时间 |
| timeline_entries | `(bot_id, session_id, entry_id)`；角色、内容、工具状态、显示顺序、来源 |
| task_snapshots | `(bot_id, task_id)`；会话、最后已知状态、请求标识、更新时间 |
| sync_cursors | `(bot_id, run_id)`；远端事件已提交序号，仅常驻模式使用 |

现有 `ProfileStorage.replace` 会先 `DELETE FROM bots` 再插入全量配置，见 [ProfileStorage.swift](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/ProfileStorage.swift#L105-L123)。增加关联表前必须改成按 Bot 增改删；不能直接加级联删除，否则保存最近会话也会删除全部历史。最近会话更新、修改 Bot、删除 Bot 应拆成独立方法，由同一个数据库写入执行器串行处理。

消息按稳定 entry_id 更新，流式增量短周期批量落盘，任务完成、断开和退出前提交尾批；异常崩溃可能损失尚未提交的直接连接模式增量。远端事件写入、界面投影更新和游标推进在同一事务提交，重连可补齐未提交事件。缓存仅用于展示，不拼回 prompt，也不代替远端模型上下文。默认保留所有已接收记录，清理历史需显式操作。

schema 通过 user_version 顺序迁移；升级前备份数据库，迁移失败回滚，遇到更高版本拒绝写入。现有 Bot ID、最近会话和排序不得变化。数据库、备份及日志限制为当前用户访问；不保存密钥内容和模型凭据。

### 4.1 启动与恢复顺序

```text
读取配置和缓存
    -> 恢复选中 Bot，立即显示已保存记录
    -> 原在线状态标记为“待恢复”，未确认任务标记为“结果待确认”
    -> 对启用自动恢复且退出前在线的 Bot，限并发建立连接
    -> 直接模式：握手 -> 查询能力 -> 恢复最近会话
       常驻模式：附着原 run -> 核对快照 -> 从游标补事件 -> 订阅实时事件
    -> 根据后端实际回复修正任务状态
```

自动恢复默认只处理先前在线的 Bot，首次升级未设置开关的旧 Bot 按需连接。恢复失败显示错误并保留原会话 ID、缓存和重试入口；不静默新建会话。DSH 不支持 resume 时显示“无法自动恢复，可新建会话”，由用户决定。

直接连接模式恢复的是持久会话上下文，不能证明原任务仍在运行，也不能恢复旧 RPC 请求。后端无法查询时保持结果待确认。不得自动重发上次 prompt、工具命令或审批答案。

### 4.2 正常退出、崩溃、睡眠

| 场景 | 直接连接模式 | 远端常驻模式 |
| --- | --- | --- |
| 关闭窗口但未退出应用 | 保持 Runtime，由菜单重新打开 | 同左 |
| 正常退出 | 汇总全部运行任务，提示后按各后端流程关闭；任务不保证继续 | 刷新本地缓存并 detach，远端继续；“停止全部”是另一个显式操作 |
| 强制退出/崩溃 | 可能中断任务，下次恢复原会话并确认结果 | Supervisor 独立存活，回来补事件 |
| Mac 睡眠/断网 | SSH 可能失效，唤醒后重连；不保证原任务继续 | 任务继续；离线审批等待或按超时策略拒绝 |
| 服务器或 Supervisor 重启 | 不保证原任务继续 | 新 run_id；恢复会话与日志，旧未决任务标记待确认，不自动重跑 |

## 5. 远端常驻运行方案

仅有 SSH keepalive、ControlMaster、nohup 或 tmux 不能提供本方案所需的协议事件补发、任务确认和审批路由。第三阶段增加一个由远端用户服务管理器托管的 `bots-supervisor`，先支持 Linux 用户级服务；其他系统另做适配。

```text
Mac bots
    |
    | SSH stdio：连接远端 bots-supervisor proxy
    v
proxy（随 SSH 结束）
    |
    | 当前远端账号的 Unix Socket
    v
bots-supervisor（独立于 SSH 存活）
    +-- Bot A Runner -> codex app-server stdio
    +-- Bot B Runner -> dsh --profile acp
    +-- 远端 SQLite：运行实例、任务映射、事件日志、审批状态
```

Supervisor 持续持有后端 stdin/stdout 并解析协议；客户端断开后仍读取输出、等待 prompt 结算。proxy 只转发客户端到 Supervisor 的管理协议，不直接持有任务。Supervisor 不退出、不关闭后端，才能在 Mac 离线时维持任务。

拟定 socket 路径为 `$XDG_RUNTIME_DIR/bots/control.sock`，无该目录时使用 `~/.local/state/bots/run/control.sock`；状态库放在 `~/.local/state/bots/supervisor.sqlite`。目录 0700、socket 和数据库 0600，并校验对端 UID。只使用现有 SSH 认证，不开放额外 TCP 端口。Supervisor 采用进程锁单实例，启动前检查遗留 socket，禁止覆盖仍在服务的实例。远端安装与服务启用需独立显式操作，不在连接 Bot 时偷偷安装或开启系统服务。

### 5.1 管理协议与后端协议分层

客户端与 Supervisor 的管理协议是 bots 自定义协议；Runner 到 DSH 仍使用标准 ACP，Runner 到 Codex 仍使用 app-server 协议。双方先协商管理协议版本和能力，不把自定义管理方法发给 DSH。

拟议管理能力包括 ensureBot、attach、getSnapshot、subscribe、submitTask、cancelTask、answerPermission、detach、stopBot。其语义约束如下：

- 同一 `(clientInstallationID, botID, profileRevision)` 至多对应一个有效运行实例。Bot 修改引擎或路径前先停止旧实例；不能在旧任务中途替换配置。
- 每次后端进程启动分配新 run_id。事件携带 bot_id、run_id、单调递增 seq、session_id 和可用的 task_id；事件去重键为 `(bot_id, run_id, seq)`。
- attach 返回实例快照、有效审批和快照对应的事件序号，随后连续补发并订阅事件，避免快照与实时订阅间丢消息。游标过旧返回明确的日志缺口及可用快照，不伪装为完整回放。
- 客户端在本地事务提交后确认游标。远端日志首期不自动淘汰未同步事件；磁盘不足时拒绝新任务并显示存储故障，活动任务结果不可确认时如实标记。后续清理策略需单独设计。
- 同一运行实例只允许一个客户端持有任务提交和审批的写租约；第二客户端默认只读。租约绑定连接并带 fencing token，新连接接管后旧连接的写请求一律拒绝。
- submitTask 带稳定 request_id。Supervisor 先记录接受状态，再调用后端；重复 request_id 返回已知任务记录，不能再次执行。发送确认丢失时，客户端先查询该 request_id，不生成新 ID 自动补发。
- 本地事务与后端调用不能原子提交。Supervisor 在“已记录接受”到“后端是否已收到”之间崩溃时，任务标为提交结果待确认；不能声称 exactly-once，也不能自动重放。没有后端幂等支持时，由用户核对副作用后决定是否重试。
- 断开 SSH 只执行 detach；cancelTask、stopBot 分别负责停止任务和结束后端。stopBot 必须确认取消/关闭结果，失败保留实例和错误，强制终止需显式选择。

### 5.2 离线审批与后端兼容

Supervisor 保存后端仍在等待的请求及原始请求 ID，向客户端暴露独立审批 context_id。没有客户端时不自动放行；默认等待至配置的审批期限，到期按对应后端的拒绝/取消语义回复，并记录结果。恢复连接时重新核对有效请求，只展示仍可响应的审批，旧答案不得自动回放。

Codex 与 DSH 分别实现审批、取消、恢复和关闭适配。DSH 的 session/prompt 保持长请求；Supervisor 不能因为客户端断开或管理超时而替它返回成功。Supervisor 或后端重启后旧 RPC 审批失效，持久记录只能作历史，不能直接答到新进程。服务器重启不提供 shell 命令或模型调用的断点续跑保证。

## 6. 重连与故障处理

每个 Bot 独立指数退避，建议 1、2、4、8 秒递增至 30 秒并加抖动；同一 Bot 只能有一个连接尝试。用户主动断开后停止重连，显式重新连接才能恢复。全局限制连接建立并发，默认 3 个，避免启动时大量 SSH。

认证失败、主机指纹变化、程序不存在、协议不兼容暂停自动重试并提示处理；普通网络错误继续退避。保留当前 StrictHostKeyChecking 和 SSH 密钥行为。已有 keepalive 只能帮助发现断线，不能保证进程存活，见 [SSH 参数](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/ServerProfile.swift#L86-L98)。

所有异步回调捕获 bot_id 与连接 epoch，只更新其拥有的 Runtime；迟到事件不得写入新连接。断线不清空已保存消息。单个 Bot 故障不能取消其他 Bot、关闭全局数据库或阻塞侧栏切换。

## 7. 改造调用链与副作用核对

| 入口 | 拟议改动 | 必须验证的后续路径 |
| --- | --- | --- |
| 侧栏点击 -> switchConnection | 改为 selectBot + 目标 ensureConnected | 原 Bot 不再关闭，原通知/审批必须仍投递原实例；新建连接不得共享 rpc |
| send / stop / answer | 显式交给发起操作时的 Runtime | await 期间切换页面不改变命令目标；不能执行完后清空新 Bot 的输入草稿 |
| 断线回调 -> disconnect | 改为目标实例的断线处理 | 保留任务不确定性及消息，仅使该连接旧回调失效 |
| saveProfile / rememberThread | 改为单行配置及会话更新 | 不再全表删除，不能级联清空消息；并发实例不会覆盖彼此最近会话 |
| 创建/编辑/删除 | 按 Bot ID 修改配置及目标 Runtime | 后台实例使用固定 profileRevision；关闭失败不删除身份或继续创建新实例 |
| PromptView -> answer | 按 Bot 和审批上下文定位 | 页面切换、数字请求 ID 重用、租约接管后旧回答都不能写错通道 |
| 退出应用 -> disconnectGracefully | 遍历所有 Runtime，按模式 close 或 detach | 全部缓存落盘；常驻模式不误调用 session/close；直接模式不遗漏后台任务 |
| schema 升级 | 增量迁移与配置写入重构一起交付 | 失败回滚并保留 v1 Bot；已初始化数据库不再导入 JSON |

当前入口对应 [ContentView](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodex/ContentView.swift#L78-L119)、[审批响应](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodexCore/SessionStore.swift#L508-L530) 和 [应用退出](https://github.com/historyliao/botdone/blob/7db2682/Sources/RemoteCodex/RemoteCodexApp.swift#L5-L24)。这是实现前必须重新核对的调用链，不应只删除切换中的 disconnect 调用。

## 8. 实施顺序与验收

1. **多 Bot 独立在线**：拆分 BotsStore/BotRuntime，调整观察对象、草稿、审批和退出；保持现有后端协议与 SQLite v1 兼容。A 执行时切到 B，A 的 SSH、任务与输出不受影响；A 断线不影响 B；重复点击不重复启动进程。
2. **本地恢复**：重构按 Bot 写入，增量升级数据库，持久化已见消息和最后状态。退出重开保留选中项、会话和记录；DSH 不支持 resume、缓存尾批丢失、任务结果不确定时有明确提示；不重发 prompt。
3. **远端常驻**：提供 Supervisor、proxy、部署与升级说明，增加 detach、事件日志、游标和请求去重。断开 Mac 网络、退出/重开应用后能附着原 run，补齐结果；待审批不自动批准。

实现时通过 make 执行编译和适当检查，重点覆盖：两个 Bot 同时运行与相同 session/request ID 隔离；切换期间 send/stop 的目标归属及草稿保留；所有后台审批与退出分支；SQLite v1 升级及失败回滚；网络抖动与主动断开的重连差异；事件重复/乱序/游标缺口；提交成功但响应丢失；Supervisor 在后端调用前后崩溃；旧租约与旧审批拒绝；日志磁盘耗尽；旧版客户端和 Supervisor 的版本不兼容。

实施结果：Mac 使用 BotsStore + 每 Bot SessionStore，SQLite v3 保存配置及恢复快照；远端 bots_supervisor.py 提供常驻、事件补发和审批路由。测试使用本地假后端，Linux 用户服务需显式部署。初始方案中的独立消息/任务表合并为 runtime_cache 快照，远端事件仍单独记录。
