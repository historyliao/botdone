package server

import (
	"encoding/json"
	"fmt"
	"strings"
	"unicode/utf8"
)

type ToolView struct {
	ID      string   `json:"id"`
	Title   string   `json:"title"`
	Status  string   `json:"status"`
	Command string   `json:"command,omitempty"`
	Output  string   `json:"output,omitempty"`
	Files   []string `json:"files,omitempty"`
	Details string   `json:"details"`
}
type ChatEntry struct {
	ID      string     `json:"id"`
	Kind    string     `json:"kind"`
	Message *Message   `json:"message,omitempty"`
	Tools   []ToolView `json:"tools,omitempty"`
	Summary string     `json:"summary,omitempty"`
	Active  bool       `json:"active,omitempty"`
	Failed  bool       `json:"failed,omitempty"`
}
type PermissionView struct {
	Title   string   `json:"title"`
	Reason  string   `json:"reason,omitempty"`
	Command string   `json:"command,omitempty"`
	Files   []string `json:"files,omitempty"`
}

func compactText(value string, limit int) string {
	if utf8.RuneCountInString(value) <= limit {
		return value
	}
	return string([]rune(value)[:limit]) + "…"
}
func valueText(value any) string {
	if s, ok := value.(string); ok {
		return s
	}
	if list, ok := value.([]any); ok {
		var parts []string
		for _, v := range list {
			if s := str(v); s != "" {
				parts = append(parts, s)
			}
		}
		return strings.Join(parts, " ")
	}
	return ""
}
func contentText(value any) string {
	var parts []string
	if list, ok := value.([]any); ok {
		for _, v := range list {
			b := obj(v)
			c := obj(b["content"])
			if text := str(c["text"]); text != "" {
				parts = append(parts, text)
			} else if text := str(b["text"]); text != "" {
				parts = append(parts, text)
			}
		}
	}
	return strings.Join(parts, "\n")
}
func toolView(m Message) ToolView {
	view := ToolView{ID: m.ID, Title: "工具执行", Status: "recorded", Details: m.Text}
	var data Object
	if json.Unmarshal([]byte(m.Text), &data) != nil {
		view.Output = m.Text
		return view
	}
	input := obj(data["rawInput"])
	view.Command = valueText(data["command"])
	if view.Command == "" {
		view.Command = valueText(input["command"])
	}
	view.Title = str(data["title"])
	if view.Title == "" {
		switch str(data["type"]) {
		case "commandExecution":
			view.Title = "运行命令"
		case "fileChange":
			view.Title = "修改文件"
		case "plan":
			view.Title = "更新计划"
		default:
			view.Title = "调用工具"
		}
	}
	if view.Command != "" {
		view.Title = compactText(strings.Split(view.Command, "\n")[0], 90)
	}
	view.Output = str(data["aggregatedOutput"])
	if view.Output == "" {
		view.Output = contentText(data["content"])
	}
	if view.Output == "" {
		view.Output = valueText(data["rawOutput"])
	}
	addFile := func(value string) {
		if value != "" {
			for _, file := range view.Files {
				if file == value {
					return
				}
			}
			view.Files = append(view.Files, value)
		}
	}
	addFile(str(input["path"]))
	addFile(str(input["file_path"]))
	for _, key := range []string{"changes", "locations"} {
		if list, ok := data[key].([]any); ok {
			for _, value := range list {
				addFile(str(obj(value)["path"]))
			}
		}
	}
	switch str(data["status"]) {
	case "inProgress", "in_progress", "running":
		view.Status = "running"
	case "pending":
		view.Status = "pending"
	case "completed", "succeeded":
		view.Status = "completed"
	case "failed", "error":
		view.Status = "failed"
	case "cancelled", "canceled", "declined":
		view.Status = "stopped"
	}
	if exit, ok := data["exitCode"].(float64); ok && exit != 0 {
		view.Status = "failed"
	}
	if view.Output == "" && str(data["type"]) == "plan" {
		view.Output = str(data["text"])
	}
	return view
}
func chatEntries(r Runtime) []ChatEntry {
	entries := []ChatEntry{}
	for _, message := range r.Messages {
		if message.SessionID != viewedSession(r) {
			continue
		}
		if message.Kind != "tool" {
			copy := message
			entries = append(entries, ChatEntry{ID: message.ID, Kind: "message", Message: &copy})
			continue
		}
		if len(entries) == 0 || entries[len(entries)-1].Kind != "activity" {
			entries = append(entries, ChatEntry{ID: "activity-" + message.ID, Kind: "activity"})
		}
		group := &entries[len(entries)-1]
		tool := toolView(message)
		group.Tools = append(group.Tools, tool)
		group.Failed = group.Failed || tool.Status == "failed"
	}
	for i := range entries {
		group := &entries[i]
		if group.Kind != "activity" {
			continue
		}
		group.Summary = fmt.Sprintf("%d 个执行步骤", len(group.Tools))
		group.Active = viewedSession(r) == r.SessionID && (r.Running || r.Busy) && i == len(entries)-1
		for _, tool := range group.Tools {
			if tool.Status == "running" || tool.Status == "pending" {
				group.Active = group.Active || viewedSession(r) == r.SessionID && (r.Running || r.Busy)
			}
		}
		if group.Failed {
			group.Summary += " · 有步骤失败"
		}
	}
	return entries
}
func permissionView(prompt Object, r Runtime) PermissionView {
	params := obj(prompt["params"])
	tool := obj(params["toolCall"])
	input := obj(tool["rawInput"])
	view := PermissionView{Title: "操作需要确认", Reason: str(params["reason"]), Command: valueText(params["command"])}
	switch str(prompt["method"]) {
	case "item/commandExecution/requestApproval":
		view.Title = "允许执行这条命令？"
	case "item/fileChange/requestApproval":
		view.Title = "允许修改文件？"
	case "item/tool/requestUserInput":
		view.Title = "需要你补充信息"
	case "session/request_permission":
		view.Title = "允许执行这项操作？"
	}
	if view.Command == "" {
		view.Command = valueText(input["command"])
	}
	if view.Reason == "" {
		view.Reason = str(input["justification"])
	}
	if view.Reason == "" {
		view.Reason = str(tool["title"])
	}
	call := str(tool["toolCallId"])
	if call == "" {
		call = str(params["itemId"])
	}
	for _, message := range r.Messages {
		if message.ID == call && (message.SessionID == "" || message.SessionID == r.SessionID) {
			tool := toolView(message)
			if view.Command == "" {
				view.Command = tool.Command
			}
			view.Files = tool.Files
			if view.Reason == "" {
				var data Object
				if json.Unmarshal([]byte(message.Text), &data) == nil {
					view.Reason = str(obj(data["rawInput"])["justification"])
				}
				if view.Reason == "" {
					view.Reason = tool.Title
				}
			}
		}
	}
	if path := str(params["path"]); path != "" {
		view.Files = append(view.Files, path)
	}
	if view.Reason == "" {
		view.Reason = "请核对操作详情后选择。本次确认仅对应当前请求。"
	}
	return view
}
func recordTool(r *Runtime, key string, update Object, outputDelta string) {
	data := Object{}
	for _, m := range r.Messages {
		if m.ID == key && m.SessionID == r.SessionID && m.Kind == "tool" {
			if json.Unmarshal([]byte(m.Text), &data) != nil {
				data = Object{"aggregatedOutput": m.Text}
			}
			break
		}
	}
	for field, value := range update {
		data[field] = value
	}
	if outputDelta != "" {
		data["aggregatedOutput"] = str(data["aggregatedOutput"]) + outputDelta
	}
	appendMessage(r, key, "tool", string(encoded(data)), "tool", false)
}
