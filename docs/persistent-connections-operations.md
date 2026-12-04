# 持久 Bot 使用与远端服务部署

## 已实现能力

每个 Bot 在 Mac 上独立保持连接、任务、消息、草稿和审批。切换页面不关闭原 Bot；一个 Bot 的断线、停止或错误不关闭其他 Bot。每个 Bot 同时执行一个任务，多 Bot 可以并行；同一工作目录的并发文件修改没有额外锁保护。

Mac 的 `~/Library/Application Support/RemoteCodex/bots.sqlite` 保存配置、按会话缓存的消息、草稿、选中项、恢复状态及常驻模式事件游标。数据库已升级至 v3，v1/v2 数据库升级前分别保存 `.v1-backup` / `.v2-backup`；旧 JSON 仅首次迁移。runtime_cache 使用每 Bot 一个 JSON 快照保存会话视图，不是把后端模型上下文复制到本地。

正常退出会刷新缓存，重开后恢复页面并限并发连接原在线 Bot。直接模式只能恢复后端支持的持久会话，不能保证断网后任务继续；未确认任务显示“结果待确认”，不自动重发。常驻模式可重新附着原后端进程，并按事件序号补齐输出。

## 1. 远端环境与安装

常驻服务首版面向 Linux 用户级 systemd，需要 Python 3.9+、已配置好模型的 Codex / DSH，以及可用 SSH 密钥认证。服务以登录用户身份运行，不改变后端沙箱或审批策略。

在远端仓库副本中显式安装：

```sh
make install-supervisor
```

也可从 Mac 复制安装文件，下面以 `anvildev` 为例：

```sh
ssh anvildev 'mkdir -p "$HOME/bots-supervisor-install"'
scp supervisor/bots_supervisor.py supervisor/install.sh anvildev:bots-supervisor-install/
ssh anvildev 'sh "$HOME/bots-supervisor-install/install.sh"'
```

安装器写入：

- `~/.local/lib/bots/bots_supervisor.py`
- `${XDG_CONFIG_HOME:-~/.config}/systemd/user/bots-supervisor.service`

然后执行 `systemctl --user enable --now bots-supervisor.service`。它不安装 Python、Codex 或 DSH，不修改 SSH 配置，不开启网络监听端口。

若需要退出最后一个 SSH 登录后用户服务仍运行，应由远端管理员检查并配置该账号的 lingering：

```sh
loginctl enable-linger <远端用户名>
```

该操作是远端系统服务生命周期配置，不由安装器自动执行。没有用户级 systemd 会话的服务器需先配置用户服务环境；不要把直接 SSH 启动的后台 shell 当成已部署的常驻服务。

## 2. 在 Mac 中启用

1. 新建 Bot，选择 Codex 或 DSH，填写 SSH、远端工作目录及程序路径。
2. 勾选“远端常驻执行”。
3. Supervisor 脚本默认路径为 `~/.local/lib/bots/bots_supervisor.py`。安装位置不同则填写实际路径；这是远端路径。
4. 启动 Bot。客户端通过 SSH 运行脚本的 `proxy` 模式，连接当前远端账号的 Unix Socket。

每个 Bot ID 对应独立后端实例。连接已有实例时复用其会话，客户端不会因为重开应用重新提交上次任务。第二客户端可以查询/订阅管理协议，但没有写租约；Mac 界面会提示已有其他客户端控制，需要先让原客户端暂离，不能自动抢占。

修改已启动 Bot 的引擎、工作目录或可执行路径前，必须先停止任务和“停止 Bot”。仅“暂离”不会停止远端实例；不同配置附着同一 Bot ID 会被拒绝。只修改名称不清除历史或最近会话。

## 3. 暂离、停止与退出

