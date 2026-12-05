# 成员聊天工作台改版

会话导航已升级为常驻列表，当前数据与切换规则见 [成员多会话](member-session-history.md)。

## 调研依据与落地范围

参考 ChatGPT 26.1123.101703 中 Codex 活动摘要、完成/停止状态和输入控制的静态安装包证据，以及 DeepSeek Harness commit 841f76d3c51966375ebed9b25512ebce4ac02079 的开源聊天实现。静态证据不代表账号当前启用全部功能。

- DSH [过程折叠](https://github.com/deepseek-ai/deepseek-harness/blob/841f76d3c51966375ebed9b25512ebce4ac02079/packages/client/ui-chat/README.zh.md#turn-process-folding)：过程按组展开，回复保留可见。
- DSH [滚动归属](https://github.com/deepseek-ai/deepseek-harness/blob/841f76d3c51966375ebed9b25512ebce4ac02079/packages/client/ui-chat/README.zh.md#scroll-ownership)：跟尾与阅读位置分离，提供回到底部。
- DSH [ChatView](https://github.com/deepseek-ai/deepseek-harness/blob/841f76d3c51966375ebed9b25512ebce4ac02079/packages/client/ui-chat/src/client/chat/ChatView.tsx#L299)：审批/提问接管输入区域，不重复绘制等待卡。
- DSH [输入状态](https://github.com/deepseek-ai/deepseek-harness/blob/841f76d3c51966375ebed9b25512ebce4ac02079/packages/client/ui-conversation/README.zh.md#L151)：发送进度、停止、失败草稿恢复独立处理。

第一版实现全高聊天、Markdown/GFM 与代码复制/高亮、阅读位置保护、会话菜单、服务端工具活动投影和审批卡片。不实现 Queue/Steer、图片、文件代理或独立文件预览器，不添加超出后端能力的按钮。保持 Enter 发送、Shift+Enter 换行、⌘Enter 不发送和输入法组合输入保护。

## 布局

```text
成员 · 角色 / 引擎              个人/项目会话 ▾   新建会话   ⋯
────────────────────────────────────────────────────────
                     用户请求
    ▸ 执行步骤：运行命令 / 修改文件 / 调用工具
    成员回复：Markdown 正文、表格、代码块、复制

                    ↓ 回到最新消息
────────────────────────────────────────────────────────
    审批：操作 / 原因 / 命令或文件 / 允许与拒绝
    输入区：草稿                         发送 / 停止
```

成员页的全局标题/编辑删除操作收进聊天头部，侧栏保留；聊天占用剩余视口，消息区为主滚动容器。项目对话复用同组件。正文限制阅读宽度，工具和错误保留语义状态，SSH 管理动作放入更多菜单。新建/恢复会话只调用原业务 API；会话切换前保存草稿，失败不抹掉输入。

## 调用链与副作用检查

现有链路：UI perform -> /api/actions -> App.Action -> submit/sessionAction/cancelTask/permission -> bots/backend -> botdoned；消息由 remote.read -> remoteEvent -> updateRuntime -> refreshWork -> SQLite 保存，Snapshot/decorate 输出给 UI。权限 options、任务状态、互斥和派单均由 Server 决定。

此次不修改发送、停止、审批的业务准入或 RPC 参数。Runtime 新增只读 chat 投影，按会话过滤消息并保留原顺序，把连续工具消息组织成过程组；UI 不解析协议 JSON、不推断任务完成。已完成组默认收起，仍运行或失败组可展开；普通成员回复始终保留。工具摘要提取 command/path/status/output，原始参数在详情中保留。新 tool_call_update 必须合并缺省字段，避免丢失先前的 rawInput 和标题；同 ID/会话去重和事件游标规则继续生效。

审批使用服务端派生的标题、原因、命令、文件与 choices，仍通过 contextId 和当前 run/session 校验。显示态不会触发批准、取消、重发或确认任务结果。不展示或生成隐藏推理。未知工具保留可读回退及原始详情。

原 Messages 与数据库 schema 保持不变；chat 为快照时计算的兼容字段，旧 JSON 文本工具也能投影，无法解析时直接展示原文。前端仅维护展开/选择/阅读位置等展示状态。历史回放及重启不提交额外任务。

## 滚动、草稿与内容

在底部附近时跟随新增消息；用户滚轮、触摸或滚动条向上阅读后停止跟尾，显示回到最新按钮。内容流式增长、展开详情及代码高亮不抢夺阅读位置；切换成员恢复其滚动位置。初次进入可定位最新内容。自动滚动不使用每个 delta 都触发的平滑动画。

Markdown 不执行 HTML，外链使用安全协议与新窗口属性；代码块提供语言和复制，长输出限制自身高度及横向滚动。审批内容与协议原文均作为文本渲染。只复制用户可见内容，复制失败有反馈。

输入框自适应高度；运行时可编辑下一条草稿，发送资格仍取 Server actions。发送/新会话/恢复只在对应操作完成后清理相应输入；持久草稿写入串行，切换和发送前刷新，避免迟到的草稿请求覆盖已发送后的空草稿。跨客户端的未知任务仍要求人工核实。

## 验证

后端覆盖 Codex/ACP 工具摘要、增量合并、历史回退、分组顺序与审批展示，以及既有任务、权限、重连与持久化回归。前端完成类型检查、生产构建；使用隔离库的合成消息验证 Markdown/表格/代码、展开、上下滚动和草稿切换；会话和审批的业务语义由后端回归覆盖。真实远端不可达时不宣称模型执行通过。安装前确认服务无活动任务，保留业务数据库并更新 launchd 安装。

本次验证：Go race 检查、Web 类型检查与生产构建、10 项执行节点/安装集成测试通过。隔离 Electron 连接测试 Server，验证正文渲染、HTML 不执行、全高布局、向上阅读时内容增长不抢滚动，以及快速切换成员后草稿恢复并写入 SQLite。真实远端 SSH 连接被拒绝，未验证实际模型执行。
