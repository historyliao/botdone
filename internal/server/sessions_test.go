package server

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func seedSessions(t *testing.T, a *App, m Member) {
	t.Helper()
	if e := a.updateRuntime(m.ID, func(r *Runtime) {
		r.SessionID = "b"
		r.Messages = []Message{
			{"u-a", "user", "实现登录", "text", "a", "2026-12-01T00:00:00Z"},
			{"a-a", "assistant", "A 的回复", "text", "a", "2026-12-01T00:01:00Z"},
			{"u-b", "user", "检查测试", "text", "b", "2026-12-02T00:00:00Z"},
			{"a-b", "assistant", "B 的回复", "text", "b", "2026-12-02T00:01:00Z"},
		}
	}); e != nil {
		t.Fatal(e)
	}
}
func TestSessionHistoryOfflineIsolationDraftsAndRestart(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	other := testMember(t, a, "worker")
	seedSessions(t, a, m)
	if _, e := a.Action(Action{Type: "draft", ID: m.ID, SessionID: "b", Text: "B 草稿"}); e != nil {
		t.Fatal(e)
	}
	a.updateRuntime(m.ID, func(r *Runtime) {
		r.Running = true
		r.Permissions["approval"] = Object{"method": "session/request_permission", "params": Object{"sessionId": "b"}}
	})
	before := a.Snapshot().Runtimes[m.ID]
	if _, e := a.Action(Action{Type: "open-session", ID: m.ID, SessionID: "a"}); e != nil {
		t.Fatal(e)
	}
	r := a.Snapshot().Runtimes[m.ID]
	if !r.Running || r.SessionID != "b" || len(r.Permissions) != 1 || r.RunID != before.RunID || len(r.Messages) != len(before.Messages) || len(r.Chat) != 2 || r.Chat[0].Message.Text != "实现登录" || r.Draft != "" {
		t.Fatalf("history changed execution: %+v", r)
	}
	if _, e := a.Action(Action{Type: "send", ID: m.ID, Text: "blocked"}); e == nil {
		t.Fatal("history browsing bypassed task gate")
	}
	if _, e := a.Action(Action{Type: "draft", ID: m.ID, SessionID: "a", Text: "A 草稿"}); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "draft", ID: m.ID, SessionID: "b", Text: "迟到的 B 草稿"}); e != nil {
		t.Fatal(e)
	}
	if a.Snapshot().Runtimes[m.ID].Draft != "A 草稿" {
		t.Fatal("late draft overwrote selected session")
	}
	beforeState := string(encoded(a.Snapshot()))
	if _, e := a.Action(Action{Type: "open-session", ID: other.ID, SessionID: "a"}); e == nil {
		t.Fatal("cross-member history accepted")
	}
	if string(encoded(a.Snapshot())) != beforeState {
		t.Fatal("rejected selection changed state")
	}
	a.updateRuntime(m.ID, func(r *Runtime) { r.Running = false })
	path := a.config.Database
	a.Close()
	a.store = nil
	b, e := Open(Config{Database: path})
	if e != nil {
		t.Fatal(e)
	}
	defer b.Close()
	r = b.Snapshot().Runtimes[m.ID]
	if len(r.Sessions) != 2 || r.Sessions[0].ID != "b" || r.Sessions[0].Title != "检查测试" || viewedSession(r) != "a" || r.Draft != "A 草稿" {
		t.Fatal(r)
	}
	if _, e = b.Action(Action{Type: "open-session", ID: m.ID, SessionID: "b"}); e != nil {
		t.Fatal(e)
	}
	if b.Snapshot().Runtimes[m.ID].Draft != "迟到的 B 草稿" {
		t.Fatal("draft not persisted")
	}
	if _, e = b.Action(Action{Type: "sessions", ID: m.ID}); e != nil {
		t.Fatal(e)
	}
}
func TestExecutionEnvironmentChangeResetsSessionButKeepsHistory(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	seedSessions(t, a, m)
	if _, e := a.Action(Action{Type: "draft", ID: m.ID, SessionID: "b", Text: "B 草稿"}); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "draft", ID: m.ID, SessionID: "a", Text: "A 草稿"}); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "open-session", ID: m.ID, SessionID: "a"}); e != nil {
		t.Fatal(e)
	}
	m = a.Snapshot().Members[m.ID]
	m.LastDshSessionID = "b"
	if _, e := a.Action(Action{Type: "save-member", Member: m}); e != nil {
		t.Fatal(e)
	}
	r := a.Snapshot().Runtimes[m.ID]
	if r.SessionID != "b" || viewedSession(r) != "a" || r.Draft != "A 草稿" {
		t.Fatal("unchanged environment reset the active session")
	}
	keyChanged := m
	keyChanged.IdentityFile = "/keys/other"
	if _, e := a.Action(Action{Type: "save-member", Member: keyChanged}); e != nil {
		t.Fatal(e)
	}
	r = a.Snapshot().Runtimes[m.ID]
	if r.SessionID != "b" || viewedSession(r) != "a" || r.Draft != "A 草稿" {
		t.Fatal("identity file change reset the active session")
	}
	m = a.Snapshot().Members[m.ID]

	changed := m
	changed.Backend = "codex"
	changed.Connection = ""
	changed.Host = "new-host"
	changed.Directory = "/new-work"
	changed.LastThreadID = "old-thread"
	changed.LastDshSessionID = "b"
	if _, e := a.Action(Action{Type: "save-member", Member: changed}); e != nil {
		t.Fatal(e)
	}
	r = a.Snapshot().Runtimes[m.ID]
	saved := a.Snapshot().Members[m.ID]
	if r.SessionID != "" || r.ViewedSessionID != "" || r.Draft != "" {
		t.Fatalf("old environment session remained active: %+v", r)
	}
	if saved.LastThreadID != "" || saved.LastDshSessionID != "" {
		t.Fatalf("old environment resume targets were kept: %+v", saved)
	}
	if len(r.Sessions) != 2 {
		t.Fatalf("history was discarded: %+v", r.Sessions)
	}
	drafts := map[string]string{}
	for _, session := range r.Sessions {
		drafts[session.ID] = session.Draft
		if session.Environment == "" {
			t.Fatalf("old session lost its environment owner: %+v", session)
		}
	}
	if drafts["a"] != "A 草稿" || drafts["b"] != "B 草稿" {
		t.Fatalf("session draft was discarded: %+v", r.Sessions)
	}
	if _, e := a.Action(Action{Type: "resume-session", ID: m.ID, SessionID: "a"}); e == nil || !strings.Contains(e.Error(), "旧执行环境") {
		t.Fatalf("old environment session was resumable: %v", e)
	}
	if _, e := a.Action(Action{Type: "resume-session", ID: m.ID, SessionID: "missing"}); e == nil || !strings.Contains(e.Error(), "不属于该成员") {
		t.Fatalf("unknown session was resumable: %v", e)
	}
	if _, e := a.Action(Action{Type: "send", ID: m.ID, SessionID: "a", Text: "继续旧会话"}); e == nil || !strings.Contains(e.Error(), "旧执行环境") {
		t.Fatalf("old environment session accepted a prompt: %v", e)
	}
}
func TestSessionEnvironmentTaggingAndRestart(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	seedSessions(t, a, m)
	owner := a.Snapshot().Members[m.ID].environment().key()
	for _, session := range a.Snapshot().Runtimes[m.ID].Sessions {
		if session.Environment != owner {
			t.Fatalf("new session was not tagged with its environment: %+v", session)
		}
	}
	changed := a.Snapshot().Members[m.ID]
	changed.Host = "new-host"
	changed.Connection = ""
	if _, e := a.Action(Action{Type: "save-member", Member: changed}); e != nil {
		t.Fatal(e)
	}
	path := a.config.Database
	a.Close()
	a.store = nil
	b, e := Open(Config{Database: path})
	if e != nil {
		t.Fatal(e)
	}
	defer b.Close()
	saved := b.Snapshot()
	for _, session := range saved.Runtimes[m.ID].Sessions {
		if session.Environment == "" || session.Environment == saved.Members[m.ID].environment().key() {
			t.Fatalf("old session lost its environment after restart: %+v", session)
		}
	}
	if _, e := b.Action(Action{Type: "resume-session", ID: m.ID, SessionID: "a"}); e == nil || !strings.Contains(e.Error(), "旧执行环境") {
		t.Fatalf("old environment session was resumable after restart: %v", e)
	}
}
func TestEnvironmentChangeKeepsUnattachedDraftAndClearsPermissions(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	if _, e := a.Action(Action{Type: "draft", ID: m.ID, Text: "未发送草稿"}); e != nil {
		t.Fatal(e)
	}
	if e := a.updateRuntime(m.ID, func(r *Runtime) {
		r.Permissions["approval"] = Object{"method": "session/request_permission"}
	}); e != nil {
		t.Fatal(e)
	}
	changed := a.Snapshot().Members[m.ID]
	changed.Host = "new-host"
	changed.Connection = ""
	if _, e := a.Action(Action{Type: "save-member", Member: changed}); e != nil {
		t.Fatal(e)
	}
	r := a.Snapshot().Runtimes[m.ID]
	if r.Draft != "未发送草稿" {
		t.Fatalf("unattached draft was discarded: %+v", r)
	}
	if len(r.Permissions) != 0 {
		t.Fatalf("old environment permissions were kept: %+v", r.Permissions)
	}
}
func TestLegacySessionCatalogAndUnassignedMessages(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	a.mutate(func(s *State) error {
		r := s.Runtimes[m.ID]
		r.SessionID = "legacy"
		r.Draft = "legacy draft"
		r.Messages = []Message{{"old", "user", "原有消息", "text", "", now()}}
		s.Runtimes[m.ID] = r
		return nil
	})
	path := a.config.Database
	a.Close()
	a.store = nil
	b, e := Open(Config{Database: path})
	if e != nil {
		t.Fatal(e)
	}
	defer b.Close()
	r := b.Snapshot().Runtimes[m.ID]
	if len(r.Sessions) != 1 || r.Sessions[0].ID != "legacy" || r.Sessions[0].Draft != "legacy draft" || r.Messages[0].SessionID != "legacy" || len(r.Chat) != 1 {
		t.Fatal(r)
	}
}
func fakeSessionPeer(t *testing.T, a *App, m Member, handle func(Object) (Object, error)) {
	t.Helper()
	upgrader := websocket.Upgrader{}
	service := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		conn, e := upgrader.Upgrade(w, req, nil)
		if e != nil {
			return
		}
		defer conn.Close()
		for {
			var request Object
			if conn.ReadJSON(&request) != nil {
				return
			}
			message := obj(obj(request["params"])["message"])
			result, e := handle(message)
			response := Object{"id": request["id"], "result": Object{"result": result}}
			if e != nil {
				response["result"] = Object{"error": Object{"message": e.Error()}}
			}
			if conn.WriteJSON(response) != nil {
				return
			}
		}
	}))
	t.Cleanup(service.Close)
	conn, _, e := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(service.URL, "http"), nil)
	if e != nil {
		t.Fatal(e)
	}
	p := &remote{app: a, key: m.ID, pending: map[string]chan response{}, ready: make(chan struct{}), done: make(chan struct{}), conn: conn, run: "test-run", initial: Object{"agentCapabilities": Object{"sessionCapabilities": Object{"resume": Object{}, "close": Object{}}}}}
	close(p.ready)
	a.mu.Lock()
	a.peers[m.ID] = p
	a.mu.Unlock()
	a.updateRuntime(m.ID, func(r *Runtime) { r.RunID = p.run; r.Connected = true })
	a.launch(p.read)
	t.Cleanup(func() { a.cancel(); p.close() })
}
func waitSession(t *testing.T, a *App, key string, check func(Runtime) bool) Runtime {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; {
		r := a.Snapshot().Runtimes[key]
		if check(r) {
			return r
		}
		if time.Now().After(deadline) {
			t.Fatalf("timeout: %+v", r)
		}
		time.Sleep(10 * time.Millisecond)
	}
}
func TestSessionSendResumesTargetAndDoesNotPromptOnFailure(t *testing.T) {
	for _, backend := range []string{"codex", "dsh"} {
		for _, fail := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/fail=%v", backend, fail), func(t *testing.T) {
				a := testApp(t)
				m := testMember(t, a, "worker")
				m.Backend = backend
				if _, e := a.Action(Action{Type: "save-member", Member: m}); e != nil {
					t.Fatal(e)
				}
				seedSessions(t, a, m)
				var mu sync.Mutex
				calls := []string{}
				fakeSessionPeer(t, a, m, func(message Object) (Object, error) {
					mu.Lock()
					defer mu.Unlock()
					method := str(message["method"])
					calls = append(calls, method)
					params := obj(message["params"])
					if method == "thread/resume" || method == "session/resume" {
						if str(params["threadId"]) != "a" && str(params["sessionId"]) != "a" {
							t.Error("wrong resume target")
						}
						if fail {
							return nil, fmt.Errorf("cannot resume")
						}
						return Object{"thread": Object{"id": "a"}, "sessionId": "a"}, nil
					}
					if method == "turn/start" || method == "session/prompt" {
						if str(params["threadId"]) != "a" && str(params["sessionId"]) != "a" {
							t.Error("prompt sent to wrong context")
						}
						return Object{"turn": Object{"id": "turn"}, "stopReason": "end_turn"}, nil
					}
					return Object{}, nil
				})
				if _, e := a.Action(Action{Type: "open-session", ID: m.ID, SessionID: "a"}); e != nil {
					t.Fatal(e)
				}
				mu.Lock()
				n := len(calls)
				mu.Unlock()
				if n != 0 {
					t.Fatal("browsing made remote call")
				}
				if _, e := a.Action(Action{Type: "send", ID: m.ID, SessionID: "a", Text: "继续 A"}); e != nil {
					t.Fatal(e)
				}
				r := waitSession(t, a, m.ID, func(r Runtime) bool { return !r.Busy && !r.Submitted })
				mu.Lock()
				snapshot := append([]string(nil), calls...)
				mu.Unlock()
				if fail {
					for _, method := range snapshot {
						if method == "turn/start" || method == "session/prompt" {
							t.Fatal("prompt sent after resume failure")
						}
					}
					if r.Draft != "继续 A" || r.Uncertain || r.Error != "cannot resume" || len(r.Messages) != 4 {
						t.Fatal(r)
					}
				} else {
					if r.SessionID != "a" || len(r.Messages) != 5 || r.Messages[4].SessionID != "a" {
						t.Fatal(r)
					}
					if backend == "dsh" && strings.Join(snapshot, ",") != "session/close,session/resume,session/prompt" {
						t.Fatal(snapshot)
					}
					if backend == "codex" && strings.Join(snapshot, ",") != "thread/resume,turn/start" {
						t.Fatal(snapshot)
					}
				}
				if _, e := json.Marshal(a.Snapshot()); e != nil {
					t.Fatal(e)
				}
			})
		}
	}
}

