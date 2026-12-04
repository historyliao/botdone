import { useEffect, useRef, useState } from "react";
import { ArrowUp, MessageSquare, MoreHorizontal } from "lucide-react";
import type { Member, Runtime } from "./types";
type Command = Record<string, unknown>;
export function Conversation({
  member,
  runtime: r,
  perform,
}: {
  member: Member;
  runtime: Runtime;
  perform: (c: Command) => Promise<{ result: unknown } | undefined>;
}) {
  const [answers, setAnswers] = useState<
    Record<string, Record<string, string>>
  >({});
  const [text, setText] = useState(r.draft),
    [pending, setPending] = useState(false),
    [sessions, setSessions] = useState<
      { id: string; title?: string; name?: string; preview?: string }[]
    >([]),
    [confirm, setConfirm] = useState("");
  const allowed = (type: string) => r.actions?.includes(type) ?? false;
  const end = useRef<HTMLDivElement>(null),
    composition = useRef(false);
  useEffect(() => {
    end.current?.scrollIntoView({ behavior: "smooth", block: "end" });
  }, [r.messages.length, r.messages.at(-1)?.text]);
  useEffect(() => {
    const timer = setTimeout(() => {
      if (text !== r.draft)
        void perform({ type: "draft", id: member.id, text });
    }, 700);
    return () => clearTimeout(timer);
  }, [text]);
  async function send() {
    if (pending || !allowed("send") || !text.trim()) return;
    setPending(true);
    try {
      if (await perform({ type: "send", id: member.id, text })) setText("");
    } finally {
      setPending(false);
    }
  }
  return (
    <div className="conversation">
      <div className="conversation-head">
        <span className={r.connected ? "online-dot" : "offline-dot"} />
        <strong>{member.name}</strong>
        <span className="muted small">{r.status}</span>
        <div className="spacer" />
        <button
          disabled={!allowed("connect")}
          onClick={() => void perform({ type: "connect", id: member.id })}
        >
          连接
        </button>
        <button
          disabled={!allowed("disconnect")}
          onClick={() => void perform({ type: "disconnect", id: member.id })}
        >
          暂离
        </button>
        <button
          disabled={!allowed("cancel")}
          onClick={() => void perform({ type: "cancel", id: member.id })}
        >
          停止任务
        </button>
        <details className="more-menu">
          <summary>
            <MoreHorizontal size={18} />
          </summary>
          <div>
            <button
              onClick={() =>
                void perform({ type: "new-session", id: member.id })
              }
            >
              新建会话
            </button>
            <button
              onClick={() =>
                void perform({ type: "sessions", id: member.id }).then((v) => {
                  if (v) {
                    const data = v.result as {
                      sessions?: typeof sessions;
                      data?: typeof sessions;
                    };
                    setSessions(data.sessions ?? data.data ?? []);
                  }
                })
              }
            >
              列出会话
            </button>
            <button
              onClick={() =>
                void perform({ type: "stop-instance", id: member.id })
              }
            >
              停止远端实例
            </button>
          </div>
        </details>
      </div>
      {!!sessions.length && (
        <div className="session-list">
          {sessions.map((s) => (
            <button
              key={s.id}
              onClick={() =>
                void perform({
                  type: "resume-session",
                  id: member.id,
                  sessionID: s.id,
                })
              }
            >
              {s.title || s.name || s.preview || s.id}
            </button>
          ))}
        </div>
      )}
      {r.error && <div className="hint warning">{r.error}</div>}
      {r.uncertain && (
        <div className="confirm-outcome">
          <span>上次任务结果待确认，请核实后记录证据。</span>
          <input
            value={confirm}
            onChange={(e) => setConfirm(e.target.value)}
            placeholder="核实结果与证据"
          />
          <button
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
      <div className="messages">
        {!r.messages.length && (
          <div className="chat-empty">
            <div className="avatar">
              <MessageSquare size={26} />
            </div>
            <h3>与 {member.name} 一起推进工作</h3>
            <p className="muted">
              {member.identity.specialty || "描述你的目标，开始这段协作。"}
            </p>
          </div>
        )}
        {r.messages
          .filter((m) => m.sessionID === r.sessionID || !m.sessionID)
          .map((m) => (
            <article key={m.id} className={`message ${m.role}`}>
              <div className="message-label">
                {m.role === "user"
                  ? "你"
                  : m.role === "assistant"
                    ? member.name
                    : m.role === "tool"
                      ? "工具执行"
                      : "系统"}
              </div>
              {m.kind === "tool" ? (
                <details>
                  <summary>查看执行详情</summary>
                  <pre>{m.text}</pre>
                </details>
              ) : (
                <div className="message-text">{m.text}</div>
              )}
            </article>
          ))}
        <div ref={end} />
      </div>
      {Object.entries(r.permissions).map(([key, p]) => (
        <div className="permission" key={key}>
          <strong>需要你的确认</strong>
          <span className="small">{p.method}</span>
          <pre>{JSON.stringify(p.params, null, 2)}</pre>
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
          <div className="wrap">
            {(p.choices ?? []).map((o) => (
              <button
                key={o.optionId}
                onClick={() =>
                  void perform({
                    type: "permission",
                    id: member.id,
                    contextID: key,
                    optionID: o.optionId,
                    answers: answers[key] ?? {},
                  })
                }
              >
                {o.name}
              </button>
            ))}
          </div>
        </div>
      ))}
      <div className="composer">
        <textarea
          value={text}
          placeholder={`给 ${member.name} 发送消息…`}
          onChange={(e) => setText(e.target.value)}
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
            {member.backend.toUpperCase()} · Enter 发送 / Shift+Enter 换行
          </span>
          <button
            className="send"
            disabled={pending || !allowed("send")}
            title="发送"
            onClick={() => void send()}
          >
            <ArrowUp size={19} />
          </button>
        </div>
      </div>
    </div>
  );
}
