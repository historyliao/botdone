# botdoned 自动部署与连接方案

> 当前客户端采用 Web + Go Server + Electron；界面与业务迁移见[前后端架构](server-web-electron-design.md)。本文涉及原 Swift 客户端的说明保留为历史参考，远端 botdoned 的部署与执行边界继续适用。

## 确定的产品行为

成员连接时自动通过 SSH 检查、安装和启动远端 botdoned，不再要求用户手动复制 Supervisor 脚本。SSH 是部署、状态查询、日志与重启的管理通道；对话、事件和审批通过 WebSocket 数据连接。移除独立 proxy 程序。默认仅监听远端回环地址，由 SSH 自身端口转发承载数据；配置私有网络可达的 WSS 地址时直接连接同一个守护进程。

```text
Mac BotDone
    +-- SSH 管理：检测 -> 安装/更新 -> 启动 -> 获取连接信息
    +-- WSS 数据连接（可直连或经 SSH 端口转发）
            +-- botdoned
                  +-- Codex app-server
                  +-- DSH ACP
                  +-- SQLite：实例、事件、提交去重
```

所有成员都由 botdoned 常驻管理，不再提供绕过守护进程的后端执行路径。一个远端账号一个服务，各项目/成员运行身份分别管理。

## 安装目录：只保留最新版本

```text
~/.botdone/
    botdoned
    config.json
    state.sqlite
    credentials/
    logs/
    run/
```

不创建 releases，不使用 current 链接，不保留历史程序版本。Linux 用户服务文件位于 ~/.config/systemd/user/botdoned.service，启动 ~/.botdone/botdoned。程序、数据库、运行文件和连接凭据集中在 ~/.botdone，权限仅限当前用户。需要更新时上传临时文件、校验 SHA-256、待服务空闲后停止、原子替换、重启并验证；成功后清除临时文件。失败不宣称成功，不删除业务数据。只有一份正式程序，不承诺程序版本回退。

## 发布与部署

使用 Go 构建独立 Linux amd64/arm64 可执行文件，客户端包附带两个架构的程序和校验清单；不依赖远端 Python、pip 或 Go。远端仍需自行安装并配置 Codex / DSH。

首次连接：验证 SSH 主机身份与密钥 -> 检测 Linux/架构/systemd 用户服务 -> 检查已安装版本/健康 -> 按需上传安装包 -> 检查 hash -> 安装用户服务 -> 启动 -> 健康检查 -> 获取端口、访问 token 和服务证书 -> 建立 WSS 连接。进度显示在现有连接状态中，错误显示具体阶段。多个成员连接共享按服务器串行的部署操作；远端安装锁协调多客户端。

不自动 sudo、不修改防火墙、不放行 Agent 权限。用户级 systemd 不可用时明确报错；若未启用 lingering，提示用户服务可能在最后一次登录退出后停止，不伪装成可靠的长期运行。安装器不自动改变 lingering。

默认经 SSH 转发只暴露 Mac 本机临时端口；远端 WSS 仅监听回环。直连是同一服务的另一种网络路径，不是另一种 Agent 执行模式。直连监听地址需远端配置，不自动公开端口。服务证书由 daemon 生成，通过已验证 SSH 通道交付客户端并固定校验；每次连接在内存使用 token，不将明文 token 存入项目数据库。客户端不关闭证书校验。

## 升级与运维

同版本仅检查健康与配置，不重复重启。新版本有活跃/提交中任务或审批时，不自动停止服务；旧协议兼容时继续连接旧服务并显示升级待执行，应用在后台等待空闲后完成更新，或下次连接时继续更新。安装与重启操作必须再次检查 busy 并阻止新任务进入升级窗口，不能仅凭客户端缓存判断。显式重启也默认要求空闲，不能默默取消工作。

旧 bots-supervisor 若仍存在或有进程/任务，必须明确阻止自动接管，先停止/清理旧服务再迁移，不运行两套服务重复执行。同一 ~/.botdone/state.sqlite 保留任务日志和去重记录；任务结果不明时保持待确认，不自动重发。

## 调用链与副作用

实施前 SessionStore 创建 SupervisorTransport，后者依赖 ProcessTransport 启动 SSH proxy。现改为 DaemonTransport 持有自动部署 DaemonWebSocketTransport；其 start 异步完成 SSH 准备与数据握手，close 仅关闭数据连接与本客户端 SSH 隧道。RPCClient/SessionStore 的审批、任务、游标与成员隔离语义保留，不能因端口转发退出而发送取消。

默认安装路径从旧 supervisorPath 转为固定 ~/.botdone/botdoned，旧可执行路径配置不作为自动安装任意目标的依据。项目成员运行 ID、成员角色、最近会话和缓存保持不变。远端服务继续提供兼容的 bots/* 管理 RPC，Codex/ACP 适配语义保留；wire 协议版本独立于产品版本。

## 验证

通过 make 编译、跨架构构建并校验资源清单。测试覆盖 daemon 的数据通道认证/TLS、后台任务重连与事件补发、审批、去重、旧会话恢复；部署覆盖首次安装、幂等、hash 错误、路径含空格、架构检测、升级遇忙、重启遇忙及安装锁；Swift 检查保留原核心回归与新连接配置兼容。真实服务器服务部署需具备可用的 SSH 与用户 systemd，未执行时明确说明验证边界。

2026-12-04 实施验证：46 项 Swift 核心检查、10 项 Python 集成与安装检查、4 项 Go race 测试及 Release 构建通过；31 秒 ACP 长请求检查通过。安装包包含静态链接的 Linux amd64/arm64 程序。安装流程使用模拟 systemd 验证，未在真实远端安装服务，本轮未进行原生窗口交互验证。
