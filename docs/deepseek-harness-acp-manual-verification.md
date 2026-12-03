# 在终端手动验证远端 DSH ACP

不启动 macOS 客户端，直接在 Mac 终端中通过 SSH 启动远端 `dsh --profile acp`，手工验证协议握手、模型对话、远端工具、审批、取消和会话恢复。

DSH 使用标准 ACP 的 JSON-RPC 2.0 消息和能力协商，但不实现全部可选能力。本指南针对已核对的 `dsh 0.2.0-rc.1`；其他版本应先查看 initialize 响应中的能力，再进行对应步骤。[协议源码与支持范围](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L176-L194)

```text
Mac 终端：输入一行 JSON
        │ SSH stdin
        ▼
服务器：dsh --profile acp
        ├─ 使用远端 Harness 配置调用模型
        ├─ 使用远端工具操作文件和执行命令
        └─ 通过 SSH stdout 返回 JSON 响应和通知
```

remote-agent 已提供 DSH ACP 接入；本指南仍可独立于客户端运行。协议步骤以已核对的官方源码为依据；已完成的远端测试及限制见文末验收记录。

## 1. 准备服务器与路径

确认远端已安装 DSH，并且 ACP profile 已配置可用的模型服务及凭据。能启动 Web/Desktop profile 不代表 ACP profile 的模型配置也已可用。

先在 Mac 终端执行 `ssh anvildev` 登录远端、核对主机指纹，然后退出普通 SSH 登录。`anvildev` 沿用本次连接的 SSH 别名；用户名和端口由 `~/.ssh/config` 提供。其他机器需替换为自己的别名或地址。

以下采用用户提供的 DSH 路径，并沿用此前连接的主机和项目目录；其他环境请统一替换：

| 项目 | 本次连接配置 |
| --- | --- |
| SSH 主机别名 | `anvildev` |
| 远端 DSH 路径 | `/data/lyy/.nvm/versions/node/v24.21.0/bin/dsh` |
| 远端 Node.js 所在目录 | `/data/lyy/.nvm/versions/node/v24.21.0/bin` |
| 远端项目目录 | `/data/lyy/opensource` |

路径都属于服务器。此处 DSH 由 nvm 环境安装，PATH 必须包含同目录的 Node.js，不能使用 Mac 上的 Node.js 路径。

可先在 Mac 终端执行这一整行检查版本：

```sh
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes anvildev 'export PATH=/data/lyy/.nvm/versions/node/v24.21.0/bin:"$PATH" && /data/lyy/.nvm/versions/node/v24.21.0/bin/dsh --version'
```

此命令执行完会退出 SSH；它还没有启动 ACP。失败时先处理路径、Node.js 或认证问题。

## 2. 启动 ACP 后端

在 Mac 终端执行下面这一整行；连接其他环境时先替换上述配置：

```sh
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes anvildev 'export PATH=/data/lyy/.nvm/versions/node/v24.21.0/bin:"$PATH" && cd /data/lyy/opensource && exec /data/lyy/.nvm/versions/node/v24.21.0/bin/dsh --profile acp'
```

- `-T` 是大写，禁用伪终端。省略时当前远端命令模式通常也不分配伪终端，显式指定用于固定协议传输行为。
- `BatchMode=yes` 禁止交互式密码提示，使用已有密钥或 ssh-agent；省略时可能等待密码或密钥口令。
- `StrictHostKeyChecking=yes` 校验已信任的服务器指纹。首次登录应先核对，不要通过关闭校验绕过。
- 不要加 `-N`，否则 SSH 不执行远端启动命令。
- `export PATH=...` 使 nvm 安装的 DSH 启动脚本能找到 Node.js。

