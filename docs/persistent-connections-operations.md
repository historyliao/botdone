# botdoned 自动部署与远端运维

> 当前客户端采用 Web + Go Server + Electron；界面与业务迁移见[前后端架构](server-web-electron-design.md)。本文涉及原 Swift 客户端的说明保留为历史参考，远端 botdoned 的部署与执行边界继续适用。

## 连接与职责

```text
Mac BotDone
    +-- SSH 管理：检测、自动安装、升级、启动、状态、日志、空闲重启
    +-- WSS 数据连接（直连，或通过 SSH 自身的端口转发）
            +-- botdoned
                  +-- Codex app-server
                  +-- DSH ACP
                  +-- SQLite 运行状态、事件日志、提交去重
```

原 Python Supervisor 和独立 proxy 程序已经删除。botdoned 是独立 Go 可执行文件；远端不需要 Python、pip 或 Go。默认只监听远端回环地址，通过 SSH 隧道连 WSS，不修改防火墙；填写私网 WSS 地址时直接连接同一服务。SSH 始终负责安装、健康检查与取得连接身份。

## 第一次使用

1. 服务器准备 Linux amd64/arm64、systemd 用户服务环境、可用 SSH 密钥认证，以及已配置好模型的 Codex / DSH。
2. Mac 终端先完成一次 SSH 登录并核对主机指纹。
3. 在 BotDone 添加成员，填写 SSH 环境、Agent 可执行路径与远端工作目录。botdoned 不再需要填写脚本路径。
4. 点击“连接成员”或分派工作，程序检测系统与架构，校验并上传匹配的安装包，启动用户服务，验证服务身份并连接 WSS。界面显示实际阶段。

不支持的平台、没有用户服务会话、校验失败等会明确报错，不降级为直接运行 Agent 或 nohup，也不自动 sudo。数据通道关闭只暂离，后端继续运行；“停止任务”请求取消当前工作，“停止 Bot”结束目标后端，不能在任务未结束时偷偷终止。

## 目录与服务

```text
~/.botdone/
    botdoned
    config.json
    state.sqlite
    credentials/server.pem
    credentials/server.key
    logs/
    run/endpoint.json
    run/daemon.lock
    run/install.lock
```

只有最新的 `botdoned`，没有 releases、current 或旧程序备份。上传使用临时 incoming 文件，校验后原子替换；成功或失败都会清理临时上传文件。配置、凭据和数据库不随程序替换。

systemd 单元位于 `${XDG_CONFIG_HOME:-~/.config}/systemd/user/botdoned.service`，固定执行 `~/.botdone/botdoned serve`。目录权限 0700，程序 0700，配置、私钥和数据文件 0600。服务日志通过用户 journal 查看，业务事件保存在 SQLite；logs 目录预留给扩展诊断。

若账号没有启用 lingering，最后一次登录退出后用户服务可能停止。安装器会提示，但不自动修改该系统设置；需要远端管理员执行：

```sh
loginctl enable-linger <远端用户名>
```

## 升级与恢复

- 同一二进制且健康的服务直接复用，不重复上传或重启。
- 版本或校验值不同则先上传并校验新程序，服务端原子进入升级检查；有任务、提交请求或审批时拒绝停止，保留旧服务并显示升级延后。
- 空闲时停止服务，使用 SQLite backup 生成单份 `state.sqlite.pre-upgrade`，原子替换程序，启动并健康检查。应用仍运行时，每 30 秒检查一次空闲状态并重试延后的升级；应用已退出则在下次连接时继续检查。
- 安装使用远端锁，多客户端不会同时替换程序。重启也使用同一安装锁，并先检查空闲；没有绕过任务保护的界面操作。
- 不保留旧二进制，不承诺程序回退；新版本健康失败时显示错误，业务数据和升级前数据库备份保留。
- 连接中断只重连并补事件，提交确认不明时保持待确认，不自动重发 prompt 或审批。

从旧 Python 服务迁移时，若 `bots-supervisor.service` 仍运行会拒绝自动安装，先结束工作并停止旧服务。默认旧数据库 `~/.local/state/bots/supervisor.sqlite` 可由新程序通过 SQLite 一致性快照导入 `~/.botdone/state.sqlite`，保留运行快照和去重记录；旧文件保留，不接管旧后端进程。检测到旧 socket 仍服务或未托管的 botdoned 实例时拒绝并行启动。自定义旧路径需自行明确迁移来源，不猜测或删除文件。

## 加密、身份与直连

botdoned 首次初始化生成服务证书、私钥和随机访问 token。SSH 通过已验证的主机身份取得证书与 token；客户端仅在内存使用 token，WSS 握手固定校验该证书。凭据不写入成员或项目 SQLite，也不在安装输出之外的日志中展示。服务需要 Bearer token 才能访问数据与管理接口。

默认连接通过本机临时端口与 SSH `-L` 转发，不需要开放远端公网端口。要用私有网络直连，先在远端 `config.json` 配置固定 `listen` 地址，例如 `10.0.0.8:9443`，空闲重启后，在成员配置填写 `wss://10.0.0.8:9443/ws`。直连不自动修改监听或防火墙；证书身份仍通过 SSH 获取和固定校验。

## 运维

BotDone 设置页选择一个成员环境，可通过 SSH 查看服务状态、日志或执行空闲重启。也可在远端执行：

```sh
~/.botdone/botdoned status
journalctl --user -u botdoned.service -n 60 --no-pager
```

手动重启前应停止新工作并确认空闲，推荐在客户端执行带任务保护的“空闲重启”。系统管理员直接 `systemctl restart` 会结束服务及其后端，不能保证任务继续。

停用但保留数据：

```sh
systemctl --user disable --now botdoned.service
```

开发环境可在 Linux 仓库副本执行 `make install-daemon`，使用同一安装器安装本机构建产物；普通用户使用 Mac 自动部署即可。

## 构建与验证

客户端构建需要 Swift 6、macOS 14+、Go 1.23+；测试还需要 Python 3。远端程序由 Go 交叉构建并使用纯 Go SQLite，不依赖服务器安装编译环境。

```sh
make check
make test-long
```

- `make daemon-assets` 构建 Linux amd64/arm64 程序与 SHA-256 清单。
- `make test-daemon` 执行 Go race 检查。
- `make test-daemon-integration` 通过真实 WSS、子进程和 SQLite 测试生命周期，并用模拟 systemd 环境测试安装流程；不调用模型。
- `make app` 将两个架构的程序、校验清单及安装脚本放入应用 Resources 后签名。

测试不等于已经在用户服务器部署 systemd 服务。本次若没有可用的真实远端环境或原生窗口验证，会在交付中明确说明。
