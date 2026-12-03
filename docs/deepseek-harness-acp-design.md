# DeepSeek Harness 远程 ACP 接入设计

状态：已实现第一版 DSH 接入。本文保留原始协议设计，实际落地范围见下段。本方案在现有 macOS 客户端中增加 DeepSeek Harness 后端，通过 SSH 连接远端 `dsh --profile acp`，复用远端 Harness 的模型配置、文件操作和工具执行能力。

remote-agent 已实现连接类型选择、独立 DshACPClient、ACP 长请求、通用工具、单次审批、停止、列表/恢复及优雅关闭。为缩小 Codex 回归范围，当前保留 SessionStore 中原有 Codex 流程，尚未抽取下文拟议的通用 AgentBackend 接口。配置实际字段为 backend、dshPath、dshProfile、lastDshSessionID；模型配置选项目前只用于显示当前模型和接收更新，尚未提供模型切换控件。后文拟实现内容中未在此列出的扩展不代表已交付。

终端操作步骤见 [DSH ACP 手动测试指南](deepseek-harness-acp-manual-verification.md)，可在客户端接入实现前独立验证。

## 1. 依据与验证边界

设计基于直接阅读以下开源仓库的固定版本源码：

| 项目 | 版本 | commit |
| --- | --- | --- |
| DeepSeek Harness | `dsh-v0.2.0-rc.1`，与本机安装版本对应 | `4878cdabd87d4041bdaff61d04c966883b9fd07a` |
| ACP TypeScript SDK | `v1.4.0` | `e6463f444093ed7c5f1cc937c3f32afb5853e906` |
| 本客户端 | 当前实现基线 | `e19d368` |

本文区分已确认的源码行为、本机协议实测和拟实现方案，不把 ACP 通用规范中的所有能力视为当前 DSH 已支持的能力。关键源码引用见文末，均指向固定 commit。

