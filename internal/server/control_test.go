package server

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"github.com/gorilla/websocket"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestMain(m *testing.M) {
	original := memberIdentity
	memberIdentity = func(m Member) string { return rawEnvironmentIdentity(m) }
	code := m.Run()
	memberIdentity = original
	os.Exit(code)
}
func testApp(t *testing.T) *App {
	t.Helper()
	a, e := Open(Config{Database: filepath.Join(t.TempDir(), "server.sqlite")})
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() {
		if a.store != nil {
			a.Close()
		}
	})
	return a
}
func testMember(t *testing.T, a *App, role string) Member {
	t.Helper()
	m := Member{Name: role, Host: "example", Backend: "dsh", CodexPath: "codex", DshPath: "dsh", DshProfile: "acp", Directory: "/work", Identity: Identity{Role: role}}
	result, e := a.Action(Action{Type: "save-member", Member: m})
	if e != nil {
		t.Fatal(e)
	}
	return a.Snapshot().Members[result.(string)]
}
func createProject(t *testing.T, a *App, manager, worker Member) Project {
	t.Helper()
	result, e := a.Action(Action{Type: "create-project", Project: Project{Name: "Project", Goal: "Goal", Acceptance: "Evidence", Directory: "/project", ManagerID: manager.ID}, Workers: []string{worker.ID}})
	if e != nil {
		t.Fatal(e)
	}
	return a.Snapshot().Projects[result.(string)]
}
func TestBusinessRulesAndAtomicRollback(t *testing.T) {
	a := testApp(t)
	manager := testMember(t, a, "manager")
	worker := testMember(t, a, "worker")
	if _, e := a.Action(Action{Type: "create-project", Project: Project{Name: "P", Goal: "G", Acceptance: "A", Directory: "/x", ManagerID: worker.ID}}); e == nil {
		t.Fatal("worker accepted as manager")
	}
	p := createProject(t, a, manager, worker)
	if len(p.Members) != 2 {
		t.Fatal(p)
	}
	for _, b := range p.Members {
		m := a.Snapshot().Members[b.RuntimeID]
		if m.ID == b.ID || m.Directory != "/project" || m.Identity.ProjectID != p.ID {
			t.Fatal("project runtime isolation lost")
		}
	}
	worker.Identity.Role = "manager"
	if _, e := a.Action(Action{Type: "save-member", Member: worker}); e == nil {
		t.Fatal("active project role changed")
	}
	if _, e := a.Action(Action{Type: "add-work", ProjectID: p.ID, Work: Work{Title: "Task", Detail: "Evidence", AssigneeID: manager.ID}}); e == nil {
		t.Fatal("manager accepted as worker")
	}
	if _, e := a.Action(Action{Type: "add-work", ProjectID: p.ID, Work: Work{Title: "Task", Detail: "Evidence", AssigneeID: worker.ID}}); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "project-status", ID: p.ID, Status: "completed"}); e == nil {
		t.Fatal("unaccepted project completed")
	}
	before := string(encoded(a.Snapshot()))
	if _, e := a.store.db.Exec("CREATE TRIGGER fail_insert BEFORE INSERT ON records BEGIN SELECT RAISE(ABORT,'test'); END"); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "draft", ID: manager.ID, Text: "must rollback"}); e == nil {
		t.Fatal("write failure ignored")
	}
	if string(encoded(a.Snapshot())) != before {
		t.Fatal("failed persistence changed memory")
	}
}
func TestEnvironmentAndGlobalDirectoryGate(t *testing.T) {
	a := testApp(t)
	manager := testMember(t, a, "manager")
	worker := testMember(t, a, "worker")
	other := testMember(t, a, "worker")
	other.Host = "another"
	other.Connection = ""
	if _, e := a.Action(Action{Type: "save-member", Member: other}); e != nil {
		t.Fatal(e)
	}
	before := len(a.Snapshot().Members)
	if _, e := a.Action(Action{Type: "create-project", Project: Project{Name: "P", Goal: "G", Acceptance: "A", Directory: "/p", ManagerID: manager.ID}, Workers: []string{worker.ID, other.ID}}); e == nil {
		t.Fatal("incompatible SSH accepted")
	}
	if len(a.Snapshot().Members) != before {
		t.Fatal("partial project runtimes persisted")
	}
	if e := a.updateRuntime(worker.ID, func(r *Runtime) { r.Running = true }); e != nil {
		t.Fatal(e)
	}
	s := a.Snapshot()
	if s.gate(manager) == nil {
		t.Fatal("shared directory admitted concurrent work")
	}
	if s.gate(other) != nil {
		t.Fatal("unrelated host blocked")
	}
}
func TestSharedDirectoryGateIgnoresIdentityFile(t *testing.T) {
	a := testApp(t)
	first := testMember(t, a, "worker")
	first.IdentityFile = "/keys/first"
	if _, e := a.Action(Action{Type: "save-member", Member: first}); e != nil {
		t.Fatal(e)
	}
	second := testMember(t, a, "worker")
	second.IdentityFile = "/keys/second"
	if _, e := a.Action(Action{Type: "save-member", Member: second}); e != nil {
		t.Fatal(e)
	}
	if e := a.updateRuntime(first.ID, func(r *Runtime) { r.Running = true }); e != nil {
		t.Fatal(e)
	}
	if e := a.Snapshot().gate(second); e == nil {
		t.Fatal("different identity files bypassed the shared-directory gate")
	}
}
func TestEventReplayAndRestartSafety(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	a.updateRuntime(m.ID, func(r *Runtime) { r.RunID = "run"; r.Running = true; r.Busy = true; r.Submitted = true })
	event := Object{"method": "bots/event", "params": Object{"runId": "run", "seq": float64(1), "message": Object{"method": "session/update", "params": Object{"update": Object{"sessionUpdate": "agent_message_chunk", "messageId": "m", "content": Object{"text": "hello"}}}}}}
	if e := a.remoteEvent(m.ID, event); e != nil {
		t.Fatal(e)
	}
	a.remoteEvent(m.ID, event)
	r := a.Snapshot().Runtimes[m.ID]
	if len(r.Messages) != 1 || r.Messages[0].Text != "hello" || r.Sequence != 1 {
		t.Fatal("duplicate event applied")
	}
	path := a.config.Database
	a.Close()
	a.store = nil
	reopened, e := Open(Config{Database: path})
	if e != nil {
		t.Fatal(e)
	}
	defer reopened.Close()
	r = reopened.Snapshot().Runtimes[m.ID]
	if !r.Uncertain || r.Running || r.Busy || r.Connected || r.Submitted {
		t.Fatal("restart replayed or confirmed an unknown task")
	}
}
func TestHTTPWithoutLoginPreservesOriginHostAndEvents(t *testing.T) {
	a := testApp(t)
	h := &HTTP{App: a}
	service := httptest.NewServer(h)
	defer service.Close()
	h.Origin = service.URL
	call := func(method, path, body, origin string) *http.Response {
		t.Helper()
		req, _ := http.NewRequest(method, service.URL+path, strings.NewReader(body))
		if origin != "" {
			req.Header.Set("Origin", origin)
		}
		r, e := http.DefaultClient.Do(req)
		if e != nil {
			t.Fatal(e)
		}
		return r
	}
	r := call("GET", "/api/state", "", "")
	r.Body.Close()
	if r.StatusCode != 200 || len(r.Cookies()) != 0 {
		t.Fatal("anonymous state request failed", r.StatusCode)
	}
	r = call("POST", "/api/auth", `{}`, service.URL)
	r.Body.Close()
	if r.StatusCode != 404 {
		t.Fatal("login endpoint still exists")
	}
	m := testMember(t, a, "worker")
	r = call("POST", "/api/actions", string(encoded(Action{Type: "draft", ID: m.ID, Text: "saved without login"})), service.URL)
	r.Body.Close()
	if r.StatusCode != 200 || a.Snapshot().Runtimes[m.ID].Draft != "saved without login" {
		t.Fatal("anonymous mutation failed")
	}
	r = call("POST", "/api/actions", `{"type":"draft"}`, "https://evil.test")
	r.Body.Close()
	if r.StatusCode != 403 {
		t.Fatal("cross-origin mutation accepted")
	}
	req, _ := http.NewRequest("GET", service.URL+"/api/state", nil)
	req.Host = "evil.test"
	r, e := http.DefaultClient.Do(req)
	if e != nil {
		t.Fatal(e)
	}
	r.Body.Close()
	if r.StatusCode != 403 {
		t.Fatal("invalid Host accepted")
	}
	u, _ := url.Parse(service.URL)
	u.Scheme = "ws"
	u.Path = "/api/events"
	conn, _, e := websocket.DefaultDialer.Dial(u.String(), http.Header{"Origin": []string{service.URL}})
	if e != nil {
		t.Fatal(e)
	}
	defer conn.Close()
	conn.SetReadDeadline(time.Now().Add(time.Second))
	var message Object
	if e = conn.ReadJSON(&message); e != nil || message["type"] != "invalidate" {
		t.Fatal(message, e)
	}
	denied, response, e := websocket.DefaultDialer.Dial(u.String(), http.Header{"Origin": []string{"https://evil.test"}})
	if denied != nil {
		denied.Close()
	}
	if response != nil {
		response.Body.Close()
	}
	if e == nil {
		t.Fatal("cross-origin websocket accepted")
	}
}

