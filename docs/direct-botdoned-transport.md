# Server 直连 botdoned

默认链路：Server -> 远端机器实际地址:botdoned 端口（WSS）。不建立 SSH 本地转发，不回退到代理。

SSH 仅承担 Agent 路径发现、安装、版本检查、远端服务管理与读取连接凭据。Server 使用 ssh -G 获取连接配置中的 HostName，避免把 hhdev 等本机别名当作远端 DNS 名；SSH 端口与 botdoned 端口不同，业务通道使用 botdoned 返回的端口。旧数据显式配置的 daemonURL 仍兼容直连。

botdoned 新配置默认监听 0.0.0.0:0，由系统分配端口，通过 SSH 返回实际端口。可通过 ~/.botdone/config.json 的 listen 设置固定地址与端口，修改后重启服务。旧回环监听配置在启动时按同端口解释为通配监听，不改动令牌、证书和会话数据库。Endpoint 中的回环地址供远端本机控制命令使用，Server 连接时替换为 SSH HostName。IPv4 与 IPv6 按配置处理。

Caller 与副作用：ensureRemote -> 发现/部署 -> remote.open -> WSS 直连。移除 tunnel 启动、进程回收和本机端口分配后，连接关闭只回收 WebSocket；任务、审批、控制权和事件回放规则不变。部署仍检查活动任务并延迟忙时升级。TLS 仍固定验证 SSH 提供的证书，远端 Bearer 凭据不变，不使用环境 HTTP 代理。

直连要求机器地址及端口从 Server 所在网络可达。SSH 通过跳板机、NAT 映射或防火墙可达，不代表任意 botdoned 端口也可达；失败时报告实际目标与网络检查提示。不会自动修改防火墙或静默恢复 SSH 隧道。

验证包括真实 botdoned 的 Codex/DSH 默认直连、SSH 别名展开、旧监听兼容、TLS/认证、断开重连、权限及安装回归。

本次验证：Go race、Codex/DSH 默认直连测试与 10 项执行节点/安装集成检查通过。本机 Server 安装完成后，hhdev 自动空闲升级，状态为已连接；实际 TCP 为 Mac 192.168.3.14:57767 -> hhdev 117.50.113.135:34149，远端监听 0.0.0.0:34149。没有发送模型测试任务。
