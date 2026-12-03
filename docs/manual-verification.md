# 在终端手动验证远端 Codex

不启动 macOS 客户端，直接在 Mac 终端中通过 SSH 启动远端 app-server，再手工发送 JSON，验证连接、对话、远端命令执行和会话恢复。

```text
Mac 终端输入 JSON
        │ SSH stdin
        ▼
远端 codex app-server --listen stdio://
        ├─ 调用远端配置的模型服务
        ├─ 执行远端命令
        └─ SSH stdout 回传响应和流式事件
```

## 1. 启动远端后端

先确保能在 Mac 终端执行 `ssh my-dev`，使用密钥登录并核对主机指纹。`my-dev` 对应 README 中的 SSH 配置示例。

下面以远端 Codex 位于 `/opt/node/bin/codex`、项目位于 `/home/developer/project` 为例。请替换主机别名、Codex 路径、PATH 中的安装目录和工作目录，再复制整行执行：

```sh
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes my-dev 'export PATH=/opt/node/bin:"$PATH" && cd /home/developer/project && exec /opt/node/bin/codex app-server --listen stdio://'
```

如果使用 nvm，例如 Codex 位于 `/data/lyy/.nvm/versions/node/v24.21.0/bin/codex`，则 PATH 前缀也应改为 `/data/lyy/.nvm/versions/node/v24.21.0/bin`，以便 `/usr/bin/env node` 找到同目录的 Node.js。

- `-T` 为大写，禁止分配伪终端。省略后，在当前有远端命令的用法下 SSH 通常也不会自动分配伪终端；显式设置用于固定协议传输行为。
- `BatchMode=yes` 禁止交互式密码提示，使用已有密钥或 agent 认证。省略时，SSH 可能等待密码或密钥口令输入。
- `StrictHostKeyChecking=yes` 要求服务器指纹已被信任且匹配。首次连接应先在正常 SSH 登录时核对指纹，不要为通过测试而关闭校验。
- 不要添加 `-N`：它会禁止执行远端命令，因此无法启动这里的 app-server。

启动后没有普通 shell 提示符是正常的，当前输入直接交给 app-server。SSH 标准错误中可能出现登录提示或日志，它们不是协议响应。

## 2. 发送初始化请求

后面的 JSON 都粘贴到第 1 步保持打开的终端中，不是在另一个 shell 中执行。

**一行只发送一条完整 JSON，每条末尾只按一次回车。不要粘贴 Markdown 的三个反引号，也不要粘贴空行。终端因宽度不足而自动折行显示没关系，但 JSON 中间不能有真实换行。**

先发送这条简短的初始化消息：

```json
{"id":"1","method":"initialize","params":{"clientInfo":{"name":"test","version":"1"}}}
```

等待包含 `"id":"1"` 和 `"result"` 的响应；通常可以从 `result.userAgent` 等字段看到远端 Codex 版本和系统信息。若返回 `error`，先处理错误，再继续。

成功后发送：

```json
{"method":"initialized","params":{}}
```

这是通知，没有请求 ID，也没有对应的响应。每条新 SSH 连接都需要重新握手。

终端可能回显你输入的 JSON。输入回显不代表服务器处理成功，要看含 `result` 的响应或后续事件。

## 3. 创建会话

发送：

```json
{"id":"2","method":"thread/start","params":{"sandbox":"read-only","approvalPolicy":"on-request"}}
```

这里不传 `cwd`，沿用第 1 步 `cd` 设置的远端工作目录。手动验证使用 `read-only` 沙箱；macOS 客户端正常使用的是 `workspace-write`。

从响应的 `result.thread.id` 复制完整会话 ID。不要把请求 ID `"2"` 当成会话 ID。下文的 `THREAD_ID` 都需要替换为该值。

## 4. 验证模型回复与远端执行

发送前替换 `THREAD_ID`：

```json
{"id":"3","method":"turn/start","params":{"threadId":"THREAD_ID","input":[{"type":"text","text":"请执行 pwd、hostname 和 uname -s，报告结果，不要修改文件。"}]}}
```

这一步开始使用远端配置的模型服务。正常情况下会看到以下响应和事件，具体数量及交错顺序取决于实际执行过程：

| 响应或事件 | 含义 |
| --- | --- |
| 请求 `"3"` 的响应 | `result.turn.id` 为本轮任务 ID，记作 `TURN_ID` |
| `turn/started` | 任务开始 |
| `item/started` | 开始回复或执行工具 |
| `item/commandExecution/outputDelta` | 命令输出增量；也可能在最终 item 中返回完整输出 |
| `item/agentMessage/delta` | 回复文字增量 |
| `item/completed` | 单项回复或工具执行完成，包含最终内容 |
| `turn/completed` | 本轮任务结束，检查 `turn.status` 是否为 `completed` |