func TestLegacyImportPreservesIDsHistoryAndSource(t *testing.T) {
	dir := t.TempDir()
	legacy := filepath.Join(dir, "legacy.sqlite")
	db, e := sql.Open("sqlite", legacy)
	if e != nil {
		t.Fatal(e)
	}
	defer db.Close()
	for _, q := range []string{"PRAGMA user_version=6", "CREATE TABLE bots(id,name,host,user,port,identity_file,codex_path,directory,backend,dsh_path,dsh_profile,last_thread_id,last_dsh_session_id,metadata,daemon_url)", "CREATE TABLE project_records(payload)", "CREATE TABLE runtime_cache(bot_id,payload)"} {
		if _, e = db.Exec(q); e != nil {
			t.Fatal(e)
		}
	}
	key := id()
	_, e = db.Exec("INSERT INTO bots VALUES(?, 'Alice','host','','','','codex','/work','dsh','dsh','acp',NULL,'saved',?, '')", key, `{"role":"manager","specialty":"planning"}`)
	if e != nil {
		t.Fatal(e)
	}
	snapshot := `{"activeSessionID":"saved","sessions":{"saved":{"entries":[{"id":"old","kind":"agentMessage","text":"history"}]}},"wasConnected":true,"draft":"draft","taskUncertain":true,"supervisorRunID":"run","supervisorSequence":7}`
	db.Exec("INSERT INTO runtime_cache VALUES(?,?)", key, snapshot)
	a, e := Open(Config{Database: filepath.Join(dir, "new.sqlite"), Legacy: legacy})
	if e != nil {
		t.Fatal(e)
	}
	s := a.Snapshot()
	if s.Members[key].Name != "Alice" || len(s.Runtimes[key].Messages) != 1 || s.Runtimes[key].Messages[0].Text != "history" || s.Runtimes[key].SessionID != "saved" || !s.Runtimes[key].Uncertain {
		t.Fatal(s)
	}
	a.Close()
	var unchanged string
	if e = db.QueryRow("SELECT payload FROM runtime_cache").Scan(&unchanged); e != nil || unchanged != snapshot {
		t.Fatal("legacy database changed")
	}
	a, e = Open(Config{Database: filepath.Join(dir, "new.sqlite"), Legacy: legacy})
	if e != nil {
		t.Fatal(e)
	}
	defer a.Close()
	if len(a.Snapshot().Members) != 1 {
		t.Fatal("duplicate import")
	}
}
func TestRealDaemonConversationPermissionAndReconnect(t *testing.T) {
	binary := os.Getenv("BOTDONE_TEST_DAEMON")
	if binary == "" {
		t.Fatal("run make test-daemon to supply the actual daemon")
	}
	for _, backend := range []string{"dsh", "codex"} {
		t.Run(backend, func(t *testing.T) {
			root := t.TempDir()
			command := exec.Command(binary, "--root", root, "serve")
			command.Stdout = io.Discard
			diagnostic, e := os.CreateTemp(t.TempDir(), "daemon-log")
			if e != nil {
				t.Fatal(e)
			}
			defer diagnostic.Close()
			command.Stderr = diagnostic
			if e := command.Start(); e != nil {
				t.Fatal(e)
			}
			defer func() { command.Process.Signal(os.Interrupt); command.Wait() }()
			var ep endpoint
			for deadline := time.Now().Add(5 * time.Second); ; {
				var raw []byte
				_, e := os.Stat(filepath.Join(root, "run/endpoint.json"))
				if e == nil {
					raw, e = exec.Command(binary, "--root", root, "inspect").Output()
				}
				if e == nil && json.Unmarshal(raw, &ep) == nil {
					break
				}
				if time.Now().After(deadline) {
					raw, _ := os.ReadFile(diagnostic.Name())
					t.Fatalf("daemon not ready: %s", raw)
				}
				time.Sleep(30 * time.Millisecond)
			}
			a := testApp(t)
			m := testMember(t, a, "worker")
			fixture, e := filepath.Abs("../botdoned/testdata/acp_backend.py")
			if e != nil {
				t.Fatal(e)
			}
			wrapper := filepath.Join(t.TempDir(), "agent")
			if e = os.WriteFile(wrapper, []byte("#!/bin/sh\nexec python3 "+quote(fixture)+" \"$@\"\n"), 0700); e != nil {
				t.Fatal(e)
			}
			m.Backend = backend
			m.CodexPath = wrapper
			m.DshPath = wrapper
			m.Directory = t.TempDir()
			m.Host = "127.0.0.1"
			m.DaemonURL = ""
			if _, e = a.Action(Action{Type: "save-member", Member: m}); e != nil {
				t.Fatal(e)
			}
			attach := func() *remote {
				s := a.Snapshot()
				p := &remote{app: a, key: m.ID, pending: map[string]chan response{}, ready: make(chan struct{}), done: make(chan struct{})}
				a.mu.Lock()
				a.peers[m.ID] = p
				a.mu.Unlock()
				e := p.open(m, ep, s.Runtimes[m.ID])
				p.err = e
				close(p.ready)
				if e != nil {
					p.close()
					t.Fatal(e)
				}
				return p
			}
			p := attach()
			if _, e = a.Action(Action{Type: "send", ID: m.ID, Text: "hello"}); e != nil {
				t.Fatal(e)
			}
			wait := func(check func(Runtime) bool) Runtime {
				t.Helper()
				for deadline := time.Now().Add(5 * time.Second); ; {
					r := a.Snapshot().Runtimes[m.ID]
					if check(r) {
						return r
					}
					if time.Now().After(deadline) {
						t.Fatalf("timeout: %+v", r)
					}
					time.Sleep(20 * time.Millisecond)
				}
			}
			r := wait(func(r Runtime) bool { return len(r.Permissions) > 0 })
			oldRun := r.RunID
			if _, e = a.Action(Action{Type: "permission", ID: m.ID, ContextID: "old-context", OptionID: "once"}); e == nil {
				t.Fatal("stale approval accepted")
			}
			if _, e = a.Action(Action{Type: "disconnect", ID: m.ID}); e != nil {
				t.Fatal(e)
			}
			select {
			case <-p.done:
			case <-time.After(time.Second):
				t.Fatal("detach stuck")
			}
			for i := 0; i < 100; i++ {
				a.mu.Lock()
				exists := a.peers[m.ID] != nil
				a.mu.Unlock()
				if !exists {
					break
				}
				time.Sleep(10 * time.Millisecond)
			}
			attach()
			r = wait(func(r Runtime) bool { return len(r.Permissions) > 0 })
			if r.RunID != oldRun {
				t.Fatal("detach restarted execution")
			}
			for key := range r.Permissions {
				option := "once"
				if backend == "codex" {
					option = "accept"
				}
				if _, e = a.Action(Action{Type: "permission", ID: m.ID, ContextID: key, OptionID: option}); e != nil {
					t.Fatal(e)
				}
			}
			r = wait(func(r Runtime) bool { return !r.Running && !r.Busy && len(r.Permissions) == 0 })
			found := false
			for _, m := range r.Messages {
				found = found || strings.Contains(m.Text, "done")
			}
			if !found {
				t.Fatalf("reply missing: %+v", r.Messages)
			}
			log, e := os.ReadFile(filepath.Join(m.Directory, "executions"))
			if e != nil || string(log) != "executed\n" {
				t.Fatal(fmt.Sprint(string(log), e))
			}
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			a.mu.Lock()
			current := a.peers[m.ID]
			a.mu.Unlock()
			if current != nil {
				current.call(ctx, "bots/stop", Object{"lease": current.lease})
			}
		})
	}
}

