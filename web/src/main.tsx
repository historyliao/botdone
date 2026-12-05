import React, { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import {
  LayoutDashboard,
  FolderKanban,
  Users,
  Settings,
  Plus,
  ArrowUpRight,
  MessageSquare,
  ChevronRight,
  Check,
  X,
  Cpu,
} from "lucide-react";
import { action, request } from "./api";
import { initial, labels, State, Member, Project, Runtime } from "./types";
import "./style.css";
import { Conversation } from "./Conversation";

type Command = Record<string, unknown>;
const newMember = (): Member => ({
  id: "",
  name: "",
  host: "",
  connection: "",
  user: "",
  port: "",
  identityFile: "",
  backend: "codex",
  codexPath: "codex",
  dshPath: "dsh",
  dshProfile: "acp",
  directory: "",
  daemonURL: "",
  identity: { role: "worker", specialty: "" },
});
const status = (value: string) => labels[value] ?? value;
function App() {
  const [state, setState] = useState<State>(initial),
    [page, setPage] = useState("home"),
    [memberID, setMemberID] = useState(""),
    [membersExpanded, setMembersExpanded] = useState(false),
    [projectsExpanded, setProjectsExpanded] = useState(false),
    [projectID, setProjectID] = useState("");
  const [error, setError] = useState(""),
    [online, setOnline] = useState(false),
    [modal, setModal] = useState<
      "member" | "project" | "work" | "add-members" | null
    >(null),
    [member, setMember] = useState(newMember),
    [saving, setSaving] = useState(false);
  const [projectDraft, setProjectDraft] = useState({
    name: "",
    goal: "",
    acceptance: "",
    directory: "",
    managerID: "",
    workers: [] as string[],
  });
  const [returnProject, setReturnProject] = useState(false),
    [additional, setAdditional] = useState<string[]>([]);
  const [work, setWork] = useState({ title: "", detail: "", assigneeID: "" }),
    [tab, setTab] = useState("overview"),
    [runtimeID, setRuntimeID] = useState(""),
    [management, setManagement] = useState(""),
    [review, setReview] = useState<{
      id: string;
      accept: boolean;
      note: string;
    } | null>(null);
  const loading = useRef(false),
    dirty = useRef(false);
  const refresh = async () => {
    dirty.current = true;
    if (loading.current) return;
    loading.current = true;
    try {
      while (dirty.current) {
        dirty.current = false;
        setState(await request<State>("/api/state"));
      }
    } catch (e) {
      setError(String(e));
    } finally {
      loading.current = false;
    }
  };
  useEffect(() => {
    let disposed = false,
      socket: WebSocket | undefined,
      timer: ReturnType<typeof setTimeout>;
    const connect = () => {
      if (disposed) return;
      socket = new WebSocket(
        `${location.protocol === "https:" ? "wss:" : "ws:"}//${location.host}/api/events`,
      );
      socket.onopen = () => {
        setOnline(true);
        void refresh();
      };
      socket.onmessage = () => void refresh();
      socket.onclose = () => {
        setOnline(false);
        if (!disposed) timer = setTimeout(connect, 1500);
      };
    };
    void refresh();
    connect();
    return () => {
      disposed = true;
      clearTimeout(timer);
      socket?.close();
    };
  }, []);
  async function perform(command: Command) {
    setError("");
    try {
      const result = await action(command);
      await refresh();
      return result;
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
      return undefined;
    }
  }
  async function save(command: Command, done: (result: unknown) => void) {
    setSaving(true);
    try {
      const response = await perform(command);
      if (response) done(response.result);
    } finally {
      setSaving(false);
    }
  }
  const members = Object.values(state.members).filter(
      (m) => !m.identity.projectID,
    ),
    projects = Object.values(state.projects),
    currentProject = state.projects[projectID],
    currentMember = state.members[memberID];
  function openProject(p: Project, workspace = true) {
    setProjectID(p.id);
    setProjectsExpanded(true);
    setPage(workspace ? "project" : "project-profile");
    if (workspace) {
      setTab("overview");
      setRuntimeID(
        p.members.find((m) => m.id === p.managerID)?.runtimeID ?? "",
      );
    }
  }
  function openMember(m: Member, conversation = false) {
    setMemberID(m.id);
    setMembersExpanded(true);
    setPage(conversation ? "member" : "member-profile");
  }
  const header =
    page === "home"
      ? ["工作台", "团队的每一步，都清晰可见"]
      : page === "project" || page === "project-profile"
        ? [currentProject?.name ?? "项目", currentProject?.directory ?? ""]
        : page === "member" || page === "member-profile"
          ? [
              currentMember?.name ?? "成员",
              currentMember?.identity.specialty ?? "个人对话",
            ]
          : ["设置", "连接、数据与运行环境"];
  const currentRuntimeID =
    runtimeID ||
    currentProject?.members.find((m) => m.id === currentProject.managerID)
      ?.runtimeID ||
    "";
  function conversation(key: string) {
    const m = state.members[key],
      r = state.runtimes[key];
    if (!m || !r) return <div className="empty">请选择一名成员开始对话。</div>;
    return (
      <Conversation
        key={key}
        member={m}
        runtime={r}
        perform={perform}
        onEdit={
          !m.identity.projectID
            ? () => {
                setMember(m);
                setModal("member");
              }
            : undefined
        }
        onDelete={
          !m.identity.projectID
            ? () => {
                void perform({ type: "delete-member", id: m.id }).then(
                  (result) => {
                    if (result) {
                      setMemberID("");
                      setPage("home");
                    }
                  },
                );
              }
            : undefined
        }
      />
    );
  }
  return (
    <div className="app">
      <aside>
        <a className="brand" onClick={() => setPage("home")}>
          <span className="brand-icon">b</span>botdone
          <span className="brand-dot" />
        </a>
        <div className="workspace-tag">YOUR AGENT WORKSPACE</div>
        <nav>
          <button
            className={page === "home" ? "active" : ""}
            onClick={() => setPage("home")}
          >
            <LayoutDashboard size={18} />
            工作台
          </button>
          <SidebarGroup
            id="sidebar-projects"
            label="项目"
            icon={FolderKanban}
            expanded={projectsExpanded}
            onToggle={() => {
              setProjectsExpanded(!projectsExpanded);
              if (matchMedia("(max-width:700px)").matches)
                setMembersExpanded(false);
            }}
            items={projects}
            selectedID={
              page === "project" || page === "project-profile" ? projectID : ""
            }
            onPreview={(id) => openProject(state.projects[id], false)}
            onOpen={(id) => openProject(state.projects[id])}
            openLabel="进入项目"
            createLabel="新建项目"
            onCreate={() => setModal("project")}
          />
          <SidebarGroup
            id="sidebar-members"
            label="成员"
            icon={Users}
            itemIcon={Cpu}
            expanded={membersExpanded}
            onToggle={() => {
              setMembersExpanded(!membersExpanded);
              if (matchMedia("(max-width:700px)").matches)
                setProjectsExpanded(false);
            }}
            items={members}
            selectedID={
              page === "member" || page === "member-profile" ? memberID : ""
            }
            onPreview={(id) => openMember(state.members[id])}
            onOpen={(id) => openMember(state.members[id], true)}
            openLabel="进入会话"
            createLabel="添加成员"
            onCreate={() => {
              setReturnProject(false);
              setMember(newMember());
              setModal("member");
            }}
          />
        </nav>
        <div className="sidebar-bottom">
          <button onClick={() => setPage("settings")}>
            <Settings size={17} />
            设置
          </button>
          <div className="connection">
            <span className={online ? "online-dot" : "offline-dot"} />
            {online ? "Server 已连接" : "等待 Server 连接"}
          </div>
        </div>
      </aside>
      <main
        className={
          page === "member" || (page === "project" && tab === "chat")
            ? "conversation-page"
            : undefined
        }
      >
        <header>
          <div className="breadcrumb">
            Workspace <ChevronRight size={13} /> {header[0]}
          </div>
        </header>
        <div className="page">
          {page !== "member" && (
            <div className="page-heading">
              <div>
                <div className="eyebrow">BOTDONE / TEAM OPERATIONS</div>
                <h1>{header[0]}</h1>
                <p className="muted">{header[1]}</p>
              </div>
              <span className="pill">
                {online ? "LIVE WORKSPACE" : "OFFLINE"}
              </span>
            </div>
          )}
          {error && (
            <div className="error" role="alert">
              {error}
              <button className="icon-button" onClick={() => setError("")}>
                <X size={17} />
              </button>
            </div>
          )}
          {page === "home" && (
            <>
              <div className="stats">
                {[
                  ["团队成员", members.length, "每一位都有专长"],
                  ["项目空间", projects.length, "目标与上下文独立"],
                  [
                    "待验收",
                    projects
                      .flatMap((p) => p.items)
                      .filter(
                        (w) =>
                          w.status === "review" || w.status === "uncertain",
                      ).length,
                    "让交付有据可查",
                  ],
                  [
                    "待审批",
                    Object.values(state.runtimes).reduce(
                      (n, r) => n + Object.keys(r.permissions).length,
                      0,
                    ),
                    "执行权限由你掌握",
                  ],
                ].map(([title, value, note]) => (
                  <div className="card stat" key={title}>
                    <span className="muted">{title}</span>
                    <strong>{value}</strong>
                    <span className="muted small">{note}</span>
                  </div>
                ))}
              </div>
              <Section title="项目空间" />
              <button
                className="card team-navigation"
                onClick={() => setProjectsExpanded(true)}
              >
                <FolderKanban size={22} />
                <span>
                  <strong>
                    {projects.length
                      ? `${projects.length} 个项目`
                      : "开启一个新目标"}
                  </strong>
                  <small>展开左侧“项目”，单击查看介绍，双击进入项目。</small>
                </span>
                <ChevronRight size={16} />
              </button>
              <Section title="你的团队" />
              <button
                className="card team-navigation"
                onClick={() => setMembersExpanded(true)}
              >
                <Users size={22} />
                <span>
                  <strong>
                    {members.length
                      ? `${members.length} 名团队成员`
                      : "组建你的团队"}
                  </strong>
                  <small>展开左侧“成员”，单击查看介绍，双击进入会话。</small>
                </span>
                <ChevronRight size={16} />
              </button>
              <Section title="需要处理" />
              {projects.flatMap((p) =>
                p.items
                  .filter(
                    (w) => w.status === "review" || w.status === "uncertain",
                  )
                  .map((w) => (
                    <button
                      className="attention"
                      key={w.id}
                      onClick={() => {
                        openProject(p);
                        setTab("work");
                      }}
                    >
                      <Check size={18} />
                      {p.name} · {w.title}
                      <span className="pill">{status(w.status)}</span>
                    </button>
                  )),
              )}
              {Object.values(state.runtimes)
                .filter((r) => Object.keys(r.permissions).length)
                .map((r) => (
                  <button
                    className="attention"
                    key={r.id}
                    onClick={() => {
                      const m = state.members[r.id];
                      if (m.identity.projectID) {
                        openProject(state.projects[m.identity.projectID]);
                        setRuntimeID(m.id);
                        setTab("chat");
                      } else {
                        openMember(m, true);
                      }
                    }}
                  >
                    <MessageSquare size={18} />
                    {state.members[r.id]?.name} 等待审批
                    <ArrowUpRight size={16} />
                  </button>
                ))}
            </>
          )}
          {page === "project-profile" && currentProject && (
            <div className="project-profile">
              <section className="card prose">
                <div className="row">
                  <h2>{currentProject.name}</h2>
                  <span className="pill">{status(currentProject.status)}</span>
                </div>
                <h3>任务目标</h3>
                <p>{currentProject.goal}</p>
                <h3>验收条件</h3>
                <p>{currentProject.acceptance}</p>
                <div className="member-introduction-actions">
                  <button
                    className="primary"
                    onClick={() => openProject(currentProject)}
                  >
                    <FolderKanban size={16} />
                    进入项目
                  </button>
                </div>
              </section>
              <div className="two-column">
                <section className="card prose">
                  <h2>项目团队</h2>
                  {currentProject.members.map((m) => (
                    <div className="project-profile-member" key={m.runtimeID}>
                      <Cpu size={17} />
                      <strong>{m.name}</strong>
                      <span className="pill">
                        {m.role === "manager" ? "管理者" : "执行者"}
                      </span>
                    </div>
                  ))}
                </section>
                <section className="card member-environment">
                  <h2>执行与进度</h2>
                  <dl>
                    <dt>工作目录</dt>
                    <dd>
                      <code>{currentProject.directory}</code>
                    </dd>
                    <dt>负责人</dt>
                    <dd>
                      {currentProject.members.find(
                        (m) => m.id === currentProject.managerID,
                      )?.name || "未指定"}
                    </dd>
                    <dt>交付进度</dt>
                    <dd>
                      {
                        currentProject.items.filter(
                          (w) => w.status === "accepted",
                        ).length
                      }{" "}
                      / {currentProject.items.length} 项已验收
                    </dd>
                    <dt>待处理</dt>
                    <dd>
                      {
                        currentProject.items.filter(
                          (w) =>
                            w.status === "review" || w.status === "uncertain",
                        ).length
                      }{" "}
                      项待验收或核实
                    </dd>
                  </dl>
                </section>
              </div>
            </div>
          )}
          {page === "member-profile" && currentMember && (
            <div className="member-profile">
              <section className="card member-introduction">
                <div className="member-introduction-heading">
                  <div className={`avatar ${currentMember.identity.role}`}>
                    <Cpu size={26} />
                  </div>
                  <div>
                    <h2>{currentMember.name}</h2>
                    <p className="muted">
                      {currentMember.identity.role === "manager"
                        ? "管理者"
                        : "执行者"}{" "}
                      · {currentMember.backend.toUpperCase()}
                    </p>
                  </div>
                  <span className="pill">
                    {state.runtimes[memberID]?.status ?? "未连接"}
                  </span>
                </div>
                <h3>职责介绍</h3>
                <p className="member-specialty">
                  {currentMember.identity.specialty || "尚未填写职责介绍"}
                </p>
                <div className="member-introduction-actions">
                  <button
                    className="primary"
                    onClick={() => openMember(currentMember, true)}
                  >
                    <MessageSquare size={16} />
                    进入会话
                  </button>
                  <button
                    disabled={
                      !state.runtimes[memberID]?.actions?.includes("edit")
                    }
                    onClick={() => {
                      setMember(currentMember);
                      setModal("member");
                    }}
                  >
                    编辑成员
                  </button>
                </div>
              </section>
              <section className="card member-environment">
                <h2>执行环境</h2>
                <dl>
                  <dt>SSH 连接</dt>
                  <dd>{currentMember.connection || currentMember.host}</dd>
                  <dt>工作目录</dt>
                  <dd>
                    <code>{currentMember.directory}</code>
                  </dd>
                  <dt>执行引擎</dt>
                  <dd>{currentMember.backend.toUpperCase()}</dd>
                  <dt>历史会话</dt>
                  <dd>{state.runtimes[memberID]?.sessions?.length ?? 0} 个</dd>
                </dl>
              </section>
              <section className="card member-environment">
                <h2>参与项目</h2>
                <div className="member-projects">
                  {projects
                    .filter((p) => p.members.some((m) => m.id === memberID))
                    .map((p) => (
                      <button key={p.id} onClick={() => openProject(p)}>
                        <FolderKanban size={16} />
                        {p.name}
                        <span className="pill">{status(p.status)}</span>
                      </button>
                    ))}
                </div>
                {!projects.some((p) =>
                  p.members.some((m) => m.id === memberID),
                ) && <p className="muted">尚未加入项目</p>}
              </section>
            </div>
          )}
          {page === "member" && currentMember && conversation(memberID)}
          {page === "project" && currentProject && (
            <>
              <div className="tabs">
                {[
                  ["overview", "概览"],
                  ["work", "工作项"],
                  ["chat", "团队对话"],
                ].map(([key, title]) => (
                  <button
                    className={tab === key ? "active" : ""}
                    key={key}
                    onClick={() => setTab(key)}
                  >
                    {title}
                  </button>
                ))}
                <div className="spacer" />
                <span className="pill">{status(currentProject.status)}</span>
              </div>
              {tab === "overview" && (
                <>
                  <div className="two-column">
                    <div className="card prose">
                      <h3>任务目标</h3>
                      <p>{currentProject.goal}</p>
                      <h3>验收条件</h3>
                      <p>{currentProject.acceptance}</p>
                      <h3>工作目录</h3>
                      <code>{currentProject.directory}</code>
                    </div>
                    <div className="card prose">
                      <h3>项目团队</h3>
                      <button
                        onClick={() => {
                          setAdditional([]);
                          setModal("add-members");
                        }}
                      >
                        添加 worker
                      </button>
                      {currentProject.members.map((m) => (
                        <button
                          className="team-row"
                          key={m.runtimeID}
                          onClick={() => {
                            setRuntimeID(m.runtimeID);
                            setTab("chat");
                          }}
                        >
                          <span className="avatar small-avatar">
                            <Cpu size={17} />
                          </span>
                          <strong>{m.name}</strong>
                          <span className="pill">{m.role}</span>
                        </button>
                      ))}
                      <h3>项目状态</h3>
                      <div className="wrap">
                        {["active", "completed", "archived"].map((value) => (
                          <button
                            key={value}
                            onClick={() =>
                              void perform({
                                type: "project-status",
                                id: projectID,
                                status: value,
                              })
                            }
                          >
                            {status(value)}
                          </button>
                        ))}
                      </div>
                    </div>
                  </div>
                  <Section title="项目动态" />
                  <div className="card activity">
                    {[...currentProject.activity].reverse().map((item) => (
                      <div key={item.id}>
                        <span className="project-dot" />
                        {item.text}
                      </div>
                    ))}
                  </div>
                </>
              )}
              {tab === "work" && (
                <>
                  <div className="toolbar">
                    <p className="muted">
                      用户确认分派，Agent 执行，交付后验收。
                    </p>
                    <div className="spacer" />
                    <button
                      className="primary"
                      onClick={() => {
                        setWork({ title: "", detail: "", assigneeID: "" });
                        setModal("work");
                      }}
                    >
                      <Plus size={16} />
                      添加工作项
                    </button>
                  </div>
                  <div className="list">
                    {currentProject.items.map((w) => (
                      <div className="card work-card" key={w.id}>
                        <div className="row">
                          <h3>{w.title}</h3>
                          <span className="pill">{status(w.status)}</span>
                        </div>
                        <p className="muted">{w.detail}</p>
                        <p className="small">
                          负责人：
                          {
                            currentProject.members.find(
                              (b) => b.id === w.assigneeID,
                            )?.name
                          }
                        </p>
                        {w.note && <p className="note">{w.note}</p>}
                        <div className="wrap">
                          <button
                            disabled={!w.actions?.includes("dispatch")}
                            onClick={() =>
                              void perform({
                                type: "dispatch",
                                projectID,
                                id: w.id,
                              })
                            }
                          >
                            分派执行
                          </button>
                          <button
                            disabled={!w.actions?.includes("review")}
                            onClick={() =>
                              setReview({ id: w.id, accept: true, note: "" })
                            }
                          >
                            验收通过
                          </button>
                          <button
                            disabled={!w.actions?.includes("review")}
                            onClick={() =>
                              setReview({ id: w.id, accept: false, note: "" })
                            }
                          >
                            退回
                          </button>
                        </div>
                      </div>
                    ))}
                    {!currentProject.items.length && (
                      <div className="empty">
                        把项目目标拆成可分派、可验收的工作项。
                      </div>
                    )}
                  </div>
                </>
              )}
              {tab === "chat" && (
                <>
                  <div className="toolbar">
                    <label>
                      项目成员
                      <select
                        value={currentRuntimeID}
                        onChange={(e) => setRuntimeID(e.target.value)}
                      >
                        {currentProject.members.map((m) => (
                          <option value={m.runtimeID} key={m.runtimeID}>
                            {m.name} · {m.role}
                          </option>
                        ))}
                      </select>
                    </label>
                    <span className="muted small">项目会话独立于个人对话</span>
                  </div>
                  {conversation(currentRuntimeID)}
                </>
              )}
            </>
          )}
          {page === "settings" && (
            <div className="card prose">
              <h3>运行架构</h3>
              <p>
                浏览器和 Electron 使用同一 Web 界面；业务、SQLite、SSH 与远端
                Agent 连接由 Server 管理。
              </p>
              <h3>服务管理</h3>
              <Field title="成员环境">
                <select
                  value={memberID}
                  onChange={(e) => setMemberID(e.target.value)}
                >
                  <option value="">选择成员</option>
                  {members.map((m) => (
                    <option key={m.id} value={m.id}>
                      {m.name} · {m.host}
                    </option>
                  ))}
                </select>
              </Field>
              <div className="wrap">
                {[
                  ["service-status", "状态"],
                  ["service-logs", "日志"],
                  ["service-restart", "空闲重启"],
                ].map(([type, title]) => (
                  <button
                    key={type}
                    onClick={() =>
                      void perform({ type, id: memberID }).then((r) => {
                        if (r) setManagement(String(r.result));
                      })
                    }
                  >
                    {title}
                  </button>
                ))}
              </div>
              <pre>{management}</pre>
              <h3>持久化与连接</h3>
              <p>
                业务数据：~/.botdone/server.sqlite。远端执行节点：~/.botdone/botdoned。SSH
                配置和密钥属于 Server 所在机器；浏览器不保存它们。
              </p>
            </div>
          )}
        </div>
        <footer>
          <span>botdone · An organized team of agents</span>
          <span>UI → Server → botdoned</span>
        </footer>
      </main>
      {modal && (
        <Modal
          title={
            modal === "member"
              ? member.id
                ? "编辑成员"
                : "添加成员"
              : modal === "project"
                ? "新建项目"
                : modal === "add-members"
                  ? "添加项目成员"
                  : "添加工作项"
          }
          close={() => setModal(null)}
        >
          <form
            onSubmit={(e) => {
              e.preventDefault();
              if (modal === "member")
                void save({ type: "save-member", member }, (id) => {
                  if (returnProject) {
                    setProjectDraft({ ...projectDraft, managerID: String(id) });
                    setReturnProject(false);
                    setModal("project");
                  } else {
                    setModal(null);
                    setMembersExpanded(true);
                    if (!member.id && page === "home")
                      openMember({ ...member, id: String(id) });
                  }
                });
              else if (modal === "project")
                void save(
                  {
                    type: "create-project",
                    project: { ...projectDraft, workers: undefined },
                    workers: projectDraft.workers,
                  },
                  (id) => {
                    setModal(null);
                    setProjectID(String(id));
                    setPage("project");
                    setProjectsExpanded(true);
                    setTab("overview");
                    setRuntimeID("");
                    setProjectDraft({
                      name: "",
                      goal: "",
                      acceptance: "",
                      directory: "",
                      managerID: "",
                      workers: [],
                    });
                  },
                );
              else if (modal === "add-members")
                void save(
                  { type: "add-members", projectID, workers: additional },
                  () => setModal(null),
                );
              else
                void save({ type: "add-work", projectID, work }, () =>
                  setModal(null),
                );
            }}
          >
            {modal === "member" && (
              <>
                <div className="form-grid">
                  <Field title="成员姓名">
                    <input
                      required
                      value={member.name}
                      onChange={(e) =>
                        setMember({ ...member, name: e.target.value })
                      }
                    />
                  </Field>
                  <Field title="组织角色">
                    <select
                      value={member.identity.role}
                      onChange={(e) =>
                        setMember({
                          ...member,
                          identity: {
                            ...member.identity,
                            role: e.target.value,
                          },
                        })
                      }
                    >
                      <option>worker</option>
                      <option>manager</option>
                    </select>
                  </Field>
                </div>
                <Field title="专业职责">
                  <input
                    value={member.identity.specialty}
                    onChange={(e) =>
                      setMember({
                        ...member,
                        identity: {
                          ...member.identity,
                          specialty: e.target.value,
                        },
                      })
                    }
                    placeholder="后端开发、测试、项目规划…"
                  />
                </Field>
                <div className="form-grid">
                  <Field title="运行引擎">
                    <select
                      value={member.backend}
                      onChange={(e) =>
                        setMember({ ...member, backend: e.target.value })
                      }
                    >
                      <option value="codex">Codex</option>
                      <option value="dsh">DSH</option>
                    </select>
                  </Field>
                  <Field title="SSH 连接">
                    <input
                      required
                      value={member.connection ?? member.host}
                      onChange={(e) =>
                        setMember({ ...member, connection: e.target.value })
                      }
                      placeholder="dev-server 或 user@host:22"
                    />
                  </Field>
                </div>
                <Field title="私钥路径">
                  <input
                    value={member.identityFile}
                    onChange={(e) =>
                      setMember({ ...member, identityFile: e.target.value })
                    }
                    placeholder="Server 所在机器上的路径"
                  />
                </Field>
                <Field title="远端工作目录">
                  <input
                    required
                    value={member.directory}
                    onChange={(e) =>
                      setMember({ ...member, directory: e.target.value })
                    }
                    placeholder="/data/project"
                  />
                </Field>
              </>
            )}
            {modal === "project" && (
              <>
                <Field title="项目名称">
                  <input
                    required
                    value={projectDraft.name}
                    onChange={(e) =>
                      setProjectDraft({ ...projectDraft, name: e.target.value })
                    }
                  />
                </Field>
                <Field title="任务目标">
                  <textarea
                    required
                    value={projectDraft.goal}
                    onChange={(e) =>
                      setProjectDraft({ ...projectDraft, goal: e.target.value })
                    }
                  />
                </Field>
                <Field title="验收条件">
                  <textarea
                    required
                    value={projectDraft.acceptance}
                    onChange={(e) =>
                      setProjectDraft({
                        ...projectDraft,
                        acceptance: e.target.value,
                      })
                    }
                  />
                </Field>
                <Field title="远端工作目录">
                  <input
                    required
                    value={projectDraft.directory}
                    onChange={(e) =>
                      setProjectDraft({
                        ...projectDraft,
                        directory: e.target.value,
                      })
                    }
                    placeholder="绝对路径"
                  />
                </Field>
                <Field title="负责人">
                  <select
                    required
                    value={projectDraft.managerID}
                    onChange={(e) =>
                      setProjectDraft({
                        ...projectDraft,
                        managerID: e.target.value,
                      })
                    }
                  >
                    <option value="">选择 manager</option>
                    {members
                      .filter((m) => m.identity.role === "manager")
                      .map((m) => (
                        <option value={m.id} key={m.id}>
                          {m.name} · {m.host}
                        </option>
                      ))}
                  </select>
                </Field>
                <div className="hint">
                  没有
                  manager？先在成员页添加或修改成员角色，关闭此窗口会保留项目草稿。
                </div>
                <button
                  type="button"
                  onClick={() => {
                    const draft = newMember();
                    draft.identity.role = "manager";
                    setMember(draft);
                    setReturnProject(true);
                    setModal("member");
                  }}
                >
                  添加 manager
                </button>
                <Field title="参与成员">
                  {members
                    .filter((m) => m.identity.role === "worker")
                    .map((m) => (
                      <label className="checkbox" key={m.id}>
                        <input
                          type="checkbox"
                          checked={projectDraft.workers.includes(m.id)}
                          onChange={(e) =>
                            setProjectDraft({
                              ...projectDraft,
                              workers: e.target.checked
                                ? [...projectDraft.workers, m.id]
                                : projectDraft.workers.filter(
                                    (key) => key !== m.id,
                                  ),
                            })
                          }
                        />
                        {m.name}
                        <span className="muted">{m.host}</span>
                      </label>
                    ))}
                </Field>
              </>
            )}
            {modal === "add-members" && (
              <Field title="选择 worker">
                {members
                  .filter(
                    (m) =>
                      m.identity.role === "worker" &&
                      !currentProject?.members.some((b) => b.id === m.id),
                  )
                  .map((m) => (
                    <label className="checkbox" key={m.id}>
                      <input
                        type="checkbox"
                        checked={additional.includes(m.id)}
                        onChange={(e) =>
                          setAdditional(
                            e.target.checked
                              ? [...additional, m.id]
                              : additional.filter((key) => key !== m.id),
                          )
                        }
                      />
                      {m.name}
                      <span className="muted">{m.host}</span>
                    </label>
                  ))}
              </Field>
            )}
            {modal === "work" && (
              <>
                <Field title="工作项名称">
                  <input
                    required
                    value={work.title}
                    onChange={(e) =>
                      setWork({ ...work, title: e.target.value })
                    }
                  />
                </Field>
                <Field title="要求与验收条件">
                  <textarea
                    required
                    value={work.detail}
                    onChange={(e) =>
                      setWork({ ...work, detail: e.target.value })
                    }
                  />
                </Field>
                <Field title="执行成员">
                  <select
                    required
                    value={work.assigneeID}
                    onChange={(e) =>
                      setWork({ ...work, assigneeID: e.target.value })
                    }
                  >
                    <option value="">选择 worker</option>
                    {currentProject?.members
                      .filter((m) => m.role === "worker")
                      .map((m) => (
                        <option key={m.id} value={m.id}>
                          {m.name}
                        </option>
                      ))}
                  </select>
                </Field>
              </>
            )}
            {error && <div className="error">{error}</div>}
            <div className="modal-actions">
              <button type="button" onClick={() => setModal(null)}>
                取消
              </button>
              <button className="primary" disabled={saving}>
                {saving ? "保存中…" : modal === "project" ? "创建项目" : "保存"}
              </button>
            </div>
          </form>
        </Modal>
      )}
      {review && (
        <Modal
          title={review.accept ? "验收通过" : "退回工作项"}
          close={() => setReview(null)}
        >
          <form
            onSubmit={(e) => {
              e.preventDefault();
              void save(
                {
                  type: "review",
                  projectID,
                  id: review.id,
                  accept: review.accept,
                  text: review.note,
                },
                () => setReview(null),
              );
            }}
          >
            <Field title="验收证据 / 退回原因">
              <textarea
                required
                value={review.note}
                onChange={(e) => setReview({ ...review, note: e.target.value })}
              />
            </Field>
            {error && <div className="error">{error}</div>}
            <div className="modal-actions">
              <button className="primary" disabled={saving}>
                确认
              </button>
            </div>
          </form>
        </Modal>
      )}
    </div>
  );
}
function SidebarGroup({
  id,
  label,
  icon: Icon,
  itemIcon: ItemIcon = Icon,
  expanded,
  onToggle,
  items,
  selectedID,
  onPreview,
  onOpen,
  openLabel,
  createLabel,
  onCreate,
}: {
  id: string;
  label: string;
  icon: typeof Users;
  itemIcon?: typeof Users;
  expanded: boolean;
  onToggle: () => void;
  items: { id: string; name: string }[];
  selectedID: string;
  onPreview: (id: string) => void;
  onOpen: (id: string) => void;
  openLabel: string;
  createLabel: string;
  onCreate: () => void;
}) {
  return (
    <>
      <div className="sidebar-group-heading">
        <button
          className={selectedID ? "active" : ""}
          aria-expanded={expanded}
          aria-controls={id}
          onClick={onToggle}
        >
          <Icon size={18} />
          {label}
          <ChevronRight
            size={14}
            className={`nav-expand ${expanded ? "expanded" : ""}`}
          />
        </button>
        <button
          className="sidebar-create"
          aria-label={createLabel}
          title={createLabel}
          onClick={onCreate}
        >
          <Plus size={16} />
        </button>
      </div>
      {expanded && (
        <div id={id} className="entity-nav" aria-label={`${label}列表`}>
          {items.map((item) => (
            <button
              key={item.id}
              className={item.id === selectedID ? "selected" : ""}
              aria-current={item.id === selectedID ? "page" : undefined}
              title={`${item.name}：单击查看介绍，双击或按 Enter ${openLabel}`}
              onClick={() => onPreview(item.id)}
              onDoubleClick={() => onOpen(item.id)}
              onKeyDown={(e) => {
                if (e.key === "Enter") {
                  e.preventDefault();
                  onOpen(item.id);
                }
              }}
            >
              <ItemIcon size={15} />
              <span>{item.name}</span>
            </button>
          ))}
          {!items.length && (
            <p className="muted small">
              还没有{label}，请先{label === "成员" ? "添加" : "新建"}。
            </p>
          )}
        </div>
      )}
    </>
  );
}
function Section({ title, action }: { title: string; action?: () => void }) {
  return (
    <div className="section">
      <h2>{title}</h2>
      {action && (
        <button className="text-button" onClick={action}>
          查看全部
          <ArrowUpRight size={14} />
        </button>
      )}
    </div>
  );
}
function Field({
  title,
  children,
}: {
  title: string;
  children: React.ReactNode;
}) {
  return (
    <label className="field">
      <span>{title}</span>
      {children}
    </label>
  );
}
function Modal({
  title,
  close,
  children,
}: {
  title: string;
  close: () => void;
  children: React.ReactNode;
}) {
  return (
    <div
      className="overlay"
      onMouseDown={(e) => {
        if (e.target === e.currentTarget) close();
      }}
    >
      <section
        className="modal"
        role="dialog"
        aria-modal="true"
        aria-label={title}
      >
        <div className="modal-heading">
          <h2>{title}</h2>
          <button type="button" className="icon-button" onClick={close}>
            <X size={19} />
          </button>
        </div>
        {children}
      </section>
    </div>
  );
}
createRoot(document.getElementById("root")!).render(<App />);
