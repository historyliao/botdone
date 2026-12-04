package botdoned

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func testService(t *testing.T) *service {
	t.Helper()
	root := t.TempDir()
	if _, e := loadConfig(root); e != nil {
		t.Fatal(e)
	}
	service, e := newService(root, 2)
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { service.stopAll(); service.db.Close() })
	return service
}
func TestUpgradeAdmission(t *testing.T) {
	service := testService(t)
	service.mu.Lock()
	service.active = 1
	service.mu.Unlock()
	if _, e := service.control("prepare-upgrade"); e == nil {
		t.Fatal("busy service allowed upgrade")
	}
	service.mu.Lock()
	if service.draining {
		t.Fatal("busy rejection left service draining")
	}
	service.active = 0
	service.mu.Unlock()
	if _, e := service.control("prepare-upgrade"); e != nil {
		t.Fatal(e)
	}
	if _, e := service.dispatch(&peer{}, "bots/attach", object{}); e == nil {
		t.Fatal("new work admitted while draining")
	}
	if _, e := service.control("resume"); e != nil {
		t.Fatal(e)
	}
}
func TestWebSocketTaskAndControlRace(t *testing.T) {
	service := testService(t)
	root := t.TempDir()
	fixture, e := os.ReadFile("testdata/acp_backend.py")
	if e != nil {
		t.Fatal(e)
	}
	backend := filepath.Join(root, "backend")
	if e = os.WriteFile(backend, fixture, 0700); e != nil {
		t.Fatal(e)
	}
	server := httptest.NewTLSServer(http.HandlerFunc(service.socket))
	defer server.Close()
	pool := x509.NewCertPool()
	pool.AddCert(server.Certificate())
	dialer := websocket.Dialer{TLSClientConfig: &tls.Config{RootCAs: pool}}
	conn, _, e := dialer.Dial("wss"+strings.TrimPrefix(server.URL, "https"), nil)
	if e != nil {
		t.Fatal(e)
	}
	defer conn.Close()
	conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	request := func(id int, method string, params object) object {
		t.Helper()
		if e := conn.WriteJSON(object{"id": id, "method": method, "params": params}); e != nil {
			t.Fatal(e)
		}
		for {
			var m object
			if e := conn.ReadJSON(&m); e != nil {
				t.Fatal(e)
			}
			if number(m["id"]) == int64(id) {
				if m["error"] != nil {
					t.Fatal(m["error"])
				}
				return obj(m["result"])
			}
		}
	}
	attached := request(1, "bots/attach", object{"version": 1, "botId": identity(), "spec": object{"backend": "dsh", "cwd": root, "executable": backend, "profile": "acp"}})
	lease := text(attached["lease"])
	run := text(obj(attached["snapshot"])["runId"])
	request(2, "bots/subscribe", object{"runId": run, "after": 0})
	wrap := func(message object) object {
		return object{"lease": lease, "requestId": identity(), "message": message}
	}
	request(3, "bots/backend", wrap(object{"id": "new", "method": "session/new", "params": object{}}))
	if e = conn.WriteJSON(object{"id": 4, "method": "bots/backend", "params": wrap(object{"id": "prompt", "method": "session/prompt", "params": object{"sessionId": "session", "prompt": []any{}}})}); e != nil {
		t.Fatal(e)
	}
	var context string
	for context == "" {
		var m object
		if e = conn.ReadJSON(&m); e != nil {
			t.Fatal(e)
		}
		event := obj(obj(m["params"])["message"])
		if text(event["method"]) == "session/request_permission" {
			context = text(event["id"])
		}
	}
	var group sync.WaitGroup
	for i := 0; i < 10; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			for j := 0; j < 10; j++ {
				service.control("status")
			}
		}()
	}
	if _, e = service.control("prepare-upgrade"); e == nil {
		t.Fatal("active task permitted restart")
	}
	request(5, "bots/backend", wrap(object{"id": context, "result": object{"outcome": object{"outcome": "selected", "optionId": "once"}}}))
	group.Wait()
	deadline := time.Now().Add(3 * time.Second)
	for {
		state, _ := service.control("status")
		if state["busy"] == false {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("task did not finish")
		}
		time.Sleep(time.Millisecond)
	}
	data, e := os.ReadFile(filepath.Join(root, "executions"))
	if e != nil || string(data) != "executed\n" {
		t.Fatalf("execution count: %q %v", data, e)
	}
}
func TestConfigAndDatabaseBackup(t *testing.T) {
	root := t.TempDir()
	first, e := loadConfig(root)
	if e != nil {
		t.Fatal(e)
	}
	second, e := loadConfig(root)
	if e != nil || first.Token != second.Token || first.Certificate != second.Certificate {
		t.Fatal("service identity was not stable")
	}
	der, e := base64.StdEncoding.DecodeString(first.Certificate)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = x509.ParseCertificate(der); e != nil {
		t.Fatal(e)
	}
	service, e := newService(root, 1)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = service.db.Exec("INSERT INTO commands VALUES('bot','request','run',NULL)"); e != nil {
		t.Fatal(e)
	}
	service.db.Close()
	if e = backupDatabase(root); e != nil {
		t.Fatal(e)
	}
	if _, e = os.Stat(filepath.Join(root, "state.sqlite.pre-upgrade")); e != nil {
		t.Fatal(e)
	}
	data, _ := json.Marshal(first)
	if strings.Contains(string(data), "password") {
		t.Fatal("unexpected credential field")
	}
}

func TestLegacyDatabaseMigrationPreservesSession(t *testing.T) {
	oldRoot := t.TempDir()
	if _, e := loadConfig(oldRoot); e != nil {
		t.Fatal(e)
	}
	old, e := newService(oldRoot, 1)
	if e != nil {
		t.Fatal(e)
	}
	bot := identity()
	sp := spec{Backend: "dsh", Cwd: "/project", Executable: "dsh", Profile: "acp"}
	formatted, e := json.MarshalIndent(sp, "", " ")
	if e != nil {
		t.Fatal(e)
	}
	snapshot := encoded(object{"sessionId": "legacy-session", "running": true, "configOptions": []any{}})
	if _, e = old.db.Exec("INSERT INTO runs VALUES(?,?,?,?)", bot, "old-run", string(formatted), snapshot); e != nil {
		t.Fatal(e)
	}
	old.db.Close()
	root := t.TempDir()
	if _, e = loadConfig(root); e != nil {
		t.Fatal(e)
	}
	if e = migrateLegacy(root, filepath.Join(oldRoot, "state.sqlite")); e != nil {
		t.Fatal(e)
	}
	migrated, e := newService(root, 1)
	if e != nil {
		t.Fatal(e)
	}
	defer migrated.db.Close()
	runner := newRunner(migrated, bot, sp, "stale-client-session", false)
	if runner.session != "legacy-session" || !runner.uncertain {
		t.Fatal("legacy session identity or uncertainty lost")
	}
	if _, e = os.Stat(filepath.Join(oldRoot, "state.sqlite")); e != nil {
		t.Fatal("legacy source was removed")
	}
}