已在临时 `DSH_HOME` 中启动本机 DSH，验证 `initialize` 成功、`protocolVersion: 1`、`session/list` 返回空列表、`session/load` 返回 `-32601 Method not found`。这轮本机握手检查未发送 `session/new` 或 `session/prompt`。随后用户提供的远端 ACP 日志已验证模型回复、远端查询命令、单次允许审批及本轮结算；workspace-write 沙箱不可用，查询经用户单次批准后以 danger-full-access 执行。远端版本、多轮上下文、取消及恢复仍待补充记录，详见 [手动验收结果](deepseek-harness-acp-manual-verification.md#2026-12-03-远端手动验证结果)。本机初始化返回的 `agentInfo.version` 是 `0.0.1`，不能用它替代 CLI 的包版本。

## 2. 产品范围

在服务器配置中选择后端：

- **Codex**：沿用现有 `codex app-server --listen stdio://` 路径。
- **DeepSeek Harness**：使用新增的 DSH ACP 适配层。

DSH 第一阶段提供新建会话、文本多轮对话、已提交消息更新、通用工具记录、单次权限审批、停止、会话列表及上下文恢复。仍保持一个连接、一个前台活动任务的客户端交互模型，不引入多服务器同时运行。

DSH 当前 ACP 是自动化接口，不输出 DSH Web/Desktop 的完整交互展示数据；不能承诺与 Codex 的 token 流式回复、历史全文回放、文件 diff、计划卡片或交互式终端完全一致。[D1]、[D2]

## 3. 架构

```text
macOS SwiftUI 界面
        │
SessionStore：连接、会话、任务、审批的统一界面状态
        │
AgentBackend：后端能力与事件接口（拟新增）
        ├─ CodexBackend → Codex app-server 协议
        └─ DshACPBackend → DSH 的 ACP 协议
                     │
RPCClient：逐行 JSON、请求匹配、双向请求、可选 JSON-RPC 2.0 信封
                     │
ProcessTransport → /usr/bin/ssh -T
                     │ SSH stdin/stdout
                     ▼
远端 dsh --profile acp
        ├─ 远端 Harness profile / 模型服务配置
        ├─ 远端文件与工具执行
        └─ 远端持久化会话
```

`ProcessTransport` 已提供协议字节和诊断分离、即时管道读取与子进程生命周期管理，可复用其传输职责；不能把后端方法名判断继续堆进它。[C1] 协议与会话语义由两个 backend 分别处理，UI 消费统一事件和能力描述。

该 remote 模式采用 SSH stdio。`dsh web`、HTTP 转发、Desktop UI、常驻守护进程和断线继续运行不在本期范围。

## 4. 已确认的协议差异

| 维度 | 当前 Codex 客户端 | DSH ACP 固定版本 | 设计处理 |
| --- | --- | --- | --- |
| 启动 | `codex app-server --listen stdio://` | `dsh --profile acp` | 按 backend 构造固定参数，保留可执行文件绝对路径和 PATH 修正。[D3] |
| 消息封装 | 当前客户端不发送 `jsonrpc` 字段 | 标准 JSON-RPC 2.0，逐行 JSON | ACP 的请求、响应、通知和错误都发送 `"jsonrpc":"2.0"`。[A1]、[A2] |
| 握手 | `initialize` 成功后发送 `initialized` | `initialize` 返回协议版本与 capabilities | ACP 不照搬 Codex 的 `initialized` 通知；按已注册方法完成握手。[D4]、[D16] |
| 创建会话 | `thread/start` | `session/new` | 使用 `sessionId` 和远端绝对 `cwd`。[D5] |
| 列出会话 | `thread/list`，含 title/preview 等 | `session/list`，当前只投影 `sessionId`、`cwd`，有 `nextCursor` | 缺少标题时显示短 ID；不伪造摘要、创建时间或排序字段。[D6] |
| 历史恢复 | `thread/resume`，可取历史条目 | `session/resume` 恢复上下文，不回放旧消息；不支持 `session/load` | 明确区分“恢复上下文”和“显示历史全文”。[D7] |
| 提交任务 | `turn/start` 较快返回任务 ID，结束另有通知 | `session/prompt` 保持请求直到该轮结算，返回 `stopReason` | 使用长请求，不等待它返回后才允许停止。[D8] |
| 回复更新 | `item/agentMessage/delta` | `session/update` 中的 `agent_message_chunk` | DSH 按已提交 assistant message 的内容块生成更新，不承诺逐 token 显示。[D9] |
| 工具更新 | command/fileChange 等专用 item | `tool_call` / `tool_call_update`，当前 kind 为 `other` | 显示真实工具名、rawInput 和结果，不凭名字生成命令、diff 或终端记录。[D9] |
| 权限请求 | `item/*/requestApproval`，返回 decision | `session/request_permission`，返回 outcome 和 optionId | 使用独立的权限映射，保留原始请求 ID。[D10] |
| 停止 | `turn/interrupt` 请求 | `session/cancel` 通知，以 sessionId 定位 | 等待原 prompt 请求结算，不等待不存在的 cancel 响应。[D4]、[D8] |
| 模型配置 | 目前沿用远端配置 | new/resume 返回 `configOptions`，支持 `session/set_config_option` | 仅展示返回的选项，提交 opaque value，不硬编码模型/provider。[D11] |
| 会话关闭 | 当前主要关闭 SSH | `session/close` 释放该会话的 Agent，保留持久化记录 | 正常切换/断开优先显式关闭会话，再关闭 SSH。[D12] |

## 5. 连接配置与兼容迁移

保留现有服务器配置及 Codex 字段，拟新增：

| 字段 | 规则 |
| --- | --- |
| `backendKind` | `codex` 或 `dshACP`；旧配置缺字段时通过显式解码回退到 `codex`。 |
| `dshPath` | DSH 可执行文件路径；支持 PATH 命令名，但推荐绝对路径。 |
| `dshProfile` | 默认 `acp`；如支持自定义名称，该 profile 必须确实挂载 ACP 服务，握手验证后才视为连接成功。 |
| 最近会话标识 | 按服务器配置和 backend 分别保存，不能将 `lastThreadID` 直接交给 DSH。 |

SSH 的地址、端口、用户名、密钥、指纹校验和 keepalive 规则复用现有实现。[C2] backend、可执行路径、profile、远端工作目录或 SSH 身份变化时，清理对应活动句柄和最近会话引用，避免恢复到另一配置空间。

远端启动命令示意如下；路径均需替换为实际值：

```sh
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes my-dev 'export PATH=/opt/node/bin:"$PATH" && cd /opt/project && exec /opt/node/bin/dsh --profile acp'
```

实现时路径和 profile 都经过参数校验及 POSIX 单引号转义，不允许用户输入任意 shell 启动片段。执行文件为绝对路径时，把其所在目录加入 PATH，解决 nvm 启动脚本依赖同目录 Node.js 的问题。Mac 的 Node.js 路径不能直接用作远端路径。

远端需预先安装兼容 DSH 并配置好模型服务。DSH profile 首次使用会按随附模板初始化，连接不是纯粹的文件只读操作；客户端不自动安装 DSH、不注入 patch、不修改远端凭据。[D3] DSH 的 `authenticate` 在该版本中直接成功且 `authMethods` 为空，并不代表模型凭据已有效；SSH 负责登录认证，模型认证仍由远端 Harness 负责。[D4]

## 6. 握手与能力协商

ACP 初始化使用 `protocolVersion: 1`。客户端不提供 Mac 本地文件和终端代理，因此声明 fs 读写及 terminal 为 false，MCP 初始列表为空：

```json
{"jsonrpc":"2.0","id":"1","method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false},"clientInfo":{"name":"remote-codex","version":"0.1.0"}}}
```

检查响应版本和 `agentCapabilities.sessionCapabilities`，记录 agentInfo；握手成功不等于模型请求成功。`list`、`resume`、`close` 等能力分别决定控件是否可用，不能因为协议都叫 ACP 就默认存在。未知可选通知保留诊断并忽略；未知请求回传协议错误，不能静默挂起。

新建会话示例：

```json
{"jsonrpc":"2.0","id":"2","method":"session/new","params":{"cwd":"/opt/project","mcpServers":[]}}
```

返回 `sessionId` 和 `configOptions`。DSH 会验证 workspace 和 MCP 配置后发布 Agent；失败时显示错误，不创建替代会话重放用户输入。[D5]

## 7. 长请求、停止与审批

### 提交与完成

```json
{"jsonrpc":"2.0","id":"3","method":"session/prompt","params":{"sessionId":"SESSION_ID","prompt":[{"type":"text","text":"请报告当前工作目录，不要修改文件。"}]}}
```

`session/prompt` 同时承担执行与结算语义，不能复用“收到任务 ID 就结束提交阶段”的 Codex 假设。[D8] 拟引入本地 PromptHandle，包含连接代际、sessionId、本地任务 UUID 和 JSON-RPC 请求 ID；本地任务 UUID 不冒充后端 turnId。

客户端排入发送队列后建立本地用户消息，状态为“已提交，等待后端”，保留原始文本用于核对；这不是服务器已接受的确认。协议响应前发生断线时标记“结果未确认”，不自动重发。DSH 当前只投影 assistant/tool 事件，不能等待并不存在的用户消息回显来展示输入。[D9]、[D13]

控制请求继续使用有限超时；prompt 使用独立的长请求策略，不沿用当前 RPCClient 的 30 秒后断开连接逻辑。[C3] 不以一段时间没有消息推断失败，因为已提交消息产生前可能长期没有更新。通过 SSH keepalive 发现连接故障；用户可以随时请求取消。显式配置的任务总时限到达时，先进入取消流程，取消无法确认时显示结果未知，而非直接重发。

本轮完成以原 prompt 响应为准：

```json
{"jsonrpc":"2.0","id":"3","result":{"stopReason":"end_turn"}}
```

`cancelled` 表示该轮以取消结算；`max_tokens` 等原因需要分别展示。协议错误显示任务失败。`end_turn` 只表示本轮结束，工具可能有失败结果，不能把它显示为“所有操作成功”。[D14]

### 停止

```json
{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"SESSION_ID"}}
```

通知发送后显示“正在停止”，继续接收更新，等待原 prompt 响应。重复点击不产生重复取消；未确认结束前禁止新任务和会话切换。用户停止只针对当前 session，不能通过杀掉共用服务或其他会话实现。[D8]

### 权限审批

DSH 当前提供 `allow_once` 和 `reject_once` 两种选择，权限请求可能只带 toolCallId；界面通过之前的 tool_call 记录补充工具参数。[D10]

假设收到的请求 ID 是数字 10，且 options 中存在 `allow-once`，本次允许的响应为：

```json
{"jsonrpc":"2.0","id":10,"result":{"outcome":{"outcome":"selected","optionId":"allow-once"}}}
```

拒绝时选择实际返回的拒绝选项，例如 `reject-once`；取消该审批使用协议定义的 cancelled outcome：

```json
{"jsonrpc":"2.0","id":10,"result":{"outcome":{"outcome":"cancelled"}}}
```

实现时按 options 动态渲染，不把 Codex 的 `accept/decline` 写入 ACP 响应。维护请求 ID 的数值/字符串类型、sessionId、连接代际及本地任务归属；任务完成、取消或断开后移除陈旧审批，旧弹窗不能给新任务授权。不提供后端未给出的永久允许选项。

## 8. 消息和工具展示

DSH 通过已提交的 `assistant/message` 和 tool 事件生成 `session/update`，不是原始模型 token delta。[D9]、[D13] 客户端应：

- 处理 `params.sessionId` 和 `params.update.sessionUpdate`，不能沿用 Codex 的 `threadId/item` 过滤。
- 按消息 ID、内容类型和收到的顺序累积内容块；同一个 messageId 的多块文本不能相互覆盖。没有 ID 时按本地任务生成稳定展示 ID。
- 将 `agent_thought_chunk` 与普通回复分开；第一阶段可沿用现有不展示 reasoning 的策略，不混入最终答案。
- `tool_call` 创建记录，`tool_call_update` 只更新其提供的字段；用 toolCallId 合并，缺失字段不抹掉已知标题和参数。
- 将工具结果作为通用内容展示；当前桥接层不输出专用命令 stdout 流、文件 diff 或终端视图，因此不增加额外 SSH 命令来伪造这些记录。
- 根据 `config_option_update` 更新可选配置；根据 `usage_update` 显示有事实依据的上下文用量，缺失时不显示估算值。

后端名称、输入框提示、回复署名和权限说明改为按 backend 展示。DSH 界面应说明“更新已提交消息”；不能继续固定显示“Codex”或“workspace-write 沙箱”。DSH 的实际文件/命令限制由远端 profile 决定，ACP 初始化能力和 workspace 路径都不等于操作系统沙箱。

## 9. 列表、恢复与历史显示

```json
{"jsonrpc":"2.0","id":"4","method":"session/list","params":{"cwd":"/opt/project"}}
```

DSH 列表按源码中的创建时间及 ID 排序，只返回持久化且可恢复的根会话，排除当前已经活动的会话，不是 Codex 的按更新时间排序。[D6] 客户端把当前活动会话保留在单独的本地行中，按 sessionId 去重，分页只传回真实 `nextCursor`。

同连接重复选择当前活动会话时复用句柄，不再次 resume。切换会话时，确认当前无任务和审批，先 `session/close` 释放旧句柄，再创建或恢复目标；关闭并不删除持久化历史。[D15]、[D12] 若关闭或后续恢复失败，保留诊断及已知会话 ID，让用户重试，不自动创建新会话。`already active` 不得通过 fork、删除或替换 ID 绕过。

```json
{"jsonrpc":"2.0","id":"5","method":"session/resume","params":{"sessionId":"SESSION_ID","cwd":"/opt/project","mcpServers":[]}}
```

恢复返回配置选项，不重放旧的 `session/update`。上游测试明确验证：恢复后没有历史更新回放，但下一次模型请求拥有此前上下文。[D7] 因此第一阶段：

- 同一客户端连接期间可缓存已经观察到的会话视图，避免切换回来时丢失已见消息。
- 跨连接恢复时显示“上下文已恢复；该后端不回放此前消息”，继续接收本次连接的新消息。
- 不把空白聊天区域解释为新会话；不调用不存在的 `session/load` 或 Codex 历史条目接口。
- 不读取 DSH 私有持久化文件来拼接全文。本地磁盘聊天缓存及正式历史读取接口如有需要，单独设计后再扩展。

## 10. 断开与退出

正常断开时停止接收新任务；有任务则先取消并等待结算，再调用 `session/close`，最后关闭 SSH。`session/close` 会取消相关活动、排空更新、处理子 Agent、刷新持久化并释放该会话，不删除记录。[D12]

连接异常终止时，DSH 代码也会尝试关闭它拥有的会话。[D16] 这不保证断网后的完成时间、最终持久化结果或任务继续运行；重连后先查列表并 resume，不能自动重放 prompt。客户端退出需要异步等待关闭流程及有界超时，不能直接把现有 SSH 两秒终止逻辑当成 DSH 正常关闭流程。[C1]

## 11. 修改入口与调用链影响

以下为拟实现改动，本轮未执行：

| 修改入口 | 已有 caller 和后续行为 | 必须同步处理 |
| --- | --- | --- |
| ServerProfile 解码、校验和启动命令 | ProfileStorage.load → SessionStore 初始化；connect → makeTransport → sshArguments | 旧配置缺字段仍可读取；每种 backend 的路径、参数及最近会话隔离。[C2] |
| RPCClient 信封和请求超时 | SessionStore.connect/new/send/stop；后端主动请求经 respond/reject 回传 | ACP 所有输出补 jsonrpc；Codex 保持原格式；支持长 prompt、数字服务端请求 ID及断线清理。[C3] |
| SessionStore.send / operation | operation 在 await 期间一直 busy=true；UI 停止按钮在 busy 时禁用 | 不能直接把 turn/start 换成 session/prompt，否则执行全程停止按钮不可用。将管理操作、任务运行、取消中的状态分离。[C4]、[C5] |
| SessionStore.stop / receive | 目前要求 turnID、threadId、turn/completed | ACP 使用 sessionId 和原 prompt 响应结算；任务完成/取消的竞态只能结算一次。[C4] |
| 列表及恢复 | fetchThreads → ThreadSummary；resume → installThread/历史分页 | 新增会话摘要映射，区分无历史回放；不要让 Codex 的 timeline.clear 和 hydrate 假设误导 DSH 状态。[C4]、[C6] |
| 审批及 Timeline | serverRequest → ServerPrompt → PromptView → answer；Timeline 依赖 Codex item 类型 | 独立保留 ACP options/outcome、通用工具类型和 backend 署名；避免误授权或丢消息。[C4]、[C6] |
| 连接和应用退出 | disconnect → rpc.close → ProcessTransport.close | 增加可等待的 backend 会话关闭；异常连接仍使用既有本地子进程回收，不查杀其他 DSH 会话。[C1]、[C4] |

拟采用小范围 backend 接口：握手、能力、会话列表、新建、恢复、提交、取消、关闭，以及统一事件回调。Codex 与 DSH 各自负责语义映射；不实现 ACP 全量 SDK，不在 UI 内直接拼协议 JSON。

## 12. 实施步骤与验收

1. **保持 Codex 行为，抽取 backend 边界。** 现有配置兼容、Codex 的初始化/任务/审批/恢复回归检查通过。
2. **接通 DSH 启动、握手和会话。** 验证 SSH 非交互 PATH、ACP 信封、capabilities、新建/列表/恢复及 unsupported capability 的控件降级。
3. **完成任务与交互。** 验证长 prompt、已提交消息、通用工具、权限审批、取消、配置选项及退出关闭流程。
4. **目标服务器验收。** 使用真实远端 profile 完成多轮对话、一次可核对的只读工具执行和一次可拒绝的审批；记录实际 DSH 版本和测试结果。

实现阶段所有构建通过 make。重点检查：

- ACP JSONL 分片、UTF-8、数值/字符串 ID、请求未结束时仍可接收后端请求并回复。
- prompt 超过 30 秒或长期无更新时不被默认 RPC 超时误杀；停止按钮仍可点击。
- session/cancel 为通知；prompt 响应、最后一个 update 和用户取消交错时只结算一次。
- 一个 messageId 的多个内容块、部分 tool_call_update、陈旧审批、旧连接迟到消息。
- 旧 Codex 配置迁移、backend/profile/身份切换、当前会话不在远端列表及重复游标。
- 上下文恢复但无全文回放、已有活动会话恢复失败、关闭保留持久化记录。
- 凭据错误、模型请求失败、未支持的客户端 fs/terminal 请求不会导致 Mac 执行远端工具。

当前验证包括本机握手检查、源码分析及用户提供的远端模型/工具/单次审批成功日志。手动链路通过不代表 macOS 客户端已实现 DSH 接入，也不代表沙箱、取消或会话恢复已通过验收。具体覆盖与未覆盖项见手动指南中的验收记录。

## 源码引用

以下为已阅读的官方源码，引用范围仅支持各自说明的结论；C1–C6 固定在改造前客户端基线，用于说明原有 caller 与副作用。当前实现见仓库中的 DshACPClient.swift 和 SessionStore.swift。

[D1]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/README.md#protocol-contract
[D2]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/README.md#known-limitations-and-deferred-work
[D3]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/bundle/acp-app/src/index.ts#L25-L47
[D4]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L176-L194
[D5]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L196-L236
[D6]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L292-L330
[D7]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/tests/bridge.spec.ts#L166-L196
[D8]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L243-L338
[D9]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/updates.ts#L16-L102
[D10]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L151-L173
[D11]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/model-control.ts#L92-L132
[D12]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L428-L469
[D13]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L345-L389
[D14]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/codec.ts#L14-L35
[D15]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L239-L289
[D16]: https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L374-L436
[A1]: https://github.com/agentclientprotocol/typescript-sdk/blob/e6463f444093ed7c5f1cc937c3f32afb5853e906/src/jsonrpc.ts#L1099-L1152
[A2]: https://github.com/agentclientprotocol/typescript-sdk/blob/e6463f444093ed7c5f1cc937c3f32afb5853e906/src/stream.ts#L31-L60
[C1]: https://github.com/historyliao/remote-codex/blob/e19d368778426fdb1a57f71e10f9f89edc7ff5bb/Sources/RemoteCodexCore/Transport.swift#L15-L120
[C2]: https://github.com/historyliao/remote-codex/blob/e19d368778426fdb1a57f71e10f9f89edc7ff5bb/Sources/RemoteCodexCore/ServerProfile.swift#L3-L70
[C3]: https://github.com/historyliao/remote-codex/blob/e19d368778426fdb1a57f71e10f9f89edc7ff5bb/Sources/RemoteCodexCore/RPCClient.swift#L29-L94
[C4]: https://github.com/historyliao/remote-codex/blob/e19d368778426fdb1a57f71e10f9f89edc7ff5bb/Sources/RemoteCodexCore/SessionStore.swift#L148-L411
[C5]: https://github.com/historyliao/remote-codex/blob/e19d368778426fdb1a57f71e10f9f89edc7ff5bb/Sources/RemoteCodex/ContentView.swift#L217-L250
[C6]: https://github.com/historyliao/remote-codex/blob/e19d368778426fdb1a57f71e10f9f89edc7ff5bb/Sources/RemoteCodexCore/Timeline.swift#L17-L95

CLI profile 自动初始化的依据另见 [CLI README](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/apps/cli/README.md#entry-modes)。DSH 注册的完整方法及连接关闭行为见 [index.ts](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L374-L436)。