核对命令输出：`pwd` 应对应指定的远端项目目录，可能是解析符号链接后的路径；`hostname` 应为远端主机名；Linux 服务器的 `uname -s` 应为 `Linux`。模型文字回复本身不能代替实际工具执行记录，要同时检查 `commandExecution` item 的命令和输出。

这证明消息从 Mac 经 SSH 进入远端后端，命令在远端执行，结果沿同一连接返回；不表示模型本身部署在该服务器上。

## 5. 处理执行审批

如果收到带 `id` 的 `item/commandExecution/requestApproval` 请求，先核对 `params` 中的命令、目录和原因。是否需要审批取决于远端策略，并非每条命令都会触发。

假设收到的审批请求 ID 为数字 `123`，本次允许可以回复：

```json
{"id":123,"result":{"decision":"accept"}}
```

拒绝则回复：

```json
{"id":123,"result":{"decision":"decline"}}
```

两种响应只选一种发送。必须使用服务器发来的原请求 ID，且保持类型一致：数字 ID 不加引号，字符串 ID 保留引号。不要用自己前面发送的 `"3"` 代替审批请求 ID；若后端提供 `availableDecisions`，应使用其中支持的决定。

## 6. 验证多轮对话

等上一轮出现 `turn/completed` 后，使用同一个 `THREAD_ID` 发送：

```json
{"id":"4","method":"turn/start","params":{"threadId":"THREAD_ID","input":[{"type":"text","text":"我刚才让你执行了哪三个命令？"}]}}
```

如果能根据上轮上下文回答，说明同一会话的多轮对话正常。每次客户端请求使用新的请求 ID，保持会话 ID 不变。

## 7. 停止、退出和恢复

如果需要停止仍在运行的任务，替换 `THREAD_ID` 和本轮的 `TURN_ID` 后发送：

```json
{"id":"5","method":"turn/interrupt","params":{"threadId":"THREAD_ID","turnId":"TURN_ID"}}
```

请求成功响应只表示中断请求已被接受，继续等待 `turn/completed` 确认最终状态。正常对话结束后，可直接按 Ctrl+C 关闭 SSH。

连接持续到 SSH 退出、网络断开或远端进程结束。关闭连接不等于可靠取消任务，也不保证 stdio 后端的任务继续执行。

如需验证恢复：重新执行第 1 步，并重新完成第 2 步握手，然后用之前保存的 `THREAD_ID` 发送：

```json
{"id":"6","method":"thread/resume","params":{"threadId":"THREAD_ID","sandbox":"read-only","approvalPolicy":"on-request"}}
```

恢复成功后，用同一个会话 ID 继续发送 `turn/start`。不要自动重发断线前的任务；先确认历史状态，避免重复执行。

## 常见错误

| 错误 | 原因与处理 |
| --- | --- |
| `command not found: codex` | 非交互 SSH 的 PATH 找不到 Codex；改用实际绝对路径。 |
| `/usr/bin/env: node: No such file or directory` | 找到了 Codex 启动脚本，但找不到 Node.js；把对应 nvm/bin 目录加入 PATH。 |
| `EOF while parsing a string` | JSON 字符串被真实换行截断，例如 `Manual Test` 被拆成两行；重新发送完整的单行 JSON。 |
| `EOF while parsing a value at line 1 column 0` | 可能发送了空行；不要单独按回车或粘贴空白行。 |
| `expected value at line 1 column ...` | 输入不是完整 JSON，可能是上一条的残片、Markdown 围栏或其他字符；检查后重新发送。 |
| `Already initialized` | 这条连接已完成 initialize；不要再次发送 initialize。若尚未发送 initialized，发送该通知后继续。 |
| `Not initialized` | 尚未完成握手；先等待 initialize 成功，再发送 initialized 通知。 |

例如，下面是错误输入，字符串中间有真实换行，**不要复制发送**：

```text
"title":"Manual
  Test"
```

遇到解析错误时，服务端仍可能继续等待下一条消息。可以直接重新发送第 2 步的短初始化 JSON；若出现 `Already initialized`，按表中说明继续。需要从头排查时，关闭连接再重新握手。

## 与客户端代码的对应关系

- `Sources/RemoteCodexCore/ServerProfile.swift`：SSH 参数、PATH 和远端启动命令。
- `Sources/RemoteCodexCore/SessionStore.swift`：初始化、新建/恢复会话、发送任务和中断。
- `Sources/RemoteCodexCore/RPCClient.swift`：把 JSON 编码后追加换行，区分响应、通知和后端主动请求。

本机无模型调用的握手检查可运行 `make smoke`，但它连接的是本机 Codex，不代替上面的远端 SSH 手动验证。
