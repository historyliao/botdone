package server

import (
	"strings"
	"testing"
)

func TestChatProjectionPreservesMessagesAndGroupsTools(t *testing.T) {
	r := newRuntime("bot")
	r.SessionID = "current"
	appendMessage(&r, "old", "assistant", "old session", "text", false)
	r.Messages[0].SessionID = "old"
	appendMessage(&r, "user", "user", "request", "text", false)
	recordTool(&r, "command", Object{"type": "commandExecution", "command": "go test ./...", "status": "completed", "aggregatedOutput": "passed"}, "")
	recordTool(&r, "files", Object{"type": "fileChange", "status": "failed", "changes": []any{Object{"path": "app.go"}}}, "")
	appendMessage(&r, "answer", "assistant", "## Done", "text", false)
	before := string(encoded(r.Messages))
	entries := chatEntries(r)
	if len(entries) != 3 || entries[0].Message.Role != "user" || entries[1].Kind != "activity" || len(entries[1].Tools) != 2 || !entries[1].Failed || entries[2].Message.Text != "## Done" {
		t.Fatalf("bad projection: %+v", entries)
	}
	if entries[1].Tools[0].Title != "go test ./..." || entries[1].Tools[0].Output != "passed" || entries[1].Tools[1].Files[0] != "app.go" {
		t.Fatal(entries[1].Tools)
	}
	if before != string(encoded(r.Messages)) {
		t.Fatal("projection mutated durable messages")
	}
}
func TestToolPartialUpdatesAndLegacyFallback(t *testing.T) {
	r := newRuntime("bot")
	r.SessionID = "s"
	recordTool(&r, "call", Object{"sessionUpdate": "tool_call", "title": "Run checks", "rawInput": Object{"command": "pwd", "justification": "verify directory"}, "status": "in_progress"}, "")
	recordTool(&r, "call", Object{"sessionUpdate": "tool_call_update", "status": "completed", "content": []any{Object{"type": "content", "content": Object{"type": "text", "text": "/work"}}}}, "")
	tool := toolView(r.Messages[0])
	if tool.Command != "pwd" || tool.Output != "/work" || tool.Status != "completed" || !strings.Contains(tool.Details, "justification") {
		t.Fatal(tool)
	}
	recordTool(&r, "codex", Object{"type": "commandExecution", "command": "ls", "status": "inProgress"}, "")
	recordTool(&r, "codex", Object{}, "one\n")
	recordTool(&r, "codex", Object{"status": "completed"}, "")
	if toolView(r.Messages[1]).Output != "one\n" {
		t.Fatal("command final event lost streamed output")
	}
	appendMessage(&r, "legacy", "tool", "legacy command output", "tool", false)
	if toolView(r.Messages[2]).Output != "legacy command output" {
		t.Fatal("legacy output unavailable")
	}
	prompt := Object{"method": "session/request_permission", "params": Object{"toolCall": Object{"toolCallId": "call"}}}
	view := permissionView(prompt, r)
	if view.Command != "pwd" || view.Reason != "verify directory" {
		t.Fatal(view)
	}
	r.Running = true
	group := chatEntries(r)[0]
	if !group.Active {
		t.Fatal("running process group not marked active")
	}
}
func TestChatDecorationDoesNotAffectBusinessState(t *testing.T) {
	a := testApp(t)
	m := testMember(t, a, "worker")
	a.updateRuntime(m.ID, func(r *Runtime) {
		r.SessionID = "s"
		r.RunID = "run"
		r.Permissions["permission"] = Object{"method": "item/commandExecution/requestApproval", "params": Object{"command": "pwd", "reason": "inspect"}}
	})
	before := string(encoded(a.state))
	s := a.Snapshot()
	p := s.Runtimes[m.ID].Permissions["permission"]
	if p["presentation"] == nil || p["choices"] == nil {
		t.Fatal("missing approval projection")
	}
	if before != string(encoded(a.state)) {
		t.Fatal("snapshot decoration mutated state")
	}
	if _, e := a.Action(Action{Type: "permission", ID: m.ID, ContextID: "expired", OptionID: "accept"}); e == nil {
		t.Fatal("presentation bypassed permission validation")
	}
}
