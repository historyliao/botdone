package server

import (
	"fmt"
	"strings"
)

func appendMessage(r *Runtime, key, role, text, kind string, delta bool) {
	if key == "" {
		key = id()
	}
	for i := range r.Messages {
		m := &r.Messages[i]
		if m.ID == key && m.SessionID == r.SessionID {
			if delta {
				m.Text += text
			} else {
				m.Text = text
			}
			if len(m.Text) > 512*1024 {
				m.Text = m.Text[len(m.Text)-512*1024:]
			}
			return
		}
	}
	r.Messages = append(r.Messages, Message{key, role, text, kind, r.SessionID, now()})
}
func (a *App) remoteEvent(key string, event Object) error {
	gap := false
	dead := false
	err := a.updateRuntime(key, func(r *Runtime) {
		params := obj(event["params"])
		switch str(event["method"]) {
		case "bots/snapshot":
			if str(params["runId"]) != r.RunID {
				return
			}
			r.Running = params["running"] == true
			r.TurnID = str(params["turnId"])
			r.SessionID = str(params["sessionId"])
			if params["uncertain"] == true {
				r.Uncertain = true
			}
			if params["dead"] == true {
				dead = true
				r.Uncertain = r.Uncertain || r.Submitted
				r.Error = str(params["diagnostic"])
				r.Status = "远端实例已退出"
			}
		case "bots/permission":
			if str(params["runId"]) != r.RunID {
				return
			}
			message := obj(params["message"])
			r.Permissions[str(message["id"])] = message
			r.Status = "等待审批"
		case "bots/event":
			if str(params["runId"]) != r.RunID {
				return
			}
			sequence := num(params["seq"])
			if sequence <= r.Sequence {
				return
			}
			if sequence != r.Sequence+1 {
				gap = true
				r.Uncertain = true
				r.Error = "事件序号不连续，请重连恢复"
				return
			}
			message := obj(params["message"])
			method := str(message["method"])
			body := obj(message["params"])
			timeline := *r
			session := str(body["threadId"])
			if session == "" {
				session = str(body["sessionId"])
			}
			if session != "" {
				timeline.SessionID = session
			}
			activeEvent := timeline.SessionID == r.SessionID
			if message["id"] != nil && method != "" && activeEvent {
				r.Permissions[str(message["id"])] = message
				r.Status = "等待审批"
			}
			switch method {
			case "bots/permission_resolved":
				delete(r.Permissions, str(body["contextId"]))
			case "bots/task_result", "turn/completed":
				if activeEvent {
					r.Running = false
					r.Uncertain = false
					r.Error = ""
					r.Permissions = map[string]Object{}
					r.Status = "待命"
				}
				if items, ok := obj(body["turn"])["items"].([]any); ok {
					for _, value := range items {
						item := obj(value)
						if item["type"] == "agentMessage" {
							appendMessage(&timeline, str(item["id"]), "assistant", str(item["text"]), "text", false)
						}
					}
				}
				if er := obj(obj(body["turn"])["error"]); activeEvent && len(er) > 0 {
					r.Uncertain = true
					r.Error = str(er["message"])
				}
			case "turn/started":
				if activeEvent {
					r.Running = true
					r.TurnID = str(obj(body["turn"])["id"])
					r.Status = "执行中"
				}
			case "item/agentMessage/delta":
				appendMessage(&timeline, str(body["itemId"]), "assistant", str(body["delta"]), "text", true)
			case "item/commandExecution/outputDelta":
				recordTool(&timeline, str(body["itemId"]), Object{"type": "commandExecution"}, str(body["delta"]))
			case "item/started", "item/completed":
				item := obj(body["item"])
				kind := str(item["type"])
				switch kind {
				case "agentMessage":
					appendMessage(&timeline, str(item["id"]), "assistant", str(item["text"]), "text", false)
				case "userMessage":
				case "reasoning":
				default:
					if method == "item/completed" && item["status"] == nil {
						item["status"] = "completed"
					}
					recordTool(&timeline, str(item["id"]), item, "")
				}
			case "session/update":
				u := obj(body["update"])
				kind := str(u["sessionUpdate"])
				content := obj(u["content"])
				switch kind {
				case "agent_message_chunk":
					appendMessage(&timeline, str(u["messageId"]), "assistant", str(content["text"]), "text", true)
				case "tool_call", "tool_call_update":
					recordTool(&timeline, str(u["toolCallId"]), u, "")
				}
			case "error":
				if activeEvent {
					r.Error = fmt.Sprint(body)
					r.Uncertain = true
				}
			}
			r.Messages = timeline.Messages
			r.Sequence = sequence
		}
		if r.Error != "" {
			r.Status = "需要处理"
		}
		if len(r.Permissions) > 0 {
			r.Status = "等待审批"
		}
		if strings.TrimSpace(r.Status) == "" {
			r.Status = "已连接"
		}
	})
	if err == nil && gap {
		return fmt.Errorf("事件序号不连续")
	}
	if err == nil && dead {
		return fmt.Errorf("远端实例已退出")
	}
	return err
}
