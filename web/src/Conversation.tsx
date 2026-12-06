import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  ArrowUp,
  ArrowDown,
  MessageSquare,
  MoreHorizontal,
  ChevronDown,
  Square,
  LoaderCircle,
  Terminal,
  Check,
  AlertCircle,
  X,
} from "lucide-react";
import type { Member, Runtime, ChatEntry, ToolView } from "./types";
import { Markdown, CopyButton } from "./Markdown";
import "./conversation.css";

type Command = Record<string, unknown>;
type Perform = (command: Command) => Promise<{ result: unknown } | undefined>;

const positions = new Map<string, { top: number; following: boolean }>();
const draftQueues = new Map<string, Promise<unknown>>();
const localDrafts = new Map<string, string>();
function persistDraft(
  key: string,
  memberID: string,
  sessionID: string,
  text: string,
  perform: Perform,
) {
  const next = (draftQueues.get(key) ?? Promise.resolve())
    .catch(() => {})
    .then(() => perform({ type: "draft", id: memberID, sessionID, text }));
  draftQueues.set(key, next);
  void next
    .finally(() => {
      if (draftQueues.get(key) === next) draftQueues.delete(key);
    })
    .catch(() => {});
  return next;
}
function forgetDraft(key: string, text: string) {
  if (localDrafts.get(key) === text) localDrafts.delete(key);
}
const statusLabels: Record<string, string> = {
  running: "执行中",
  pending: "等待执行",
  completed: "已完成",
  failed: "失败",
  stopped: "已停止",
  recorded: "执行记录",
};
function ToolIcon({ status }: { status: string }) {
  return status === "running" ? (
    <LoaderCircle className="spin" size={15} />
  ) : status === "failed" ? (
    <AlertCircle size={15} />
  ) : status === "completed" ? (
    <Check size={15} />
  ) : (
    <Terminal size={15} />
  );
}
function Activity({ entry }: { entry: ChatEntry }) {
  const [expanded, setExpanded] = useState<boolean | null>(null);
  const open = expanded ?? (entry.active || entry.failed || false);
  return (
    <section className={`activity-group ${entry.failed ? "has-failure" : ""}`}>
      <button
        className="activity-toggle"
        aria-expanded={open}
        onClick={() => setExpanded(!open)}
      >
        <ToolIcon
          status={
            entry.failed
              ? "failed"
              : entry.active
                ? "running"
                : entry.tools?.every((tool) => tool.status === "completed")
                  ? "completed"
                  : "recorded"
          }
        />
        <span>{entry.summary}</span>
        {entry.active && <span className="activity-live">进行中</span>}
        <ChevronDown className={open ? "expanded" : ""} size={15} />
      </button>
      {open && (
        <div className="activity-tools">
          {entry.tools?.map((tool) => (
            <Tool key={tool.id} tool={tool} />
          ))}
        </div>
      )}
    </section>
  );
}
function Tool({ tool }: { tool: ToolView }) {
  return (
    <details className={`tool-row ${tool.status}`}>
      <summary>
        <ToolIcon status={tool.status} />
        <span>{tool.title}</span>
        <small>{statusLabels[tool.status] ?? tool.status}</small>
      </summary>
      <div className="tool-body">
        {tool.command && <pre className="command-code">{tool.command}</pre>}
        {!!tool.files?.length && (
          <div className="tool-files">
            {tool.files.map((file) => (
              <code key={file}>{file}</code>
            ))}
          </div>
        )}
        {tool.output && <pre className="tool-output">{tool.output}</pre>}
        <details className="raw-details">
          <summary>原始详情</summary>
          <pre>{tool.details}</pre>
        </details>
      </div>
    </details>
  );
}
type ConversationProps = {
  member: Member;
  runtime: Runtime;
  perform: Perform;
  onEdit?: () => void;
  onDelete?: () => void;
};
export function Conversation(props: ConversationProps) {
  const { member, runtime: r, perform } = props;
  const [creating, setCreating] = useState(false);
  const selected = r.viewedSessionID || r.sessionID;
  return (
    <div className="member-conversation">
      <section
        className="member-sessions"
        aria-label={`${member.name} 的历史会话`}
      >
        <div className="session-list-heading">
          <strong>历史会话</strong>
          <span>{r.sessions?.length ?? 0}</span>
        </div>
        <button
          className="primary new-conversation"
          disabled={creating || !r.actions?.includes("new-session")}
          onClick={async () => {
            setCreating(true);
            try {
              await perform({ type: "new-session", id: member.id });
            } finally {
              setCreating(false);
            }
          }}
        >
          {creating ? "创建中…" : "+ 新建会话"}
        </button>
        <div className="member-session-items">
          {r.sessions?.map((s) => (
            <button
              key={s.id}
              className={`${selected === s.id ? "selected" : ""}${s.foreign ? " foreign" : ""}`}
              aria-current={selected === s.id ? "page" : undefined}
              title={s.id}
              onClick={() =>
                void perform({
                  type: "open-session",
                  id: member.id,
                  sessionID: s.id,
                })
              }
            >
              <strong>{s.title || `新会话 · ${s.id.slice(0, 8)}`}</strong>
              <span>{s.preview || "暂无消息"}</span>
              {s.foreign && <em className="foreign-badge">旧环境</em>}
              <small>
                {s.id === r.sessionID && (r.running || r.busy)
                  ? "执行中 · "
                  : ""}
                {s.updatedAt
                  ? new Date(s.updatedAt).toLocaleString(undefined, {
                      month: "short",
                      day: "numeric",
                      hour: "2-digit",
                      minute: "2-digit",
                    })
                  : s.id.slice(0, 8)}
              </small>
            </button>
          ))}
          {!r.sessions?.length && (
            <p className="session-list-empty">
              还没有会话，发送消息或新建会话开始。
            </p>
          )}
        </div>
      </section>
      <ConversationContent key={`${member.id}:${selected}`} {...props} />
    </div>
  );
}
function ConversationContent({
  member,
  runtime: r,
  perform,
  onEdit,
  onDelete,
}: ConversationProps) {
  const sessionID = r.viewedSessionID || r.sessionID;
  const draftKey = member.id + ":" + sessionID;
  const viewingActive = sessionID === r.sessionID;
  const foreign =
    r.sessions?.find((session) => session.id === sessionID)?.foreign === true;
  const [answers, setAnswers] = useState<
      Record<string, Record<string, string>>
    >({}),
    [text, setText] = useState(localDrafts.get(draftKey) ?? r.draft),
    [pending, setPending] = useState(false),
    [confirm, setConfirm] = useState(""),
    [atBottom, setAtBottom] = useState(true),
    [permissionPending, setPermissionPending] = useState<string | null>(null);
  const viewport = useRef<HTMLDivElement>(null),
    content = useRef<HTMLDivElement>(null),
    editor = useRef<HTMLTextAreaElement>(null),
    following = useRef(true),
    composition = useRef(false),
    currentText = useRef(text),
    savedText = useRef(r.draft),
    performRef = useRef(perform),
    timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined),
    generation = useRef(0),
    mounted = useRef(true);
  performRef.current = perform;
  currentText.current = text;
  async function persistLocalDraft(value: string) {
    const saved = await persistDraft(
      draftKey,
      member.id,
      sessionID,
      value,
      performRef.current,
    );
    if (saved) {
      forgetDraft(draftKey, value);
      if (currentText.current === value) savedText.current = value;
    }
    return saved;
  }
  const allowed = (type: string) => r.actions?.includes(type) ?? false;
  const entries =
    r.chat ??
    r.messages
      .filter((m) => m.sessionID === sessionID)
      .map((m) => ({ id: m.id, kind: "message", message: m }) as ChatEntry);
  const positionKey = draftKey;
  useLayoutEffect(() => {
    const element = viewport.current;
    if (!element) return;
    const saved = positions.get(positionKey);
    following.current = saved?.following ?? true;
    element.scrollTop = following.current
      ? element.scrollHeight
      : (saved?.top ?? 0);
    setAtBottom(following.current);
    return () => {
      positions.set(positionKey, {
        top: element.scrollTop,
        following: following.current,
      });
    };
  }, [positionKey]);
  useLayoutEffect(() => {
    const element = viewport.current,
      body = content.current;
    if (!element || !body) return;
    const observer = new ResizeObserver(() => {
      if (following.current) element.scrollTop = element.scrollHeight;
    });
    observer.observe(body);
    return () => observer.disconnect();
  }, []);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      clearTimeout(timer.current);
      if (currentText.current !== savedText.current) {
        void persistLocalDraft(currentText.current);
      }
    };
  }, [member.id]);
  useEffect(() => {
    if (
      !pending &&
      !draftQueues.has(draftKey) &&
      r.draft !== savedText.current &&
      currentText.current === savedText.current
    ) {
      clearTimeout(timer.current);
      timer.current = undefined;
      generation.current++;
      savedText.current = r.draft;
      currentText.current = r.draft;
      localDrafts.delete(draftKey);
      setText(r.draft);
    }
  }, [r.draft, pending]);
  useLayoutEffect(() => {
    const input = editor.current;
    if (input) {
      input.style.height = "auto";
      input.style.height = Math.min(input.scrollHeight, 180) + "px";
    }
  }, [text]);
  function changeText(value: string) {
    localDrafts.set(draftKey, value);
    generation.current++;
    setText(value);
    currentText.current = value;
    clearTimeout(timer.current);
    timer.current = setTimeout(() => {
      void persistLocalDraft(value);
    }, 600);
  }
  async function flush() {
    clearTimeout(timer.current);
    return await persistLocalDraft(currentText.current);
  }
  function toBottom() {
    following.current = true;
    setAtBottom(true);
    if (viewport.current)
      viewport.current.scrollTop = viewport.current.scrollHeight;
  }
  async function send() {
    if (pending || foreign || !allowed("send") || !currentText.current.trim())
      return;
    const value = currentText.current,
      version = generation.current;
    setPending(true);
    try {
      if (!(await flush())) return;
      const response = await performRef.current({
        type: "send",
        id: member.id,
        sessionID,
        text: value,
      });
      if (response) {
        if (version === generation.current) {
          currentText.current = "";
          savedText.current = "";
          localDrafts.delete(draftKey);
          if (mounted.current) setText("");
        } else {
          await persistLocalDraft(currentText.current);
        }
        toBottom();
      }
    } finally {
      if (mounted.current) setPending(false);
    }
  }
  const approvals = viewingActive ? Object.entries(r.permissions) : [];
  return (
    <div className="conversation chat-workspace">
      <div className="chat-header">
        <div className="chat-identity">
          <span className="avatar small-avatar">
            <MessageSquare size={18} />
          </span>
          <div>
            <strong>{member.name}</strong>
            <div className="chat-meta">
              {member.identity.role} · {member.backend.toUpperCase()}
              <span className={r.connected ? "online-dot" : "offline-dot"} />
              {r.status}
            </div>
          </div>
        </div>
        <div className="chat-header-actions">
          <details className="more-menu">
            <summary aria-label="更多会话操作">
              <MoreHorizontal size={19} />
            </summary>
            <div>
              <div className="menu-context" title={member.directory}>
                {member.connection ?? member.host}
                <br />
                {member.directory}
              </div>
              <button
                disabled={!allowed("connect")}
                onClick={() => void perform({ type: "connect", id: member.id })}
              >
                连接成员
              </button>
              <button
                disabled={!allowed("disconnect")}
                onClick={() =>
                  void perform({ type: "disconnect", id: member.id })
                }
              >
                暂离连接
              </button>
              {onEdit && (
                <button disabled={!allowed("edit")} onClick={onEdit}>
                  编辑成员
                </button>
              )}
              <button
                disabled={!allowed("stop-instance")}
                onClick={() =>
                  void perform({ type: "stop-instance", id: member.id })
                }
              >
                停止远端实例
              </button>
              {onDelete && (
                <button disabled={!allowed("delete-member")} onClick={onDelete}>
                  删除成员
                </button>
              )}
            </div>
          </details>
        </div>
      </div>
      <div className="chat-context-strip">
        <span>
          {member.identity.projectID ? "项目会话" : "个人会话"}
          {sessionID ? " · " + sessionID.slice(0, 10) : " · 尚未开始"}
        </span>
        <span title={member.directory}>{member.directory}</span>
      </div>
      {foreign && (
        <div className="viewing-history foreign-session">
          <span>此会话属于旧执行环境，历史可查看，不能继续发送。</span>
          <button
            disabled={!allowed("new-session")}
            onClick={() => void perform({ type: "new-session", id: member.id })}
          >
            新建会话
          </button>
        </div>
      )}
      {!viewingActive && !foreign && (
        <div className="viewing-history">
          <span>
            {r.running || r.busy
              ? "其他会话正在执行，浏览历史不会打断任务。"
              : "正在查看历史，发送消息时将恢复此会话。"}
          </span>
          {r.sessionID && (
            <button
              onClick={() =>
                void perform({
                  type: "open-session",
                  id: member.id,
                  sessionID: r.sessionID,
                })
              }
            >
              返回{r.running || r.busy ? "执行" : "最近使用的"}会话
            </button>
          )}
        </div>
      )}
      {r.error && (
        <details className="chat-error">
          <summary>
            <AlertCircle size={15} />
            连接或任务需要处理<span>查看详情</span>
          </summary>
          <pre>{r.error}</pre>
        </details>
      )}
      {viewingActive && r.uncertain && (
        <div className="confirm-outcome">
          <span>上次任务结果待确认，请核实后记录证据。</span>
          <input
            value={confirm}
            onChange={(e) => setConfirm(e.target.value)}
            placeholder="核实结果与证据"
          />
          <button
            disabled={!allowed("confirm-outcome")}
            onClick={() =>
              void perform({
                type: "confirm-outcome",
                id: member.id,
                text: confirm,
              })
            }
          >
            确认已核实
          </button>
        </div>
      )}
      <div className="chat-transcript">
        <div
          className="messages"
          ref={viewport}
          tabIndex={0}
          aria-label="对话记录"
          onScroll={() => {
            const element = viewport.current;
            if (!element) return;
            following.current =
              element.scrollHeight - element.clientHeight - element.scrollTop <
              48;
            setAtBottom(following.current);
            positions.set(positionKey, {
              top: element.scrollTop,
              following: following.current,
            });
          }}
        >
          <div className="chat-column" ref={content}>
            {entries.length === 0 && (
              <div className="chat-empty">
                <span className="empty-mark">
                  <MessageSquare size={30} />
                </span>
                <h2>和 {member.name} 开始协作</h2>
                <p>
                  {member.identity.specialty ||
                    "描述目标、提出问题，或一起梳理下一步。"}
                </p>
                <small>任务在远端执行，权限申请由你确认。</small>
              </div>
            )}
            {entries.map((entry) =>
              entry.kind === "activity" ? (
                <Activity key={entry.id} entry={entry} />
              ) : (
                entry.message && (
                  <article
                    key={entry.id}
                    className={`message ${entry.message.role}`}
                  >
                    <div className="message-label">
                      {entry.message.role === "user"
                        ? "你"
                        : entry.message.role === "assistant"
                          ? member.name
                          : "系统"}
                    </div>
                    {entry.message.role === "assistant" ? (
                      <Markdown text={entry.message.text} />
                    ) : (
                      <div className="message-text">{entry.message.text}</div>
                    )}
                    <div className="message-actions">
                      <CopyButton text={entry.message.text} />
                    </div>
                  </article>
                )
              ),
            )}
            {viewingActive && (r.running || r.busy) && (
              <div className="chat-running" role="status">
                <LoaderCircle className="spin" size={15} />
                {approvals.length ? "等待你的确认" : r.status}
              </div>
            )}
          </div>
        </div>
        {!atBottom && (
          <button className="return-bottom" onClick={toBottom}>
            <ArrowDown size={15} />
            回到最新消息
          </button>
        )}
      </div>
      <div className="chat-dock">
        {approvals.length > 0 ? (
          <div className="approval-list">
            {approvals.map(([key, p]) => (
              <section className="approval-card" key={key}>
                <div className="approval-heading">
                  <span className="approval-icon">
                    <AlertCircle size={19} />
                  </span>
                  <div>
                    <strong>{p.presentation?.title ?? "需要你的确认"}</strong>
                    <p>{p.presentation?.reason ?? "核对操作后选择。"}</p>
                  </div>
                </div>
                {p.presentation?.command && (
                  <pre className="command-code">{p.presentation.command}</pre>
                )}
                {p.presentation?.files?.map((file) => (
                  <code className="approval-file" key={file}>
                    {file}
                  </code>
                ))}
                {p.params.questions?.map((q) => (
                  <label className="field" key={q.id}>
                    <span>{q.question}</span>
                    <input
                      value={answers[key]?.[q.id] ?? ""}
                      onChange={(e) =>
                        setAnswers({
                          ...answers,
                          [key]: { ...answers[key], [q.id]: e.target.value },
                        })
                      }
                    />
                  </label>
                ))}
                <details className="raw-details">
                  <summary>操作详情</summary>
                  <pre>{JSON.stringify(p.params, null, 2)}</pre>
                </details>
                <div className="approval-actions">
                  {p.choices?.map((choice) => (
                    <button
                      key={choice.optionId}
                      disabled={permissionPending !== null}
                      onClick={async () => {
                        setPermissionPending(key);
                        try {
                          await perform({
                            type: "permission",
                            id: member.id,
                            contextID: key,
                            optionID: choice.optionId,
                            answers: answers[key] ?? {},
                          });
                        } finally {
                          if (mounted.current) setPermissionPending(null);
                        }
                      }}
                    >
                      {choice.name}
                    </button>
                  ))}
                </div>
              </section>
            ))}
          </div>
        ) : (
          <div className="composer">
            <textarea
              ref={editor}
              aria-label={`给 ${member.name} 发送消息`}
              value={text}
              disabled={pending}
              placeholder={
                foreign
                  ? "旧环境会话不可发送，请新建会话"
                  : r.running
                    ? "可以先写下下一条消息…"
                    : `给 ${member.name} 发送消息…`
              }
              onChange={(e) => changeText(e.target.value)}
              onCompositionStart={() => {
                composition.current = true;
              }}
              onCompositionEnd={() => {
                composition.current = false;
              }}
              onKeyDown={(e) => {
                if (
                  e.key === "Enter" &&
                  !e.shiftKey &&
                  !e.metaKey &&
                  !e.ctrlKey &&
                  !composition.current &&
                  !e.nativeEvent.isComposing
                ) {
                  e.preventDefault();
                  void send();
                }
              }}
            />
            <div className="composer-bottom">
              <span>
                {member.backend.toUpperCase()}
                <span className="composer-shortcut">
                  {" "}
                  · Enter 发送 / Shift+Enter 换行
                </span>
              </span>
              <div className="composer-controls">
                {viewingActive && (r.running || r.busy) && (
                  <button
                    className="stop-task"
                    disabled={!allowed("cancel")}
                    title="停止当前任务"
                    onClick={() =>
                      void perform({ type: "cancel", id: member.id })
                    }
                  >
                    <Square size={13} />
                    停止
                  </button>
                )}
                <button
                  className="send"
                  disabled={
                    pending || foreign || !allowed("send") || !text.trim()
                  }
                  aria-label="发送消息"
                  onClick={() => void send()}
                >
                  {pending ? (
                    <LoaderCircle className="spin" size={18} />
                  ) : (
                    <ArrowUp size={19} />
                  )}
                </button>
              </div>
            </div>
          </div>
        )}
        {approvals.length > 0 && (
          <div className="approval-footer">
            <span>批准只作用于对应请求，未操作不会自动放行。</span>
            <button
              disabled={!allowed("cancel")}
              onClick={() => void perform({ type: "cancel", id: member.id })}
            >
              <Square size={12} />
              停止任务
            </button>
          </div>
        )}
      </div>
    </div>
  );
}
