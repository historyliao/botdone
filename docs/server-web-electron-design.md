# BotDone 前后端与 Electron 架构

当前传输已调整为 Server 直接 WSS 连接远端机器，SSH 仅用于部署与管理；以 [直连传输方案](direct-botdoned-transport.md) 为准。

> Server 用户认证已移除：浏览器和 Electron 直接连接，不需要 token/Cookie。回环监听及 Host/Origin 校验保留，执行节点认证不变。历史认证设计不再适用。

> 当前约束以文末“独立客户端修订”为准：Electron 与 Server 独立部署和运行。前文的本机自动启动方案为上一阶段记录，已被替代。

## 目标与边界

Web 与 macOS Electron 使用同一套 React/TypeScript 界面。前端只维护页面、输入、草稿、展示与交互，不决定角色权限、派单条件、执行状态或数据持久化。Go Server 独占业务 SQLite，提供 HTTP 操作和 WebSocket 状态通知。Electron 仅管理本机 Server、窗口与有限的原生能力。

```text
浏览器                       macOS Electron
   +-------- React Web UI --------+
                    |
          HTTP API / WebSocket
                    |
              BotDone Server
        项目 / 成员 / 工作项 / 审批
        调度 / 会话 / 消息 / SQLite
                    |
         WSS（直连或 SSH 转发）
                    |
             远端 botdoned
       Codex app-server / DSH ACP
```

业务后端和远端执行节点分离。Server 可由 Electron 在本机启动，也可独立部署；SSH 始终由 Server 所在机器发起，使用其 SSH 配置、密钥和 known_hosts。浏览器不访问 SSH、SQLite、Agent 或执行节点凭据。单用户版本不承诺企业多租户权限隔离。

## 调用链与副作用迁移

现有调用链：TeamWorkspace / ProjectWorkspace -> TeamStore -> BotsStore / SessionStore -> DaemonTransport -> DaemonWebSocketTransport -> botdoned。TeamStore.createProject 在保存项目前校验 manager、成员环境，并创建隔离 runtime；dispatch 在连接前预留成员和目录，持久化 submitting 后才提交；review / changeStatus 受忙闲和 uncertain 约束。BotsStore.saveProfile 拒绝修改活动配置及进行中项目角色。SessionStore 负责握手、权限、历史与重连。这些业务规则迁入 Server，不能因移除 Swift UI 而绕过。