func TestWorkLifecycleAndServerActionPresentation(t *testing.T) {
	a := testApp(t)
	manager := testMember(t, a, "manager")
	worker := testMember(t, a, "worker")
	p := createProject(t, a, manager, worker)
	if _, e := a.Action(Action{Type: "add-work", ProjectID: p.ID, Work: Work{Title: "Delivery", Detail: "Test evidence", AssigneeID: worker.ID}}); e != nil {
		t.Fatal(e)
	}
	p = a.Snapshot().Projects[p.ID]
	workID := p.Items[0].ID
	runtimeID := ""
	for _, b := range p.Members {
		if b.ID == worker.ID {
			runtimeID = b.RuntimeID
		}
	}
	if len(p.Items[0].Actions) != 1 || p.Items[0].Actions[0] != "dispatch" {
		t.Fatal("backend did not supply dispatch capability")
	}
	a.mutate(func(s *State) error {
		p := s.Projects[p.ID]
		p.Items[0].Status = "running"
		s.Projects[p.ID] = p
		r := s.Runtimes[runtimeID]
		r.Running = true
		r.Connected = true
		s.Runtimes[runtimeID] = r
		return nil
	})
	if _, e := a.Action(Action{Type: "review", ProjectID: p.ID, ID: workID, Accept: true, Text: "premature"}); e == nil {
		t.Fatal("running work accepted")
	}
	a.updateRuntime(runtimeID, func(r *Runtime) { r.Running = false; r.Connected = true })
	p = a.Snapshot().Projects[p.ID]
	if p.Items[0].Status != "review" {
		t.Fatal("completed work did not enter review")
	}
	if _, e := a.Action(Action{Type: "review", ProjectID: p.ID, ID: workID, Accept: true, Text: "tests passed"}); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "project-status", ID: p.ID, Status: "completed"}); e != nil {
		t.Fatal(e)
	}
	if _, e := a.Action(Action{Type: "add-work", ProjectID: p.ID, Work: Work{Title: "extra", Detail: "not allowed", AssigneeID: worker.ID}}); e == nil {
		t.Fatal("ended project accepted work")
	}
}
func TestApprovalChoicesRespectBackendDecisions(t *testing.T) {
	choices := permissionChoices(Object{"method": "item/commandExecution/requestApproval", "params": Object{"availableDecisions": []any{"cancel"}}})
	if len(choices) != 1 || choices[0].ID != "cancel" {
		t.Fatal("unavailable permission decision exposed")
	}
	choices = permissionChoices(Object{"method": "unknown/request", "params": Object{}})
	if len(choices) != 1 || choices[0].ID != "reject" {
		t.Fatal("unknown request can be approved")
	}
}