func TestNewSessionsAndFirstMessageBinding(t *testing.T) {
	for _, backend := range []string{"codex", "dsh"} {
		t.Run(backend, func(t *testing.T) {
			a := testApp(t)
			m := testMember(t, a, "worker")
			m.Backend = backend
			if _, e := a.Action(Action{Type: "save-member", Member: m}); e != nil {
				t.Fatal(e)
			}
			count := 0
			fakeSessionPeer(t, a, m, func(message Object) (Object, error) {
				switch str(message["method"]) {
				case "thread/start", "session/new":
					count++
					key := fmt.Sprintf("new-%d", count)
					return Object{"thread": Object{"id": key}, "sessionId": key}, nil
				case "turn/start", "session/prompt":
					return Object{"turn": Object{"id": "turn"}, "stopReason": "end_turn"}, nil
				}
				return Object{}, nil
			})
			if _, e := a.Action(Action{Type: "send", ID: m.ID, Text: "第一条消息"}); e != nil {
				t.Fatal(e)
			}
			r := waitSession(t, a, m.ID, func(r Runtime) bool { return !r.Busy && !r.Submitted })
			if len(r.Messages) != 1 || r.Messages[0].SessionID != "new-1" || len(r.Sessions) != 1 || r.Sessions[0].Title != "第一条消息" {
				t.Fatal(r)
			}
			a.updateRuntime(m.ID, func(r *Runtime) { r.Running = false })
			if _, e := a.Action(Action{Type: "draft", ID: m.ID, SessionID: "new-1", Text: "旧会话草稿"}); e != nil {
				t.Fatal(e)
			}
			if _, e := a.Action(Action{Type: "new-session", ID: m.ID}); e != nil {
				t.Fatal(e)
			}
			r = a.Snapshot().Runtimes[m.ID]
			if len(r.Sessions) != 2 || viewedSession(r) != "new-2" || r.Draft != "" {
				t.Fatal(r)
			}
			if _, e := a.Action(Action{Type: "open-session", ID: m.ID, SessionID: "new-1"}); e != nil {
				t.Fatal(e)
			}
			r = a.Snapshot().Runtimes[m.ID]
			if r.Draft != "旧会话草稿" || len(r.Chat) != 1 || r.Chat[0].Message.Text != "第一条消息" {
				t.Fatal(r)
			}
		})
	}
}

func TestReplayedSessionMessagesDoNotChangeActiveTask(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	seedSessions(t, a, m)
	a.updateRuntime(m.ID, func(r *Runtime) { r.RunID = "run"; r.Running = true })
	event := func(seq int, message Object) error {
		return a.remoteEvent(m.ID, Object{"method": "bots/event", "params": Object{"runId": "run", "seq": float64(seq), "message": message}})
	}
	if e := event(1, Object{"method": "session/update", "params": Object{"sessionId": "a", "update": Object{"sessionUpdate": "agent_message_chunk", "messageId": "replay", "content": Object{"text": "迟到的 A 消息"}}}}); e != nil {
		t.Fatal(e)
	}
	if e := event(2, Object{"method": "turn/completed", "params": Object{"threadId": "a", "turn": Object{"items": []any{Object{"id": "replay-complete", "type": "agentMessage", "text": "A 已完成"}}}}}); e != nil {
		t.Fatal(e)
	}
	r := a.Snapshot().Runtimes[m.ID]
	if r.SessionID != "b" || !r.Running || len(r.Chat) != 2 || r.Messages[4].SessionID != "a" || r.Messages[5].SessionID != "a" {
		t.Fatal(r)
	}
}
