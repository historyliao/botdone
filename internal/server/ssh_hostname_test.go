package server

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDirectAddressUsesSSHHostNameWithoutForwarding(t *testing.T) {
	root := t.TempDir()
	log := filepath.Join(root, "args")
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + quote(log) + "\nprintf 'hostname 192.0.2.8\\nport 12880\\n'\n"
	if e := os.WriteFile(filepath.Join(root, "ssh"), []byte(script), 0700); e != nil {
		t.Fatal(e)
	}
	t.Setenv("PATH", root+string(os.PathListSeparator)+os.Getenv("PATH"))
	host, e := sshHostname(context.Background(), Member{Host: "hhdev"})
	if e != nil || host != "192.0.2.8" {
		t.Fatal(host, e)
	}
	raw, e := os.ReadFile(log)
	if e != nil {
		t.Fatal(e)
	}
	args := string(raw)
	if !strings.Contains(args, "-G\n") || !strings.HasSuffix(args, "hhdev\n") || strings.Contains(args, "-L\n") || strings.Contains(args, "-N\n") {
		t.Fatal(args)
	}
}
func TestGateUsesResolvedSSHIdentity(t *testing.T) {
	root := t.TempDir()
	script := "#!/bin/sh\nprintf 'hostname 192.0.2.8\\nport 2222\\nuser alice\\n'\n"
	if e := os.WriteFile(filepath.Join(root, "ssh"), []byte(script), 0700); e != nil {
		t.Fatal(e)
	}
	t.Setenv("PATH", root+string(os.PathListSeparator)+os.Getenv("PATH"))
	previous := memberIdentity
	memberIdentity = resolveMemberIdentity
	t.Cleanup(func() { memberIdentity = previous })
	a := testApp(t)
	first := testMember(t, a, "worker")
	second := testMember(t, a, "worker")
	second.Host = "alias"
	second.Connection = ""
	second.Port = "2222"
	if _, e := a.Action(Action{Type: "save-member", Member: second}); e != nil {
		t.Fatal(e)
	}
	first = a.Snapshot().Members[first.ID]
	second = a.Snapshot().Members[second.ID]
	if first.SSHIdentity == "" || first.SSHIdentity != second.SSHIdentity {
		t.Fatalf("alias was not resolved to the same environment: %+v %+v", first, second)
	}
	if e := a.updateRuntime(first.ID, func(r *Runtime) { r.Running = true }); e != nil {
		t.Fatal(e)
	}
	if e := a.Snapshot().gate(second); e == nil {
		t.Fatal("resolved alias bypassed the shared-directory gate")
	}
}
