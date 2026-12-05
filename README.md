# BotDone

**You Set Goals. We Get Things Done.**

An Organized Team of Autonomous Agents.

BotDone 是支持 Codex 和 DeepSeek Harness（DSH ACP）的项目与 Agent 团队工作台。Web 与 macOS 桌面端使用同一套 React 界面；Go Server 负责全部业务规则和持久化，远端 botdoned 负责常驻执行。

仓库：[historyliao/botdone](https://github.com/historyliao/botdone)。[前后端架构与迁移设计](docs/server-web-electron-design.md)。

```text
浏览器 / Electron
      +-- React Web UI
              +-- HTTP API / WebSocket
                       +-- BotDone Server + SQLite
                                +-- SSH 安装与管理
                                +-- WSS（直接连接远端机器）
                                         +-- botdoned
                                               +-- Codex app-server
                                               +-- DSH ACP
```

## 使用

1. 在 Server 所在机器配置 SSH 密钥、别名和 known_hosts；先手动 SSH 登录并核对主机指纹。远端 Linux 需具备用户 systemd、flock、sha256sum，并已安装和配置 Codex / DSH。
2. 先独立启动 Server，再双击 `dist/botdone.app`，填写 Server 来源地址（HTTPS 或回环 HTTP）。Electron 加载该服务提供的 Web 工作台，不包含、启动或关闭 Server。关闭窗口隐藏到后台，退出只关闭客户端。应用菜单“连接 Server…”可切换服务。
3. 添加长期成员，选择 manager / worker、专业职责和执行引擎。SSH 连接统一填写别名或 `user@host:port`（IPv6 带端口使用 `user@[IPv6]:port`）；留空用户和端口时沿用 SSH 配置。连接时自动查找 Agent 可执行文件，DSH 固定使用 acp。
4. 创建项目，填写目标、验收条件、已存在的远端绝对目录，选择 manager 和同 SSH 环境中的 worker。项目概览可继续添加 worker。成员拥有独立的个人会话与项目运行身份。
5. 在“团队对话”中与成员讨论，创建工作项并明确分派。Enter 发送，Shift+Enter 换行，⌘Enter 不发送。
6. 执行过程中在对话页审批；完成后填写验收证据，通过或退回工作项。所有工作项验收通过后可完成项目。

分派、验收由用户确认，manager 的自然语言计划不直接触发派单。同一成员一次执行一项工作，相同 SSH 环境和工作目录串行执行。任务结果未知时不自动重发，需人工核实。成员角色不能在参与未结束项目时修改。模型权限由远端 Agent 决定，不因角色或工作目录而扩大。

Server 首次连接时自动安装 `~/.botdone/botdoned`，只保留一份正式可执行文件；忙时延后升级。旧 `bots-supervisor.service` 若仍运行，会阻止安装。SSH 仅支持非交互密钥/ssh-agent 认证，不支持密码或 MFA 弹窗。若远端未启用 lingering，最后一次登录退出后用户服务可能停止，需管理员按需配置。

## Web 版与构建

开发需要 Node.js 22.12+、npm（桌面/Web 构建），Go 1.23+（Server 构建）；macOS 桌面打包使用 Electron。远端无需安装 Go、Python 或前端依赖。

```bash
make deps
make app
```

产物为独立客户端 `dist/botdone.app`，仅包含 Electron 壳和连接页，不包含 Server、工作台 Web 资源或 botdoned。`make app` 无需 Go 或 Web 构建；仅构建桌面端时先执行 `npm ci --prefix desktop`。可用 `make run` 构建并打开。

```bash
make serve
```

Web 版默认只监听 `127.0.0.1` 随机端口，终端输出启动 JSON，其中 `url` 是访问链接。直接打开访问链接即可，不需要 token、Cookie 或登录。

独立部署可在 Linux 执行 `make build daemon-assets`，然后：

```bash
cp scripts/install_botdoned.sh .build/daemon/
.build/server/botdone-server --listen 127.0.0.1:3088 --web web/dist --resources .build/daemon --legacy ''
```

浏览器远程访问建议使用 SSH 本地转发，保持本地与远端端口一致：

```bash
ssh -N -L 3088:127.0.0.1:3088 your-server
```

HTTPS 反向代理可通过 `--origin https://botdone.example.com` 明确外部来源，需转发 Host 和 WebSocket。Server 仍只绑定回环，拒绝来源不匹配的写入和 WebSocket。当前为单用户工作台，不提供多用户 RBAC 或多租户隔离。

浏览器使用的是 **Server 所在机器** 的 SSH 配置与执行资源，不读取浏览器用户本机密钥。Electron 不读取 SSH 环境；Server 部署在哪里，就使用哪里的 SSH 配置。

## 数据与迁移

| 数据 | 位置 |
| --- | --- |
| 业务数据库 | `~/.botdone/server.sqlite` |
| 业务数据库进程锁 | `~/.botdone/server.sqlite.lock` |
| Electron 页面缓存 | `~/Library/Application Support/botdone/` |
| 远端执行节点与数据库 | `~/.botdone/botdoned`、`~/.botdone/state.sqlite` |
| 旧版 Swift 客户端数据库 | `~/Library/Application Support/RemoteCodex/bots.sqlite` |

Server 首次启动在新库为空时只读导入旧版 v6 数据：成员、项目、工作项、原运行身份、最近会话、草稿、历史缓存和事件游标。导入和标记在同一事务完成，保留旧数据库，不重复导入。旧活动任务标记为结果待确认，重新连接时核对远端状态，不重发任务。非 v6 旧库需先使用旧客户端升级。

可用 `--database` 指定新库，`--legacy` 指定迁移来源，传空字符串可禁用导入。Server 独占业务库；请先退出旧客户端，再使用新版本。原 Swift 源码暂留供兼容回归参考，默认产品入口已切换为 Web / Electron。

页面只保存交互状态，成员配置、消息和草稿均通过后端持久化；执行节点 token 与证书不发送给前端。支持文本、流式消息、通用工具信息、会话列表/恢复、权限审批、停止和任务重连。外部历史会话恢复上下文后，仅展示已导入或本系统接收的消息，不额外扫描 Agent 私有历史目录。当前不提供图片、交互式终端、模型切换或 Electron 自动更新。

## 验证

- `make test`：Go race 测试、真实 botdoned 协议联调、TypeScript 检查和 Web 生产构建。
- `make test-daemon-integration`：远端服务生命周期及模拟 systemd 安装/升级测试。
- `make check`：上述检查与 Electron 安装包构建。
- `make test-legacy`：保留旧 Swift 核心回归，需 Swift 6 / macOS。
- `make app-legacy`：仅编译旧 Swift 可执行文件，不覆盖新 App。

本轮验证记录见[架构方案](docs/server-web-electron-design.md#实施与验证记录)。测试使用隔离数据库和模拟 Agent，不在真实服务器安装服务，不调用真实模型。

## 相关资料

- [botdoned 自动部署设计](docs/botdoned-deployment-design.md)
- [执行节点运维](docs/persistent-connections-operations.md)
- [项目与成员产品设计](docs/projects-members-design.md)
- [Codex 终端手动验证](docs/manual-verification.md)
- [DSH ACP 终端手动验证](docs/deepseek-harness-acp-manual-verification.md)
- [DSH ACP 协议与源码依据](docs/deepseek-harness-acp-design.md)

## 源码目录

```text
cmd/botdone-server/     业务 Server 入口
cmd/botdoned/           远端执行节点入口
internal/server/       业务逻辑、SQLite、API、远端连接
internal/botdoned/      执行节点实现及 CLI
web/                   React 工作台
desktop/               独立 Electron 客户端
tests/integration/     执行节点和安装集成测试
```

Go module 位于仓库根目录，两套程序分别构建，源码不再统一放在 daemon/ 下。

## macOS launchd 安装 Server

在仓库执行：

```bash
npm ci --prefix web
make install-server
```

安装器仅支持当前 macOS 桌面用户，无需 sudo。安装目录：

```text
~/.botdone/
  bin/botdone-server
  web/index.html、assets/
  resources/                 botdoned 双架构程序、清单和安装脚本
  server.sqlite              业务数据，安装不删除
  server.sqlite.pre-install  更新前的一份数据库快照
  logs/server.stdout.log
  logs/server.stderr.log
```

LaunchAgent 位于 `~/Library/LaunchAgents/dev.botdone.server.plist`，登录启动，异常退出后重启；退出登录后不保证运行。Mac 睡眠时也不会继续调度。Server 监听 `http://127.0.0.1:3088`，由 Server 直接提供 web/ 的静态文件和 API，不运行 Vite、Node 或 Electron。

获取当前访问链接：

```bash
/usr/bin/python3 scripts/server_url_macos.py
```

Electron 只填写 Server 来源地址即可连接，不再需要访问凭据。安装器通过 /api/state 检查服务健康。

```bash
launchctl print "gui/$(id -u)/dev.botdone.server"
launchctl kickstart -k "gui/$(id -u)/dev.botdone.server"
launchctl bootout "gui/$(id -u)/dev.botdone.server"
```

分别为查看状态、重启和停止；重启前先结束或核实活动任务。下次登录仍会按 plist 启动。安装器遇到活动任务/审批、未托管的数据库进程或端口占用时拒绝继续；更新时停止当前服务、备份数据库并替换程序资源，启动失败恢复原程序资源。再次安装会重启服务，请不要同时提交新任务。SSH 使用安装用户的 ~/.ssh/config，Agent socket 在安装时写入；系统 ssh-agent 的 socket 变化后可重新安装以刷新。

安装验证：本机完成首次安装与重复安装；launchd 服务运行、Web 首页及 API 均正常。验证异常退出后自动重启，已有 3 名成员及 6 条业务记录保留，安装前快照 integrity_check 为 ok。安装期间未在远端执行机器部署或修改服务。

当前 Server 不提供用户认证，仍只监听回环地址并校验 Host、写入 Origin 和 WebSocket Origin。远端 botdoned 的 WSS 身份校验及 SSH 认证保持原有协议。安装器仅在升级旧版服务时读取旧启动日志以核实活动状态，新 Server 不生成登录 token。

成员表单不展示 Codex/DSH 路径、DSH profile 或执行节点 WSS 地址。Server 通过 SSH 登录环境查找命令，找不到时检查常见安装位置（含 ~/.local/bin、nvm）；旧成员保存的绝对路径仍优先兼容。未找到 Agent 会报告安装/PATH 错误，不会在本机代执行。新成员的 botdoned 地址、端口和证书由部署流程获取，并使用实际远端主机地址建立 WSS 直连，无需手填。

成员聊天支持全高工作台、Markdown/表格/代码高亮与复制、工具步骤折叠、审批卡片，以及切换成员时保留草稿和阅读位置。交互规则与实现方案见 [成员聊天工作台设计](docs/chat-workspace-design.md)。

成员页提供常驻历史会话列表，支持多个会话、独立消息与草稿、重启保留和点击查看；继续发送时自动恢复对应远端上下文。方案与兼容性见 [成员多会话](docs/member-session-history.md)。

Server 默认直接通过远端 SSH 配置中的 HostName 和发现的端口连接 botdoned（WSS），不建立 SSH 隧道。SSH 仅用于命令发现、安装、升级和管理。botdoned 默认监听所有 IPv4 接口的自动分配端口；可在远端 ~/.botdone/config.json 的 listen 配置固定端口，修改后重启服务。旧版回环监听配置启动时按相同端口兼容为通配监听。服务器地址及端口必须能从 Server 所在机器直接访问，连接失败不会回退到代理。证书仍通过 SSH 获取并固定校验，远端凭据校验不变。详见 [直连传输方案](docs/direct-botdoned-transport.md)。
