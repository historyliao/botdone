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