新调用链：React -> 业务 API -> Server 校验与 SQLite 事务 -> 后端 runtime 管理 -> bots/* RPC -> botdoned。API 不接受前端提供的任意 Agent RPC 或 SQL。发送前持久化提交状态并占用成员及共享环境/目录；连接失败或重启后不自动重发任务。审批上下文绑定 runtime/run，只有后端提供的选项可被选择。WebSocket 断开不取消任务，Server 退出只断开执行节点连接。

## 数据与兼容

新数据库默认为 ~/.botdone/server.sqlite。首次启动可从 ~/Library/Application Support/RemoteCodex/bots.sqlite（或显式 --legacy 路径）只读导入成员、项目、工作项、运行身份及历史缓存，保留原数据库；导入在一个事务完成，存在新记录时不重复导入。原始缓存保留以便兼容诊断。旧活动任务恢复为待确认，必须重新连接核对，绝不自动派单。旧 Swift 源码暂留作为迁移参考，默认打包和启动切换至 Electron，不运行两套业务后端共同写库。

服务通过私有目录锁阻止同一数据库被多个 Server 管理。服务端每次业务变更以事务落盘，失败回滚内存。消息事件按 runtime/run/seq 去重；UI 通过快照同步，即使通知漏收，刷新可恢复持久化状态。

## 接口与安全

HTTP /api/state 返回成员、项目、runtime、消息及可用操作；POST /api/actions 接受具体业务动作。/api/events 通过 WebSocket 推送状态失效通知，UI 重新读取快照，不根据通知自行推进任务状态。所有写操作在 Server 再次校验。模型密钥保留在远端 profile，不发送给页面。

默认仅监听 127.0.0.1 动态端口，启动生成访问 token。浏览器通过启动页面引导将 token 换为 HttpOnly SameSite Cookie；Electron 通过私有进程启动信息获得同一引导地址。token 仅出现在供用户或桌面壳读取的启动输出与 URL fragment，前端交换后立即移除，不写入 URL query 或浏览器持久存储；启动输出应保密。校验 Origin 和 Host，禁止跨站写入/WS 连接。独立部署建议用 SSH 转发或 HTTPS 反向代理；非回环明文监听默认拒绝。

## 发布与实施顺序

1. 先记录本方案，再实现 Go 业务状态/校验、SQLite 与旧数据导入。
2. 迁移 SSH 自动部署、证书固定、bots/* 会话、消息、审批、停止和重连。
3. React 实现工作台、成员、项目、工作项、会话及服务设置，复用同一 API。
4. Electron 启动本机 Server 并加载它提供的 Web 页面；关闭窗口保留后台，明确退出才终止本机 Server，远端任务继续。打包内含 Server、Web 和双架构 botdoned 资源。
5. 使用 make 构建与验证；后端覆盖事务、状态约束、迁移、API 认证、断线恢复与 Agent 协议，前端执行 TypeScript 检查及生产构建；原生交互和真实远端验证单独记录边界。

默认入口改为 make run / dist/botdone.app；make serve 提供相同 Web 版。原 Swift 回归保留为 make test-legacy，不再是产品运行路径。

## 实施与验证记录

实现目录：`internal/server/` 为业务服务、数据与远端连接，`cmd/botdone-server/` 为 Server 入口，`web/` 为 React 界面，`desktop/` 为 Electron 壳。`make app` 默认生成 Electron 版 `dist/botdone.app`，不再打包 SwiftUI。桌面页面由本机 Server 提供，与浏览器使用同一构建产物；当前无需额外 preload 或页面 Node 权限。

业务库 schema v1 使用 records 表按 member/project/runtime 保存 JSON 记录，SQLite 事务中仅更新发生变化的记录；legacy_cache 保存原始历史和导入标记。后端统一计算 runtime 和工作项的 actions，以及审批 choices，页面只渲染返回的操作。独占文件锁保护同一数据库，进程退出不删除数据。

Electron 生产包禁用页面 Node 集成，启用 contextIsolation 和 sandbox；阻止外部页面接管应用窗口。关闭窗口隐藏到后台，明确退出时等待 Server 关闭，必要时结束本机后端。独立 Server 默认只绑定回环，远程 Web 通过 SSH 转发或 HTTPS 反向代理访问。`BOTDONE_DATABASE` 可为桌面联调指定隔离库并禁用旧库导入。

2026-12-04：Go race 检查覆盖原 4 项执行节点测试及新增 8 项业务/接口/迁移测试（含 Codex、DSH 两种真实 botdoned WSS 联调子项）；10 项 Python 执行节点/模拟 systemd 安装测试通过。TypeScript 检查与 Web 生产构建通过，Electron arm64 App 构建通过。使用隔离库在实际 Electron 窗口验证了工作台、manager/worker 创建、项目创建、工作项保存和页面刷新恢复。最终签名包另验证了启动内置 Server、认证、禁用页面 Node 权限、关闭窗口保留 Server，以及退出后父子进程同时结束。未连接用户真实远端、未调用真实模型；Linux systemd 部署仍以模拟安装环境验证。新增功能不代表已交付多人账号、自动派单、图片、交互终端或桌面自动更新。

## 独立客户端修订

Server 与 Electron 独立构建、部署、升级及运行。Electron 不包含 Server、Web 工作区构建产物或 botdoned，不启动或停止任何服务进程，也不读取业务数据库。Linux Server 提供共享 Web UI 与业务 API；浏览器和 Electron 都访问相同服务。Server 不感知 Electron 父进程。

Electron 首次打开显示本地连接页，填写独立 Server 的来源地址与访问凭据；只保存来源地址，凭据交换为该服务的 HttpOnly Cookie，不写入配置。只允许 HTTPS 或回环 HTTP（SSH 隧道）；不提供忽略证书错误功能。页面不获得 Node 权限；连接页 preload 只暴露连接操作，远端业务页不加载该 preload。应用菜单可重新设置 Server，连接失败返回配置页；退出只关闭客户端，不影响 Server 或执行节点。

调用链调整：移除 desktop/main.cjs -> spawn(Server) -> 启动 JSON -> loadURL 和 quit -> kill(Server)；改为配置来源 -> 独立 Web 登录 -> 加载工作区。移除 Server 的 --parent-pid 与父进程监视。make app 仅构建 Electron，make build / make serve 负责独立 Server 与 Web。旧数据迁移由 Server --legacy 显式处理，Electron 不搬运数据库或 SSH 凭据。

桌面构建 `make app` 无 Server/Web/Go 依赖；独立服务使用 `make build daemon-assets` 或 `make serve`。Electron 配置位于 `~/Library/Application Support/botdone/server.json`，仅保存来源地址。凭据仅用于服务认证，Cookie 保存在按服务来源隔离的 Chromium 会话中；不通过 URL 携带。

本次修订验证：独立 Server 编译、12 项 Go race 测试及 2 项桌面连接地址检查通过；实际 Electron 连接隔离 Server，API 认证返回 200，业务页面无 Node/preload 接口；退出 Electron 后 Server 仍正常响应，配置仅包含 origin。联调发现已有测试在服务首次生成证书时立即运行 inspect 会竞争初始化，测试改为等待服务发布 endpoint 后检查，未更改生产初始化逻辑。桌面包不包含 Server、Web 或 botdoned 资源；未在用户 Linux 实机部署。本地测试 Server 仅用于验证，不作为产品默认部署。

## Go 源码布局

```text
botdone/
    go.mod
    go.sum
    cmd/
        botdone-server/main.go    业务 Server 程序入口
        botdoned/main.go          执行节点程序入口
    internal/
        server/                  业务规则、存储、HTTP 与远端连接
        botdoned/                执行节点 CLI、服务、Agent 子进程管理
            testdata/            模拟 Agent 测试资源
    tests/integration/           执行节点与安装集成测试
    web/                         共享 Web UI
    desktop/                     独立 Electron 客户端
```

两个 Go 程序共用根目录 module `github.com/historyliao/botdone`，通过 cmd 分别构建，不再使用 daemon 根目录代表不同职责。原 control 包改为 internal/server，执行节点实现为 internal/botdoned；两者不互相依赖。构建入口为 make server 与 make daemon-assets，产物名称及远端部署路径保持兼容。`.build/daemon/` 是执行节点构建资源目录，不是源码包。旧 Swift 核心检查的模拟 Agent 路径同步调整。

目录重组验证：make server、make daemon-assets、make test-daemon、make test-daemon-integration 和 make test-legacy 通过；包括 12 项 Go race 测试、10 项 Python 集成测试、46 项 Swift 核心检查。测试目录统一为小写 tests/，避免 macOS/Linux 路径大小写不一致。该变更不修改业务逻辑、远端数据、协议或 Electron 产物。

## 移除 Server 登录

移除 /api/auth、业务 Cookie 校验、启动 token、Web 登录引导和 Electron 凭据输入。API/WS 直接访问，原有业务规则和 Agent 工具审批继续由后端执行；仅移除用户登录，不修改执行节点 WSS 身份或 SSH。安装器健康检查默认无认证，旧版升级时仅为核实任务状态兼容读取旧日志凭据。

本轮验证：Go race 回归、TypeScript 检查、Web/双架构执行资源构建、桌面连接地址测试和 Electron 打包通过。已更新本机 launchd 安装；无 Cookie 请求 /api/state 返回 200，原有 3 名成员保留。实际 Electron 仅输入服务地址即可进入工作台、建立实时连接；跨来源写入/WS 与无效 Host 仍由后端拒绝。

## 成员连接表单简化

SSH 用户/主机/端口合为 connection 输入，后端解析为原 host/user/port 字段，保持旧库、SSH 参数、项目环境比较兼容；仅在读取快照时生成显示值，不在数据库中存储重复身份。保存、创建项目、派单继续走原校验和互斥逻辑。

移除 Agent 路径、DSH profile 与 WSS 地址输入。新建和保存成员固定 DSH profile=acp；ensureRemote 在部署/attach 前，通过同一 SSH 账号登录 shell 的 command -v 查找选定引擎，兼容旧绝对路径，并探测常见安装位置及 nvm。探测失败不启动后端进程或提交任务，结果保留失败诊断。旧成员 WSS 直连设置保留兼容，默认 SSH 获取动态监听信息并自动建隧道。两种引擎使用同一份成员表单，不展示另一引擎的配置。

成员表单验证：Go race 回归（含新增 SSH 单字段解析、IPv6、固定 ACP 和程序发现脚本测试）、TypeScript 和 Web 构建通过；实际 Electron 验证 Codex/DSH 切换后仅显示合并的 SSH 配置与共享字段，已更新本机 launchd 服务。现有远端 SSH 返回 Connection refused，因此真实远端探测未通过，本轮未手动提交模型任务。
