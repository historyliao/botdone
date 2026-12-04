package control

import (
	"context"
	"fmt"
	"strings"
	"time"
)

func (a *App) submit(v Action) error {
	key := v.ID
	text := strings.TrimSpace(v.Text)
	e := a.mutate(func(s *State) error {
		if v.Type == "dispatch" {
			p, ok := s.Projects[v.ProjectID]
			if !ok || ended(p) || a.projectBusy(*s, p) {
				return fmt.Errorf("项目不可分派或仍忙")
			}
			found := false
			for i, w := range p.Items {
				if w.ID == v.ID {
					if w.Status != "todo" {
						return fmt.Errorf("工作项不是待执行状态")
					}
					for _, b := range p.Members {
						if b.ID == w.AssigneeID && b.Role == "worker" {
							key = b.RuntimeID
							found = true
						}
					}
					text = "工作项：" + w.Title + "\n具体要求与验收：" + w.Detail
					p.Items[i].Status = "submitting"
				}
			}
			if !found {
				return fmt.Errorf("工作项或 worker 不存在")
			}
			p.Status = "active"
			p.log("用户确认分派工作项")
			s.Projects[p.ID] = p
		}
		m, ok := s.Members[key]
		if !ok || text == "" {
			return fmt.Errorf("请选择成员并填写消息")
		}
		if e := s.gate(m); e != nil {
			return e
		}
		r := s.Runtimes[key]
		r.Busy = true
		r.Submitted = true
		r.Desired = true
		r.Error = ""
		r.Status = "提交中"
		r.Draft = ""
		r.Messages = append(r.Messages, Message{id(), "user", text, "text", r.SessionID, now()})
		s.Runtimes[key] = r
		return nil
	})
	if e != nil {
		return e
	}
	a.launch(func() {
		p, e := a.ensureRemote(key)
		if e == nil {
			e = a.sendPrompt(p, text)
		}
		if e != nil {
			a.updateRuntime(key, func(r *Runtime) {
				r.Busy = false
				r.Submitted = false
				r.Uncertain = true
				r.Error = e.Error()
				r.Status = "结果待确认"
			})
			a.reconnect(key)
		}
	})
	return nil
}
func (a *App) sendPrompt(p *remote, text string) error {
	key := p.key
	s := a.Snapshot()
	m := s.Members[key]
	r := s.Runtimes[key]
	if r.SessionID == "" {
		if _, e := a.createSession(p, m); e != nil {
			return e
		}
		r = a.Snapshot().Runtimes[key]
	}
	instruction := m.Identity.Instructions
	if instruction == "" {
		instruction = "组织角色：" + m.Identity.Role + "。职责：" + m.Identity.Specialty
	}
	text = "[成员职责与项目约束]\n" + instruction + "\n[用户请求]\n" + text
	if e := a.updateRuntime(key, func(r *Runtime) { r.Running = true; r.Uncertain = false; r.Status = "执行中" }); e != nil {
		return e
	}
	var e error
	if m.Backend == "dsh" {
		_, e = p.backend(Object{"jsonrpc": "2.0", "id": id(), "method": "session/prompt", "params": Object{"sessionId": r.SessionID, "prompt": []any{Object{"type": "text", "text": text}}}}, true)
	} else {
		var result Object
		result, e = p.backend(Object{"id": id(), "method": "turn/start", "params": Object{"threadId": r.SessionID, "input": []any{Object{"type": "text", "text": text}}}}, false)
		if e == nil && str(obj(result["turn"])["id"]) == "" {
			e = fmt.Errorf("远端未返回任务 ID")
		}
	}
	if e != nil {
		return e
	}
	return a.updateRuntime(key, func(r *Runtime) {
		r.Busy = false
		r.Submitted = false
		if m.Backend == "dsh" {
			r.Running = false
			r.Uncertain = false
		}
		if r.Running {
			r.Status = "执行中"
		} else {
			r.Status = "待命"
		}
	})
}
func (a *App) createSession(p *remote, m Member) (Object, error) {
	method := "thread/start"
	params := Object{"cwd": m.Directory, "approvalPolicy": "on-request", "sandbox": "workspace-write"}
	if m.Backend == "dsh" {
		method = "session/new"
		params = Object{"cwd": m.Directory, "mcpServers": []any{}}
	}
	result, e := p.backend(Object{"id": id(), "method": method, "params": params}, false)
	if e != nil {
		return nil, e
	}
	session := str(obj(result["thread"])["id"])
	if m.Backend == "dsh" {
		session = str(result["sessionId"])
	}
	if session == "" {
		return nil, fmt.Errorf("远端未返回会话 ID")
	}
	e = a.updateRuntime(m.ID, func(r *Runtime) { r.SessionID = session; r.TurnID = ""; r.Uncertain = false })
	return result, e
}
func (a *App) cancelTask(key string) error {
	a.mu.Lock()
	p := a.peers[key]
	r := a.state.Runtimes[key]
	m := a.state.Members[key]
	a.mu.Unlock()
	if p == nil || !r.Connected {
		return fmt.Errorf("请先连接成员")
	}
	if !r.Running {
		return fmt.Errorf("没有正在执行的任务")
	}
	method := "turn/interrupt"
	params := Object{"threadId": r.SessionID, "turnId": r.TurnID}
	message := Object{"id": id(), "method": method, "params": params}
	if m.Backend == "dsh" {
		message = Object{"method": "session/cancel", "params": Object{"sessionId": r.SessionID}}
	}
	_, e := p.backend(message, false)
	return e
}
func (a *App) sessionAction(v Action) (any, error) {
	e := a.mutate(func(s *State) error {
		m, ok := s.Members[v.ID]
		if !ok {
			return fmt.Errorf("成员不存在")
		}
		r := s.Runtimes[v.ID]
		if busy(r) {
			return fmt.Errorf("请先结束或核实当前任务")
		}
		if e := s.gate(m); e != nil {
			return e
		}
		r.Busy = true
		r.Desired = true
		s.Runtimes[v.ID] = r
		return nil
	})
	if e != nil {
		return nil, e
	}
	defer a.updateRuntime(v.ID, func(r *Runtime) { r.Busy = false })
	p, e := a.ensureRemote(v.ID)
	if e != nil {
		return nil, e
	}
	m := a.Snapshot().Members[v.ID]
	if v.Type == "sessions" {
		method := "thread/list"
		if m.Backend == "dsh" {
			method = "session/list"
		}
		return p.backend(Object{"id": id(), "method": method, "params": Object{"cwd": m.Directory}}, false)
	}
	if v.Type == "new-session" {
		return a.createSession(p, m)
	}
	if v.SessionID == "" {
		return nil, fmt.Errorf("请选择会话")
	}
	method := "thread/resume"
	params := Object{"threadId": v.SessionID, "cwd": m.Directory, "approvalPolicy": "on-request", "sandbox": "workspace-write"}
	if m.Backend == "dsh" {
		method = "session/resume"
		params = Object{"sessionId": v.SessionID, "cwd": m.Directory, "mcpServers": []any{}}
	}
	result, e := p.backend(Object{"id": id(), "method": method, "params": params}, false)
	if e == nil {
		e = a.updateRuntime(v.ID, func(r *Runtime) { r.SessionID = v.SessionID; r.Uncertain = false })
	}
	return result, e
}
func (a *App) permission(v Action) error {
	a.mu.Lock()
	p := a.peers[v.ID]
	r := a.state.Runtimes[v.ID]
	prompt, ok := r.Permissions[v.ContextID]
	a.mu.Unlock()
	if p == nil || !ok || r.RunID != p.run {
		return fmt.Errorf("审批已过期或不属于当前运行实例")
	}
	params := obj(prompt["params"])
	method := str(prompt["method"])
	if method == "session/request_permission" && (r.SessionID == "" || str(params["sessionId"]) != r.SessionID) {
		return fmt.Errorf("审批不属于当前会话")
	}
	if (method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval" || method == "item/tool/requestUserInput") && (r.SessionID == "" || str(params["threadId"]) != r.SessionID) {
		return fmt.Errorf("审批不属于当前会话")
	}
	valid := false
	for _, o := range permissionChoices(prompt) {
		if o.ID == v.OptionID {
			valid = true
		}
	}
	if !valid {
		return fmt.Errorf("审批选项无效")
	}
	var result Object
	switch method {
	case "session/request_permission":
		result = Object{"outcome": Object{"outcome": "selected", "optionId": v.OptionID}}
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
		result = Object{"decision": v.OptionID}
	case "item/tool/requestUserInput":
		answers := Object{}
		if questions, ok := params["questions"].([]any); ok {
			for _, value := range questions {
				q := obj(value)
				key := str(q["id"])
				values := []string{}
				if v.OptionID == "submit" {
					text := strings.TrimSpace(v.Answers[key])
					if text == "" {
						return fmt.Errorf("请回答：%s", str(q["question"]))
					}
					values = append(values, text)
				}
				answers[key] = Object{"answers": values}
			}
		}
		result = Object{"answers": answers}
	case "item/permissions/requestApproval":
		result = Object{"permissions": Object{}, "scope": "turn"}
	case "mcpServer/elicitation/request":
		result = Object{"action": "decline", "content": nil}
	default:
		_, e := p.backend(Object{"id": v.ContextID, "error": Object{"code": -32601, "message": "Unsupported client request"}}, false)
		return e
	}
	_, e := p.backend(Object{"id": v.ContextID, "result": result}, false)
	return e
}

func (a *App) stopRemote(key string) error {
	e := a.mutate(func(s *State) error {
		r, ok := s.Runtimes[key]
		if !ok {
			return fmt.Errorf("成员不存在")
		}
		if r.Running || r.Busy {
			return fmt.Errorf("请先取消并等待任务结束")
		}
		r.Busy = true
		s.Runtimes[key] = r
		return nil
	})
	if e != nil {
		return e
	}
	defer a.updateRuntime(key, func(r *Runtime) { r.Busy = false })
	p, e := a.ensureRemote(key)
	if e != nil {
		return e
	}
	ctx, cancel := context.WithTimeout(a.ctx, 15*time.Second)
	defer cancel()
	if _, e = p.call(ctx, "bots/stop", Object{"lease": p.lease}); e != nil {
		return e
	}
	a.detach(key)
	return a.updateRuntime(key, func(r *Runtime) {
		r.RunID = ""
		r.Sequence = 0
		r.Uncertain = false
		r.Desired = false
		r.Status = "远端实例已停止"
	})
}
