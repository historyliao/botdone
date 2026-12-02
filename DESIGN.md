# Remote Codex：macOS 客户端设计

## 目标与第一版范围

提供个人使用的原生 macOS 客户端，通过 SSH 连接远端 Codex，指定服务器工作目录后进行多轮对话、查看命令输出和文件变更、处理审批，并恢复持久化会话。

第一版使用 SSH + app-server stdio。远端需预先安装 Codex，并完成模型服务配置/登录。客户端不复制 ChatGPT 的登录信息，不安装远端软件，不修改远端 Codex 配置。连接复用系统 SSH 配置、密钥和 ssh-agent；暂不支持交互式密码或 MFA 登录。新主机需先在终端确认指纹。

## 架构

```text
macOS SwiftUI 界面
  ├─ 服务器配置与会话列表
  ├─ 流式聊天、命令输出与 diff
  └─ 审批与补充信息表单
           │
SessionStore：连接、会话、任务状态
           │
RPCClient：请求匹配、通知及服务端请求
           │
SSHTransport：/usr/bin/ssh 子进程
           │ SSH 加密的 stdin/stdout（逐行 JSON）
           ▼
远端 codex app-server --listen stdio://
  ├─ 远端文件与 shell
  ├─ 远端持久化会话
  └─ 远端配置的模型服务
```

使用 SwiftUI、Foundation Process、Swift Concurrency；macOS 14+。不引入第三方运行时。Makefile 通过 Swift Package Manager 构建并打包 .app，适合本机运行，不以 App Store 沙箱发布为目标。

## 连接与配置

配置包括名称、SSH 主机别名或地址、可选用户名/端口/密钥路径、远端 Codex 路径、远端工作目录。可选字段留空时遵从 ~/.ssh/config。路径可以包含空格，远端命令参数采用 POSIX 单引号转义；Codex 路径为绝对路径或 PATH 中命令名，目录必须是绝对路径。使用 -T 禁用伪终端，BatchMode 禁用交互密码提示，StrictHostKeyChecking=yes 保留主机认证。设置连接超时及 keepalive。

建立 SSH 时先验证工作目录、切换目录，再 exec app-server。stdout 只允许协议数据，stderr 独立用于诊断。启动错误、未知主机、认证失败、Codex 缺失或目录错误应在界面中显示。服务器配置只保存在本机 Application Support；私钥和模型凭据不由本程序存储。

## 协议生命周期

1. initialize 请求成功后发送 initialized 通知；每条连接仅执行一次。
2. thread/list 读取远端历史；thread/start 创建新会话，thread/resume 恢复已有会话。
3. turn/start 发送文本输入；item/agentMessage/delta 累积流式回复。
4. item/started、item/completed、item/commandExecution/outputDelta 和 turn/diff/updated 更新执行记录。
5. 处理命令/文件审批和 item/tool/requestUserInput。未知服务端请求返回 JSON-RPC 错误，不能静默挂起；未支持的权限请求默认不授予。
6. turn/interrupt 停止当前任务；等待 turn/completed 更新最终状态。

所有协议数据必须检查类型，兼容未知通知和可选字段。历史消息与实时消息按 item ID 合并，最终 item 内容覆盖流式中间状态。会话列表必须分页，并限制在当前工作目录；历史会话的模型/provider 沿用服务器数据，不强行覆盖。

新会话明确使用 on-request 审批和 workspace-write 沙箱；工作目录并不是隔离边界，实际限制由远端 Codex 沙箱执行。已有会话恢复时也明确应用本客户端的执行策略，避免继承历史的无审批/完全访问设置。审批弹窗只提供本次允许或拒绝；收到受限 availableDecisions 时遵从服务器枚举。

## 状态与断线

连接状态：未连接 → 连接中 → 已连接 → 断开/失败。任务状态：空闲 → 准备中 → 执行中/等待输入 → 完成/失败/中断。请求设置超时，断线时使全部等待请求失败并清理审批。连接代际标识隔离旧连接的迟到回调。执行中禁止切换服务器、工作目录和会话。

第一版不保证断线或退出程序后任务继续。断开连接不等同于可靠取消；需要停止时先点击停止，等待后端确认。重连后重新握手、读取历史并恢复同一 thread ID；绝不自动重发 turn/start，避免重复副作用。远端会话是历史记录的事实来源，本机仅保存配置和最近会话 ID。

## 界面

左侧为服务器配置、历史会话与新建按钮；右侧顶部显示远端地址、工作目录、连接状态。主体为对话和可展开的执行记录，底部为输入框、发送和停止按钮。设置表单提供连接参数和认证提示。审批、补充信息以独立面板显示。

## 后续：常驻模式

需要断开客户端后继续运行任务时，另行实现 app-server proxy → Unix Socket → 常驻 app-server。当前官方文档说明 Unix Socket 上为 WebSocket（HTTP Upgrade + 帧），不能将 proxy 当作逐行 JSON。实现前须针对目标版本核对 daemon/proxy 的实际行为，并实现专用传输适配、守护进程发现和恢复。第一版不依赖该路径。

## 验证与交付

所有构建与检查通过 make。协议与 SSH 参数构造采用可重复测试，覆盖字节分片、UTF-8、请求/通知/审批分发、超时与断线、参数注入、恢复及重复事件。通过不调用模型的真实本机 Codex 握手检查兼容性；远端端到端连接和模型回复需有用户提供的可访问服务器后再验证。

交付源码、设计文档、使用说明和本地 .app。当前目录没有 Git/远端配置，因此以本地 main 为初始基线，并在同级 remote-codex-ssh-chat worktree 的 feat/client-ssh-chat 分支开发；验证后将成果同步到本目录。

## 依据

- 官方协议：https://developers.openai.com/codex/app-server/
- 2026-12-02 本机 codex-cli 0.173.0：app-server --help；后续实现以生成的 JSON Schema 检查字段。
- 文档描述的是本项目设计；未声称已经验证任意远端服务器或常驻模式。

## 实现调用链与副作用核对

- 界面的发送按钮调用 SessionStore.send，经 RPCClient.request 写入 SSH；只有 turn/start 返回任务 ID 后才清空输入框。超时关闭连接并禁止自动重发，避免重复执行远端命令。
- 新建和恢复入口都经过 threadParameters 设置审批/沙箱；turn/start 不覆盖历史会话的模型/provider。恢复失败不会创建替代会话重放输入。
- 历史安装只将后端标记 active 的会话视为运行中；旧记录里的 inProgress 不会单独锁住界面。分页时按时间顺序装载，并缓冲实时通知，防止旧快照覆盖后续输出或完成事件。
- 通知按连接代际和 threadId 过滤；断线使全部待处理请求失败并清空审批，旧连接回调不能改变新连接状态。任务完成先于请求响应时，completedTurns 防止已完成任务被重新标记运行中。
- 审批从后端请求到界面再回传原 request ID；响应只处理当前队列中的请求。未知请求返回错误，额外权限和不支持的 MCP 表单回传拒绝，不执行本地工具或自动扩大权限。
- ProcessTransport 的 stdout/stderr 独立读取；退出回调等待两条管道排空。客户端只终止自己创建的 SSH 子进程，不查杀已有 Codex 守护进程或其他会话。