没有普通 shell 提示符是正常的，当前输入直接交给 DSH。后面的 JSON 都粘贴到这个终端，不是在另一个 shell 中执行。首次启动内置 ACP profile 可能初始化远端 profile 目录，模型配置仍需由操作者预先准备。[启动入口](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/bundle/acp-app/src/index.ts#L25-L47)、[profile 初始化说明](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/apps/cli/README.md#entry-modes)

**每次只粘贴一条完整 JSON，末尾只按一次回车。不要带三个反引号、空行或 JSON 中间的真实换行。终端自动折行显示不影响协议。**

## 3. 初始化与检查能力

发送：

```json
{"jsonrpc":"2.0","id":"1","method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}
```

等到包含 `"id":"1"` 和 `"result"` 的响应。核对 `result.protocolVersion` 和 `result.agentCapabilities`。

本机固定版本实测返回的关键字段是 `protocolVersion: 1`、`agentInfo.name: deepseek-harness-acp`，以及 `sessionCapabilities` 中的 `list`、`resume`、`close`。能力值可能是空对象 `{}`，表示支持，并非 false。`agentInfo.version` 实测为 `0.0.1`，不能代替 `dsh --version` 的包版本。

本版本 `authMethods` 为空，不需要在 ACP 握手中提交模型密钥。但握手成功只代表协议已连接，尚不能证明模型凭据有效。

**与 Codex 不同：此处不发送 `initialized` 通知。** DSH 的已注册方法和通知见 [index.ts](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L374-L391)。

## 4. 查看可恢复会话

若支持 `sessionCapabilities.list`，替换 cwd 后发送：

```json
{"jsonrpc":"2.0","id":"2","method":"session/list","params":{"cwd":"/data/lyy/opensource"}}
```

读取 `result.sessions`。没有会话时可以返回空数组；有下一页时，将返回的 `nextCursor` 原样放入下一次请求的 `params.cursor`，并换一个新的请求 ID。

此版本只列出持久化且非活动的可恢复根会话，当前已打开的会话可能不在其中；列表只提供 sessionId/cwd，不能期待 Codex 的 title、preview 或历史全文。[列表实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L292-L330)

## 5. 创建会话并保存 ID

发送：

```json
{"jsonrpc":"2.0","id":"3","method":"session/new","params":{"cwd":"/data/lyy/opensource","mcpServers":[]}}
```

等待成功响应，复制 `result.sessionId` 的完整值并保存到终端之外，后面统一用 `SESSION_ID` 表示。每次发送示例前都要替换该占位符；不要把请求 ID `"3"` 当成会话 ID。

返回还可能包含 `configOptions`，表示实际可选模型等配置。不要猜测模型选项值。本指南先沿用远端 ACP profile 的模型配置。

这里没有 Codex 的 `sandbox`、`approvalPolicy` 参数。下文仅要求模型进行只读操作，实际文件和命令权限由远端 DSH profile 控制，cwd 本身不是沙箱。[创建会话实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L196-L236)

## 6. 验证模型对话

替换 SESSION_ID 后发送：

```json
{"jsonrpc":"2.0","id":"4","method":"session/prompt","params":{"sessionId":"SESSION_ID","prompt":[{"type":"text","text":"请记住验证标记 ACP-CHECK-01，只回复已记住。"}]}}
```

这一步开始调用远端配置的模型服务。正常情况下，会收到一个或多个 `session/update` 通知，其中：

- `params.sessionId` 对应当前会话。
- `params.update.sessionUpdate` 为 `agent_message_chunk` 时，文本在 `params.update.content.text` 中。
- 同一条消息可能有多个内容块，需要按顺序读取。

DSH 发送的是已提交消息的内容块，**不是原始逐 token 输出**；暂时没有文字并不直接说明连接失败。[更新实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/updates.ts#L16-L45)

**本轮结束看原请求的响应，不等待 Codex 的 `turn/completed`。** 例如，下面是正常结束的响应结构，供识别，不要发送：

```json
{"jsonrpc":"2.0","id":"4","result":{"stopReason":"end_turn"}}
```

`session/prompt` 的响应会等到本轮任务结算才返回，可能超过 30 秒。期间仍可收到工具通知和权限请求；按第 8 节处理审批，不要因为还没返回 result 就重复发送同一任务。[prompt 实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L243-L338)

## 7. 验证工具在远端执行

等上一轮结束，再发送：

```json
{"jsonrpc":"2.0","id":"5","method":"session/prompt","params":{"sessionId":"SESSION_ID","prompt":[{"type":"text","text":"请执行 pwd、hostname 和 uname -s，报告结果，不要修改文件。"}]}}
```

观察 `session/update` 的更新类型：

| `params.update.sessionUpdate` | 检查内容 |
| --- | --- |
| `tool_call` | 工具名在 title 中，参数可能在 rawInput 中；记录 toolCallId。 |
| `tool_call_update` | 按 toolCallId 对应先前调用，检查 status 和 content 中的结果。 |
| `agent_message_chunk` | 模型对结果的解释。 |

检查实际工具参数和结果：pwd 应对应远端项目目录，可能是符号链接解析后的路径；hostname 应为远端机器名；Linux 服务器的 uname -s 应为 Linux。

模型口头回复不能代替工具记录。如果工具受策略限制未执行，应记录为未通过，不要仅凭模型自述认定验证成功。DSH 当前将工具表示为通用记录，不要求出现 Codex 的 commandExecution、stdout 增量或文件 diff。[工具更新实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/updates.ts#L53-L85)

## 8. 如果出现权限审批

工具执行可能触发 `session/request_permission` 请求。是否触发由远端策略决定，并非每条命令都会询问。

核对 params.sessionId、params.toolCall.toolCallId 和 params.options；必要时通过先前的 tool_call 查到工具参数。以下假设实际收到的请求 ID 是数字 123，且 options 中确实包含对应选项。

本次允许：

```json
{"jsonrpc":"2.0","id":123,"result":{"outcome":{"outcome":"selected","optionId":"allow-once"}}}
```

拒绝：

```json
{"jsonrpc":"2.0","id":123,"result":{"outcome":{"outcome":"selected","optionId":"reject-once"}}}
```

取消这次审批：

```json
{"jsonrpc":"2.0","id":123,"result":{"outcome":{"outcome":"cancelled"}}}
```

三种响应只选一种。必须使用服务器原审批请求 ID 和 options 中的实际 optionId：数字 ID 不加引号，字符串 ID 保留引号。不要拿自己的 prompt 请求 ID 代替审批 ID，也不要发送 Codex 的 accept/decline 格式。

回复后继续等待原 prompt 的结果；拒绝不一定意味着整轮任务立即取消，agent 可能返回拒绝原因或继续其他允许的操作。[审批实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/index.ts#L151-L173)

## 9. 验证多轮上下文

等第 7 节的任务结束后，使用同一个 SESSION_ID 发送：

```json
{"jsonrpc":"2.0","id":"6","method":"session/prompt","params":{"sessionId":"SESSION_ID","prompt":[{"type":"text","text":"我让你记住的验证标记是什么？"}]}}
```

应能根据上下文回答 `ACP-CHECK-01`，随后原请求返回 stopReason。不要在问题中直接附上正确答案，否则无法验证上下文。

## 10. 验证停止

可提交一个等待任务；如果远端允许，可用于观察取消：

```json
{"jsonrpc":"2.0","id":"7","method":"session/prompt","params":{"sessionId":"SESSION_ID","prompt":[{"type":"text","text":"请执行 sleep 20，等待它完成后回复，不要修改文件。"}]}}
```

任务仍在运行时发送：

```json
{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"SESSION_ID"}}
```

这是通知，**没有 id，也没有对应响应**。继续等待请求 `"7"` 的最终响应，正常取消时 stopReason 为 `cancelled`。如果任务先完成，可能返回 end_turn；需要重新提交一个新请求，再在运行期间取消。若工具没有获准执行，则本次不能证明运行中取消成功。

停止只需要 sessionId，不需要 Codex 的 turnId。请求正在执行时可以发取消，但不能同时再给同一会话提交另一个 prompt。[取消及结算实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L334-L338)、[结算顺序](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L483-L521)

## 11. 关闭会话并检查持久化列表

在任务结束后，如果支持 close，发送：

```json
{"jsonrpc":"2.0","id":"8","method":"session/close","params":{"sessionId":"SESSION_ID"}}
```

等待成功响应。关闭会话会释放当前 Agent，并保留持久化会话记录，不是删除聊天。[关闭实现](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/src/session.ts#L428-L469)

如果支持 list，再发送：

```json
{"jsonrpc":"2.0","id":"9","method":"session/list","params":{"cwd":"/data/lyy/opensource"}}
```

检查返回列表中是否有保存的 SESSION_ID；存在分页时继续遍历。先 close 再 list，是因为本版本的列表会排除当前活动会话。

## 12. 重连并恢复上下文

第 11 节 close 成功后按 Ctrl+C 退出 SSH。重新执行第 2 节启动命令，重新完成第 3 节 initialize，再在支持 resume 时发送：

```json
{"jsonrpc":"2.0","id":"10","method":"session/resume","params":{"sessionId":"SESSION_ID","cwd":"/data/lyy/opensource","mcpServers":[]}}
```

cwd 必须对应原会话的 workspace。恢复成功后，返回配置选项，**不会回放旧的 session/update，也不会返回聊天全文**。不要发送不受本版本支持的 `session/load`。

接着发送：

```json
{"jsonrpc":"2.0","id":"11","method":"session/prompt","params":{"sessionId":"SESSION_ID","prompt":[{"type":"text","text":"我之前让你记住的验证标记是什么？"}]}}
```

能根据此前上下文回答 ACP-CHECK-01，说明上下文恢复正常；终端没有重现旧聊天内容属于当前接口的正常限制。[上游恢复测试](https://github.com/deepseek-ai/deepseek-harness/blob/4878cdabd87d4041bdaff61d04c966883b9fd07a/packages/acp/acp/tests/bridge.spec.ts#L166-L196)

测试结束后再次关闭会话，等待成功响应，再按 Ctrl+C 退出：

```json
{"jsonrpc":"2.0","id":"12","method":"session/close","params":{"sessionId":"SESSION_ID"}}
```

SSH 连接持续到主动退出、网络断开或远端进程结束。直接断开连接不保证任务继续或立即停止；需要可靠确认时先 cancel 等待结算，再 close。网络异常后不要自动重发断线前的 prompt，先恢复并核对状态。

## 常见问题

| 现象 | 检查和处理 |
| --- | --- |
| `command not found: dsh` | 非交互 SSH 的 PATH 与登录终端不同；使用远端绝对路径。 |
| `/usr/bin/env: node: No such file or directory` | PATH 中缺少启动脚本需要的 Node.js；补上对应安装目录。 |
| 未知主机、密钥认证失败 | 先用普通 ssh 核对主机指纹和密钥，不通过关闭安全检查绕过。 |
| JSON 解析报错 | 整条 JSON 必须在一行，保留 jsonrpc 字段，去掉 Markdown 围栏、空行和实际换行。 |
| 收到 error 而非 result | 该请求失败；按 error.code/message 排查，不视为成功。 |
| 握手成功，但 prompt 报认证或模型错误 | ACP 连接与模型服务认证是两件事，检查远端 ACP profile 的模型配置和凭据。 |
| `workspace-write` 无可用沙箱后端 | 远端无法以所请求的沙箱模式运行工具。模型如申请 danger-full-access，应核对具体命令再选择单次允许或拒绝；此授权不表示沙箱已修复。长期使用需检查远端 bubblewrap/Landlock 等后端。 |
| 没有立即出现逐字回复 | 本版本按已提交消息更新；检查是否等待模型、工具或权限审批。不要重复提交。 |
| cancel 后没有新响应 | cancel 是通知；应观察原 prompt 请求是否以 cancelled 等原因结算。 |
| `a prompt is already in flight for this session` | 等待已有 prompt 结算，或先取消，不能并发提交。 |
| 列表里没有当前会话 | 本版只列出非活动可恢复会话；先 close，再分页检查。 |
| `session is already active` | 不要对已活动会话再次 resume；同连接复用已有 sessionId，或确认原连接关闭并完成清理后再恢复。 |
| `session cwd does not match` | 使用该会话原先的工作目录，不将会话恢复到另一个项目。 |
| `session/load` 返回 Method not found | 当前 DSH 不支持该方法，按 capabilities 使用 session/resume。 |
| stopReason 为 end_turn，但工具失败 | end_turn 表示本轮结束，不代表所有工具都成功；检查工具 status/content。 |

## 验收记录

| 检查项 | 通过标准 |
| --- | --- |
| SSH 和协议 | initialize 返回成功及可识别能力，不把终端输入回显当响应。 |
| 模型对话 | prompt 收到 agent_message_chunk 和最终 stopReason。 |
| 远端执行 | 工具记录中出现真实远端目录、主机名和系统信息。 |
| 多轮对话 | 同一 sessionId 能回答此前标记。 |
| 权限处理 | 如策略触发审批，按原请求 ID 返回实际选项后任务继续或正确拒绝；未触发则记未覆盖。 |
| 停止 | 运行期间发送取消，原 prompt 正确结算；未覆盖则单独记录。 |
| 持久化恢复 | close 后可列出；新连接 resume 后能回答此前标记。 |

### 2026-12-03 远端手动验证结果

证据来自用户在 Mac 终端执行并提供的 ACP 原始消息。本记录未重新运行任务；远端 CLI 版本未随这段日志提供，不能直接认定与源码分析基线版本相同。

| 检查项 | 实际结果 | 证据 |
| --- | --- | --- |
| SSH / ACP 双向消息 | 通过 | 同一 session 收到工具更新、数字 ID 的审批请求，并成功回传响应。 |
| 模型回复 | 通过 | 收到 `agent_message_chunk`，报告实际命令结果。 |
| 远端命令执行 | 通过，使用本次授权的无沙箱模式 | 对应 toolCallId 的 `tool_call_update.status` 为 `completed`，返回下表中的真实输出。 |
| 单次允许审批 | 通过 | 审批请求 ID 为数字 `0`，选择 `allow-once` 后原工具完成。 |
| 本轮结算 | 通过 | 原 prompt 请求 `"5"` 返回 `stopReason: end_turn`。 |
| workspace-write 沙箱 | 不可用 | 首次工具返回没有可用 sandbox backend，拒绝以无隔离方式直接运行。 |
| 审批拒绝 / 多轮上下文 / 取消 / 关闭后恢复 | 未覆盖 | 当前提供的日志未包含这些测试的完整结果。 |

实际执行的命令：

```sh
pwd; hostname; uname -s
```

| 查询 | 输出 |
| --- | --- |
| pwd | `/data/lyy/opensource` |
| hostname | `pcl-dev` |
| uname -s | `Linux` |

本次审批响应为以下消息。它仅用于记录已发生的交互，不能向其他待审批请求盲目重发；每次都应使用当前请求的原始 ID 并核对工具内容。

```json
{"jsonrpc":"2.0","id":0,"result":{"outcome":{"outcome":"selected","optionId":"allow-once"}}}
```

实际时序为：workspace-write 执行失败 → agent 申请 danger-full-access → 客户端单次允许 → 工具完成 → agent 回复 → 原 prompt 结束。这验证了模型、远端工具、审批及任务结算链路，但不能作为沙箱正常工作的证据。没有修改远端沙箱设置或默认策略。

此前本机独立握手检查还覆盖临时 DSH_HOME 下的 initialize、空会话列表，以及 session/load 返回 -32601。该次手工测试未覆盖多轮、拒绝、取消和恢复。后续 remote-agent 客户端验证见下节。

### 2026-12-03 remote-agent 客户端验证

实际使用新版 SwiftUI 工作台创建 DSH 连接，保留已有 Codex 配置；通过服务器上的 DeepSeek-V4.1-Flash 收到 REMOTE_AGENT_UI_OK 回复，确认任务结算和运行中停止按钮可用。随后启动一个仅要求文本回复的任务并点击停止，界面收到后端结算并显示“已停止”。

优雅断开后重连同一 sessionId，界面提示不回放历史消息；再次询问首次英文标记，模型正确返回 REMOTE_AGENT_UI_OK，证明恢复的是原有上下文。此次客户端验证没有自动批准权限或执行工具。权限/工具的真实运行证据仍为上一节的用户手工记录；客户端的审批映射和工具合并另有自动检查覆盖。

详细能力边界与客户端设计见 [DSH ACP 接入设计](deepseek-harness-acp-design.md)。Codex 的独立验证步骤见 [Codex 手动验证指南](manual-verification.md)，两者的 JSON 和生命周期不能混用。