| 操作 | 常驻模式效果 |
| --- | --- |
| 切换到其他 Bot | 原任务继续，事件仍在 Mac 后台接收 |
| 暂离 | 关闭当前 SSH 订阅，远端后端和任务继续 |
| 停止 | 请求取消当前任务，等待后端确认；不关闭 Bot |
| 停止 Bot | 要求先结束任务，再结束该 Bot 的远端进程 |
| 退出 Mac 应用 | 保存缓存，暂离全部常驻 Bot；直接模式 Bot 按原关闭流程处理 |
| 服务器或 Supervisor 重启 | 原任务不保证继续；新 run_id，尝试恢复持久会话，未确认请求不会重放 |

离线权限申请默认等待 300 秒，到期按拒绝/取消处理，永不自动批准。可在服务 ExecStart 的 `serve` 参数中设置 `--permission-timeout <秒>`；修改配置前应先结束任务，重启服务会影响全部 Bot。

不要通过强制退出 Mac 来代替“停止任务”。暂停网络或关闭窗口也不代表取消远端操作。

## 4. 远端状态与诊断

```sh
systemctl --user status bots-supervisor.service
journalctl --user -u bots-supervisor.service -n 100 --no-pager
```

默认状态库为 `${XDG_STATE_HOME:-~/.local/state}/bots/supervisor.sqlite`；socket 为 `$XDG_RUNTIME_DIR/bots/control.sock`，未提供运行目录时使用 `~/.local/state/bots/run/control.sock`。目录权限 0700，socket/数据库 0600，服务检查 Unix Socket 对端 UID。

远端数据库记录运行快照、事件日志和管理请求结果。本地缓存提交包含事件游标，重连按 `(bot_id, run_id, seq)` 去重。日志首版不自动清理；需监控磁盘。存储错误会拒绝提交或终止无法可靠记日志的后端，结果可能待确认，不把丢失输出的任务标为成功。

自动重连按 Bot 独立退避，延时逐步增长至 30 秒并加抖动；初次启动恢复并发最多 3 个。认证、指纹、缺少程序、协议版本和其他客户端控制等错误暂停自动重试，需处理后手动连接。主动暂离/断开停止重连。

Supervisor 的管理协议 `bots/*` 是项目自定义协议；服务到 DSH 使用 ACP，到 Codex 使用 app-server。后端会话恢复能力仍由后端版本决定；不支持恢复时保留诊断，不能承诺任意 ACP 程序都有相同能力。

## 5. 升级与关闭服务

先在 Mac 停止所有任务，确认各 Bot 空闲，再停止服务、替换脚本并重新启动。停止服务会结束该服务创建的后端进程：

```sh
systemctl --user stop bots-supervisor.service
make install-supervisor
```

第二行在远端仓库副本内执行；通过复制安装时改为运行远端 install.sh。更新后保持数据库，服务会恢复能恢复的会话；原运行中任务不做断点续跑。

需要停用服务但保留数据时：

```sh
systemctl --user disable --now bots-supervisor.service
```

不要手动删除正在使用的 socket、数据库或 WAL 文件。备份远端数据库应在服务停止后进行，或使用 SQLite backup API，不能只复制活跃的主数据库文件。

## 6. 验证范围

全部检查通过 make：

```sh
make check
make test-long
```

`make check` 包括 Swift 核心检查、Python Supervisor 集成测试和 Release 构建。Supervisor 测试使用确定性的假 Codex / DSH 后端，通过真实子进程、Unix Socket 和 proxy 验证常驻任务重新附着、消息补发、审批隔离、过期拒绝、请求去重、租约和服务重启后的不确定结果；不调用真实模型。

服务部署脚本针对 Linux systemd 编写。本次实现验证不等于已在用户服务器安装服务或完成真实模型长任务测试；启用前按本指南显式部署，并用只读任务验证目标后端和服务器环境。

2026-12-04：41 项 Swift 核心检查（含假 Codex/DSH 的真实 proxy 链路）、5 项 Python Supervisor 集成测试、31 秒长请求检查及 Release 构建通过。原生界面控制服务不可用，本轮未执行窗口交互测试；尚未在用户 Linux 服务器安装服务。
