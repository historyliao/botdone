package server

import (
	"context"
	"fmt"
	"strings"
	"time"
)

func (a *App) submit(v Action) error {
	key := v.ID
	target := ""
	messageID := id()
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
		target = viewedSession(r)
		if v.Type == "dispatch" {
			target = r.SessionID
		} else if v.SessionID != "" {
			target = v.SessionID
		}
		if target != "" {
			i := sessionIndex(&r, target)
			if i < 0 {
				return fmt.Errorf("会话不属于该成员")
			}
			if !m.ownsSession(r.Sessions[i]) {
				return fmt.Errorf("该会话属于旧执行环境，请新建会话")
			}
		}
		r.Busy = true
		r.Submitted = true
		r.Desired = true
		r.Error = ""
		r.Status = "提交中"
		if e := saveSessionDraft(&r, target, ""); e != nil {
			return e
		}
		r.Messages = append(r.Messages, Message{messageID, "user", text, "text", target, now()})
		normalizeSessions(&r, m.environment().key())
		s.Runtimes[key] = r
		return nil
	})
	if e != nil {
		return e
	}
	a.launch(func() {
		started := false
		p, e := a.ensureRemote(key)
		if e == nil {
			s := a.Snapshot()
			m, r := s.Members[key], s.Runtimes[key]
			if r.Running || r.Uncertain {
				e = fmt.Errorf("远端仍有活动任务或结果待确认")
			} else if target == "" {
				_, e = a.createSession(p, m)
				target = a.Snapshot().Runtimes[key].SessionID
			} else if target != r.SessionID {
				_, e = a.resumeSession(p, m, target)
			}
		}
		if e == nil {
			e = a.updateRuntime(key, func(r *Runtime) {
				for i := range r.Messages {
					if r.Messages[i].ID == messageID {
						r.Messages[i].SessionID = target
					}
				}
			})
		}
		if e == nil {
			started = true
			e = a.sendPrompt(p, text)
		}
		if e != nil {
			a.updateRuntime(key, func(r *Runtime) {
				r.Busy = false
				r.Submitted = false
				r.Uncertain = r.Uncertain || started
				r.Error = e.Error()
				r.Status = "需要处理"
				if started {
					r.Status = "结果待确认"
				} else {
					for i, m := range r.Messages {
						if m.ID == messageID {
							r.Messages = append(r.Messages[:i], r.Messages[i+1:]...)
							break
						}
					}
					if i := sessionIndex(r, target); i >= 0 {
						if r.Sessions[i].Draft == "" {
							_ = saveSessionDraft(r, target, text)
						}
					} else if target == "" && r.Draft == "" {
						r.Draft = text
					}
				}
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
		return fmt.Errorf("请先创建会话")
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
	if e := a.closeDSHSession(p, m); e != nil {
		return nil, e
	}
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
		if v.Type == "resume-session" {
			if v.SessionID == "" {
				return fmt.Errorf("请选择会话")
			}
			i := sessionIndex(&r, v.SessionID)
			if i < 0 {
				return fmt.Errorf("会话不属于该成员")
			}
			if !m.ownsSession(r.Sessions[i]) {
				return fmt.Errorf("该会话属于旧执行环境，请新建会话")
			}
		}
		if r.ViewedSessionID == "" {
			r.ViewedSessionID = r.SessionID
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
	if v.Type == "new-session" {
		result, err := a.createSession(p, m)
		if err == nil {
			var selectErr error
			err = a.updateRuntime(v.ID, func(r *Runtime) { selectErr = selectSession(r, r.SessionID) })
			if err == nil {
				err = selectErr
			}
		}
		return result, err
	}
	result, e := a.resumeSession(p, m, v.SessionID)
	if e == nil {
		var selectErr error
		e = a.updateRuntime(v.ID, func(r *Runtime) { selectErr = selectSession(r, v.SessionID) })
		if e == nil {
			e = selectErr
		}
	}
	return result, e
}
func (a *App) resumeSession(p *remote, m Member, session string) (Object, error) {
	if m.Backend == "dsh" {
		if _, ok := obj(obj(p.initial["agentCapabilities"])["sessionCapabilities"])["resume"]; !ok {
			return nil, fmt.Errorf("该 DSH 不支持恢复会话")
		}
	}
	if e := a.closeDSHSession(p, m); e != nil {
		return nil, e
	}
	method := "thread/resume"
	params := Object{"threadId": session, "cwd": m.Directory, "approvalPolicy": "on-request", "sandbox": "workspace-write"}
	if m.Backend == "dsh" {
		method = "session/resume"
		params = Object{"sessionId": session, "cwd": m.Directory, "mcpServers": []any{}}
	}
	result, e := p.backend(Object{"id": id(), "method": method, "params": params}, false)
	if e == nil && m.Backend == "codex" && str(obj(result["thread"])["id"]) != session {
		return nil, fmt.Errorf("远端恢复的会话与请求不一致")
	}
	if e == nil {
		e = a.updateRuntime(m.ID, func(r *Runtime) { r.SessionID = session; r.TurnID = ""; r.Uncertain = false })
	}
	return result, e
}
func (a *App) closeDSHSession(p *remote, m Member) error {
	current := a.Snapshot().Runtimes[m.ID].SessionID
	if m.Backend != "dsh" || current == "" {
		return nil
	}
	if _, ok := obj(obj(p.initial["agentCapabilities"])["sessionCapabilities"])["close"]; !ok {
		return fmt.Errorf("该 DSH 不支持关闭当前会话，请停止远端实例后重试")
	}
	if _, e := p.backend(Object{"id": id(), "method": "session/close", "params": Object{"sessionId": current}}, false); e != nil {
		return e
	}
	return a.updateRuntime(m.ID, func(r *Runtime) { r.SessionID = ""; r.TurnID = "" })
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
