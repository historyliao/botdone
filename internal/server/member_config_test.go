package server

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestSSHConnectionNormalization(t *testing.T) {
	for _, test := range []struct{ value, host, user, port string }{
		{"dev-server", "dev-server", "", ""}, {"alice@host:2222", "host", "alice", "2222"}, {"alice@[::1]:22", "::1", "alice", "22"}, {"[::1]", "::1", "", ""},
	} {
		m := Member{Connection: test.value, User: "old", Port: "9"}
		if e := m.normalizeConnection(); e != nil {
			t.Fatal(e)
		}
		if m.Host != test.host || m.User != test.user || m.Port != test.port || m.Connection != "" {
			t.Fatal(m)
		}
		m.Connection = m.connection()
		if e := m.normalizeConnection(); e != nil {
			t.Fatal(e)
		}
	}
	for _, value := range []string{"ssh host -p 22", "host:", "user@@host", "https://host"} {
		m := Member{Connection: value}
		if m.normalizeConnection() == nil {
			t.Fatalf("invalid connection accepted: %s", value)
		}
	}
	a := testApp(t)
	m := Member{Name: "Agent", Connection: "alice@server:2222", Backend: "dsh", Directory: "/work", DshProfile: "custom", Identity: Identity{Role: "worker"}}
	result, e := a.Action(Action{Type: "save-member", Member: m})
	if e != nil {
		t.Fatal(e)
	}
	saved := a.Snapshot().Members[result.(string)]
	if saved.Host != "server" || saved.User != "alice" || saved.Port != "2222" || saved.DshProfile != "acp" || saved.Connection != "alice@server:2222" {
		t.Fatal(saved)
	}
}
func TestAgentDiscoveryScript(t *testing.T) {
	for _, backend := range []string{"codex", "dsh"} {
		t.Run(backend, func(t *testing.T) {
			home := t.TempDir()
			path := filepath.Join(home, ".nvm/versions/node/v24.21.0/bin", backend)
			if e := os.MkdirAll(filepath.Dir(path), 0700); e != nil {
				t.Fatal(e)
			}
			if e := os.WriteFile(path, []byte("#!/bin/sh\nexit 0\n"), 0700); e != nil {
				t.Fatal(e)
			}
			m := Member{Backend: backend, CodexPath: "codex", DshPath: "dsh"}
			command := exec.Command("/bin/sh", "-c", lookupScript(m))
			command.Env = []string{"HOME=" + home, "SHELL=/missing-shell", "PATH=/missing-path"}
			raw, e := command.Output()
			if e != nil {
				t.Fatal(e)
			}
			found, e := parseAgentPath(raw)
			if e != nil || found != path {
				t.Fatal(found, e)
			}
			preferred := filepath.Join(home, "agent with space")
			if e := os.WriteFile(preferred, []byte("#!/bin/sh\n"), 0700); e != nil {
				t.Fatal(e)
			}
			m.CodexPath = preferred
			m.DshPath = preferred
			raw, e = exec.Command("/bin/sh", "-c", lookupScript(m)).Output()
			if e != nil {
				t.Fatal(e)
			}
			found, e = parseAgentPath(raw)
			if e != nil || found != preferred {
				t.Fatal(found, e)
			}
		})
	}
	if _, e := parseAgentPath([]byte("banner\nBOTDONE_AGENT=relative\n")); e == nil {
		t.Fatal("relative executable accepted")
	}
}
