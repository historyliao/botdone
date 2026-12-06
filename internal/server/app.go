package server

import (
	"context"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"time"
)

type Config struct{ Database, Legacy, Resources, Web string }
type App struct {
	mu         sync.Mutex
	state      State
	store      *store
	config     Config
	peers      map[string]*remote
	watchers   map[chan struct{}]bool
	ctx        context.Context
	cancel     context.CancelFunc
	wg         sync.WaitGroup
	deployMu   sync.Mutex
	lifecycle  sync.Mutex
	stopping   bool
	deferred   map[string]bool
	connecting map[string]bool
}

func Open(c Config) (*App, error) {
	st, s, e := openStore(c.Database)
	if e != nil {
		return nil, e
	}
	if c.Legacy != "" {
		if e = st.importLegacy(c.Legacy, &s); e != nil {
			st.close()
			return nil, e
		}
	}
	for k, m := range s.Members {
		if m.SSHIdentity == "" {
			m.SSHIdentity = memberIdentity(m)
			s.Members[k] = m
		}
	}
	for k, r := range s.Runtimes {
		if len(r.Sessions) == 0 {
			if r.SessionID == "" {
				m := s.Members[k]
				r.SessionID = m.LastThreadID
				if m.Backend == "dsh" {
					r.SessionID = m.LastDshSessionID
				}
			}
			next := r.SessionID
			for i := len(r.Messages) - 1; i >= 0; i-- {
				if r.Messages[i].SessionID == "" {
					r.Messages[i].SessionID = next
				} else {
					next = r.Messages[i].SessionID
				}
			}
		}
		environment := ""
		if m, ok := s.Members[k]; ok {
			environment = m.environment().key()
		}
		normalizeSessions(&r, environment)
		if e := saveSessionDraft(&r, viewedSession(r), r.Draft); e != nil {
			st.close()
			return nil, e
		}
		r.Uncertain = r.Uncertain || r.Busy || r.Running || r.Submitted
		r.Submitted = false
		r.Connected = false
		r.Busy = false
		r.Running = false
		r.Permissions = map[string]Object{}
		r.Status = "未连接"
		if r.Uncertain {
			r.Status = "结果待确认"
		}
		s.Runtimes[k] = r
	}
	for k, p := range s.Projects {
		for i := range p.Items {
			if p.Items[i].Status == "running" || p.Items[i].Status == "submitting" {
				p.Items[i].Status = "uncertain"
				p.Items[i].Note = "Server 重启，需重新连接核对结果"
			}
		}
		s.Projects[k] = p
	}
	if e = st.save(s); e != nil {
		st.close()
		return nil, e
	}
	ctx, cancel := context.WithCancel(context.Background())
	return &App{state: s, store: st, config: c, peers: map[string]*remote{}, watchers: map[chan struct{}]bool{}, ctx: ctx, cancel: cancel, deferred: map[string]bool{}, connecting: map[string]bool{}}, nil
}
func (a *App) Close() {
	a.lifecycle.Lock()
	a.stopping = true
	a.cancel()
	a.lifecycle.Unlock()
	a.mu.Lock()
	for _, p := range a.peers {
		p.close()
	}
	a.mu.Unlock()
	a.wg.Wait()
	a.store.close()
}
func (a *App) mutate(fn func(*State) error) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	var before State
	if e := json.Unmarshal(encoded(a.state), &before); e != nil {
		return e
	}
	if e := fn(&a.state); e != nil {
		a.state = before
		return e
	}
	if e := a.store.save(a.state); e != nil {
		a.state = before
		return e
	}
	for ch := range a.watchers {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
	return nil
}
func (a *App) Snapshot() State {
	a.mu.Lock()
	defer a.mu.Unlock()
	var s State
	json.Unmarshal(encoded(a.state), &s)
	decorate(&s)
	return s
}
func (a *App) launch(fn func()) {
	a.lifecycle.Lock()
	defer a.lifecycle.Unlock()
	if a.stopping {
		return
	}
	a.wg.Add(1)
	go func() { defer a.wg.Done(); fn() }()
}
func (a *App) Restore() {
	s := a.Snapshot()
	for key, r := range s.Runtimes {
		if r.Desired {
			key := key
			a.reconnect(key)
		}
	}
}

type Action struct {
	Answers   map[string]string `json:"answers"`
	Type      string            `json:"type"`
	ID        string            `json:"id"`
	ProjectID string            `json:"projectID"`
	Member    Member            `json:"member"`
	Project   Project           `json:"project"`
	Workers   []string          `json:"workers"`
	Work      Work              `json:"work"`
	Text      string            `json:"text"`
	Accept    bool              `json:"accept"`
	Status    string            `json:"status"`
	ContextID string            `json:"contextID"`
	OptionID  string            `json:"optionID"`
	SessionID string            `json:"sessionID"`
}

func (a *App) Action(v Action) (any, error) {
	a.lifecycle.Lock()
	if a.stopping {
		a.lifecycle.Unlock()
		return nil, fmt.Errorf("Server 正在关闭")
	}
	a.wg.Add(1)
	a.lifecycle.Unlock()
	defer a.wg.Done()
	switch v.Type {
	case "connect":
		return nil, a.connectAction(v.ID)
	case "disconnect":
		return nil, a.detach(v.ID)
	case "send", "dispatch":
		return nil, a.submit(v)
	case "cancel":
		return nil, a.cancelTask(v.ID)
	case "stop-instance":
		return nil, a.stopRemote(v.ID)
	case "permission":
		return nil, a.permission(v)
	case "open-session":
		return nil, a.openSession(v)
	case "sessions":
		s := a.Snapshot()
		if _, ok := s.Members[v.ID]; !ok {
			return nil, fmt.Errorf("成员不存在")
		}
		return Object{"sessions": s.Runtimes[v.ID].Sessions}, nil
	case "new-session", "resume-session":
		return a.sessionAction(v)
	case "service-status", "service-logs", "service-restart":
		return a.manage(v)
	}
	var result any
	e := a.mutate(func(s *State) error {
		switch v.Type {
		case "save-member":
			m := v.Member
			if e := m.normalizeConnection(); e != nil {
				return e
			}
			if m.ID != "" {
				if _, exists := s.Members[m.ID]; !exists {
					return fmt.Errorf("成员不存在")
				}
			}
			if m.ID == "" {
				m.ID = id()
			}
			if m.Identity.ProjectID != "" || m.Identity.SourceMemberID != "" {
				return fmt.Errorf("不能直接编辑项目运行身份")
			}
			if m.CodexPath == "" {
				m.CodexPath = "codex"
			}
			if m.DshPath == "" {
				m.DshPath = "dsh"
			}
			m.DshProfile = "acp"
			if e := validateMember(m); e != nil {
				return e
			}
			old, exists := s.Members[m.ID]
			m.SSHIdentity = memberIdentity(m)
			if m.SSHIdentity == "" && exists && sameRawSSH(old, m) {
				// Transient ssh -G failures must not look like an environment change.
				m.SSHIdentity = old.SSHIdentity
			}
			if exists {
				if old.Identity.ProjectID != "" {
					return fmt.Errorf("不能编辑项目运行身份")
				}
				r, hasRuntime := s.Runtimes[m.ID]
				if !hasRuntime {
					r = newRuntime(m.ID)
				}
				if r.Connected || r.Desired || busy(r) {
					return fmt.Errorf("请先停止任务并断开成员")
				}
				if old.Identity.Role != m.Identity.Role {
					for _, p := range s.Projects {
						if !ended(p) {
							for _, b := range p.Members {
								if b.ID == m.ID {
									return fmt.Errorf("成员参与进行中项目，不能修改角色")
								}
							}
						}
					}
				}
				old.Name = m.Name
				if !reflect.DeepEqual(old, m) && r.RunID != "" {
					return fmt.Errorf("请先停止远端实例后修改运行配置")
				}
				if !sameExecutionEnvironment(old, m) {
					if key := viewedSession(r); key != "" && sessionIndex(&r, key) >= 0 {
						if e := saveSessionDraft(&r, key, r.Draft); e != nil {
							return e
						}
						r.Draft = ""
					}
					for i := range r.Sessions {
						if r.Sessions[i].Environment == "" {
							r.Sessions[i].Environment = old.environment().key()
						}
					}
					r.ID = m.ID
					r.SessionID = ""
					r.ViewedSessionID = ""
					r.TurnID = ""
					r.Submitted = false
					r.Permissions = map[string]Object{}
					r.Error = ""
					r.Status = "未连接"
					m.LastThreadID = ""
					m.LastDshSessionID = ""
					s.Runtimes[m.ID] = r
				}
			}
			s.Members[m.ID] = m
			if _, ok := s.Runtimes[m.ID]; !ok {
				s.Runtimes[m.ID] = newRuntime(m.ID)
			}
			result = m.ID
		case "delete-member":
			m, ok := s.Members[v.ID]
			if !ok || m.Identity.ProjectID != "" {
				return fmt.Errorf("成员不存在")
			}
			if r := s.Runtimes[v.ID]; r.Connected || r.Desired || busy(r) || r.RunID != "" {
				return fmt.Errorf("请先停止远端实例并断开成员")
			}
			for _, p := range s.Projects {
				for _, b := range p.Members {
					if b.ID == v.ID {
						return fmt.Errorf("成员关联项目，不能删除")
					}
				}
			}
			delete(s.Members, v.ID)
			delete(s.Runtimes, v.ID)
		case "create-project":
			p := v.Project
			p.ID = id()
			p.Status = "planning"
			p.Items = []Work{}
			p.Members = []Binding{}
			p.Activity = []Activity{}
			p.CreatedAt = now()
			if strings.TrimSpace(p.Name) == "" || strings.TrimSpace(p.Goal) == "" || strings.TrimSpace(p.Acceptance) == "" {
				return fmt.Errorf("请填写项目名称、任务目标和验收条件")
			}
			manager, ok := s.Members[p.ManagerID]
			if !ok || manager.Identity.Role != "manager" || manager.Identity.ProjectID != "" {
				return fmt.Errorf("请选择 manager 作为负责人")
			}
			chosen := append([]string{p.ManagerID}, v.Workers...)
			seen := map[string]bool{}
			for _, key := range chosen {
				if seen[key] {
					continue
				}
				seen[key] = true
				m, ok := s.Members[key]
				if !ok || m.Identity.ProjectID != "" || key != p.ManagerID && m.Identity.Role != "worker" {
					return fmt.Errorf("请选择团队中的 worker")
				}
				if !sameEnvironment(m, manager) {
					return fmt.Errorf("项目成员须使用相同 SSH 环境与账号")
				}
				runtimeID := id()
				p.Members = append(p.Members, Binding{key, runtimeID, m.Name, m.Identity.Role, m.Identity.Specialty})
				m.ID = runtimeID
				m.Directory = p.Directory
				m.LastThreadID = ""
				m.LastDshSessionID = ""
				m.Identity.ProjectID = p.ID
				m.Identity.SourceMemberID = key
				m.Identity.Instructions = fmt.Sprintf("项目：%s。目标：%s。验收条件：%s。工作目录：%s。成员：%s，角色：%s，职责：%s。负责人：%s。manager 负责规划和检查交付，worker 执行分派工作。派单与验收由用户确认，不扩大权限，不自行启动其他成员并行写入。", p.Name, p.Goal, p.Acceptance, p.Directory, m.Name, m.Identity.Role, m.Identity.Specialty, manager.Name)
				if e := validateMember(m); e != nil {
					return e
				}
				s.Members[runtimeID] = m
				s.Runtimes[runtimeID] = newRuntime(runtimeID)
			}
			p.log("创建项目，负责人 " + manager.Name)
			s.Projects[p.ID] = p
			result = p.ID
		case "add-members":
			p, ok := s.Projects[v.ProjectID]
			if !ok || ended(p) || a.projectBusy(*s, p) {
				return fmt.Errorf("项目不存在、已结束或仍忙")
			}
			var manager Member
			for _, b := range p.Members {
				if b.ID == p.ManagerID {
					manager = s.Members[b.RuntimeID]
				}
			}
			for _, key := range v.Workers {
				m, ok := s.Members[key]
				if !ok || m.Identity.ProjectID != "" || m.Identity.Role != "worker" || !sameEnvironment(m, manager) {
					return fmt.Errorf("请选择相同 SSH 环境中的 worker")
				}
				for _, b := range p.Members {
					if b.ID == key {
						return fmt.Errorf("成员已加入项目")
					}
				}
				runtimeID := id()
				p.Members = append(p.Members, Binding{m.ID, runtimeID, m.Name, m.Identity.Role, m.Identity.Specialty})
				m.Identity.SourceMemberID = m.ID
				m.Identity.ProjectID = p.ID
				m.Identity.Instructions = fmt.Sprintf("你是 %s，角色 worker，职责：%s。项目：%s。目标：%s。验收：%s。工作目录：%s。执行分派任务并报告证据，等待验收，不扩大权限。", m.Name, m.Identity.Specialty, p.Name, p.Goal, p.Acceptance, p.Directory)
				m.ID = runtimeID
				m.Directory = p.Directory
				m.LastThreadID = ""
				m.LastDshSessionID = ""
				if e := validateMember(m); e != nil {
					return e
				}
				s.Members[runtimeID] = m
				s.Runtimes[runtimeID] = newRuntime(runtimeID)
				p.log("添加成员：" + m.Name)
			}
			s.Projects[p.ID] = p
		case "add-work":
			p, ok := s.Projects[v.ProjectID]
			if !ok || ended(p) {
				return fmt.Errorf("项目不可修改")
			}
			w := v.Work
			if strings.TrimSpace(w.Title) == "" || strings.TrimSpace(w.Detail) == "" {
				return fmt.Errorf("请填写工作项和验收要求")
			}
			found := false
			for _, b := range p.Members {
				found = found || b.ID == w.AssigneeID && b.Role == "worker"
			}
			if !found {
				return fmt.Errorf("请选择项目中的 worker")
			}
			w.ID = id()
			w.Status = "todo"
			w.Note = ""
			p.Items = append(p.Items, w)
			p.log("创建工作项：" + w.Title)
			s.Projects[p.ID] = p
		case "review":
			p, ok := s.Projects[v.ProjectID]
			if !ok || ended(p) || a.projectBusy(*s, p) {
				return fmt.Errorf("项目不存在、已结束或任务未结束")
			}
			if strings.TrimSpace(v.Text) == "" {
				return fmt.Errorf("请填写验收证据或退回原因")
			}
			found := false
			for i, w := range p.Items {
				if w.ID == v.ID {
					if w.Status != "review" && w.Status != "uncertain" {
						return fmt.Errorf("工作项尚不能验收")
					}
					found = true
					if v.Accept {
						w.Status = "accepted"
					} else {
						w.Status = "todo"
					}
					w.Note = v.Text
					p.Items[i] = w
					for _, b := range p.Members {
						if b.ID == w.AssigneeID {
							r := s.Runtimes[b.RuntimeID]
							r.Uncertain = false
							s.Runtimes[r.ID] = r
						}
					}
				}
			}
			if !found {
				return fmt.Errorf("工作项不存在")
			}
			p.log("用户验收：" + v.Text)
			s.Projects[p.ID] = p
		case "project-status":
			p, ok := s.Projects[v.ID]
			if !ok || a.projectBusy(*s, p) {
				return fmt.Errorf("项目不存在或仍有活动任务")
			}
			if v.Status != "planning" && v.Status != "active" && v.Status != "completed" && v.Status != "archived" {
				return fmt.Errorf("项目状态无效")
			}
			if v.Status == "completed" && len(p.Items) == 0 {
				return fmt.Errorf("请先创建并验收工作项")
			}
			for _, w := range p.Items {
				if w.Status == "uncertain" || v.Status == "completed" && w.Status != "accepted" {
					return fmt.Errorf("请先核实并验收工作项")
				}
			}
			for _, b := range p.Members {
				if s.Runtimes[b.RuntimeID].Uncertain {
					return fmt.Errorf("项目仍有待确认任务")
				}
			}
			p.Status = v.Status
			p.log("项目状态：" + v.Status)
			s.Projects[p.ID] = p
		case "confirm-outcome":
			r, ok := s.Runtimes[v.ID]
			if !ok || r.Running || r.Busy {
				return fmt.Errorf("请等待任务结束")
			}
			if strings.TrimSpace(v.Text) == "" {
				return fmt.Errorf("请填写核实证据")
			}
			r.Uncertain = false
			r.Status = "已人工核实"
			r.Messages = append(r.Messages, Message{id(), "system", v.Text, "text", r.SessionID, now()})
			s.Runtimes[v.ID] = r
		case "draft":
			r, ok := s.Runtimes[v.ID]
			if !ok {
				return fmt.Errorf("成员不存在")
			}
			key := v.SessionID
			if key == "" {
				key = viewedSession(r)
			}
			if e := saveSessionDraft(&r, key, v.Text); e != nil {
				return e
			}
			s.Runtimes[v.ID] = r
		default:
			return fmt.Errorf("未知业务操作")
		}
		return nil
	})
	return result, e
}
func (a *App) projectBusy(s State, p Project) bool {
	for _, b := range p.Members {
		r := s.Runtimes[b.RuntimeID]
		if r.Running || r.Busy {
			return true
		}
	}
	for _, w := range p.Items {
		if w.Status == "running" || w.Status == "submitting" {
			return true
		}
	}
	return false
}
func (a *App) updateRuntime(key string, fn func(*Runtime)) error {
	return a.mutate(func(s *State) error {
		r, ok := s.Runtimes[key]
		if !ok {
			return fmt.Errorf("成员不存在")
		}
		fn(&r)
		environment := ""
		if m, ok := s.Members[key]; ok {
			environment = m.environment().key()
		}
		normalizeSessions(&r, environment)
		s.Runtimes[key] = r
		a.refreshWork(s, key)
		return nil
	})
}
func (a *App) refreshWork(s *State, key string) {
	r := s.Runtimes[key]
	if r.Running || r.Busy {
		return
	}
	for pk, p := range s.Projects {
		for i, w := range p.Items {
			if w.Status != "running" && w.Status != "submitting" {
				continue
			}
			for _, b := range p.Members {
				if b.RuntimeID == key && b.ID == w.AssigneeID {
					if r.Uncertain || r.Error != "" || !r.Connected {
						w.Status = "uncertain"
					} else {
						w.Status = "review"
					}
					w.Note = r.Error
					p.Items[i] = w
					p.log(w.Title + "：" + w.Status)
				}
			}
		}
		s.Projects[pk] = p
	}
}
func (a *App) connectAction(key string) error {
	e := a.mutate(func(s *State) error {
		if _, ok := s.Members[key]; !ok {
			return fmt.Errorf("成员不存在")
		}
		r := s.Runtimes[key]
		if r.Connected || r.Busy {
			return fmt.Errorf("成员已经连接或正在连接")
		}
		r.Desired = true
		r.Busy = true
		r.Status = "连接中"
		s.Runtimes[key] = r
		return nil
	})
	if e == nil {
		a.reconnect(key)
	}
	return e
}
func (a *App) reconnect(key string) {
	a.mu.Lock()
	if a.connecting[key] {
		a.mu.Unlock()
		return
	}
	a.connecting[key] = true
	a.mu.Unlock()
	a.launch(func() { defer func() { a.mu.Lock(); delete(a.connecting, key); a.mu.Unlock() }(); a.connectLoop(key) })
}
func (a *App) connectLoop(key string) {
	for {
		if a.ctx.Err() != nil {
			return
		}
		s := a.Snapshot()
		r, ok := s.Runtimes[key]
		if !ok || !r.Desired {
			return
		}
		p, e := a.ensureRemote(key)
		if e == nil {
			a.updateRuntime(key, func(r *Runtime) {
				if !r.Submitted {
					r.Busy = false
				}
			})
			select {
			case <-a.ctx.Done():
				return
			case <-p.done:
			}
			select {
			case <-a.ctx.Done():
				return
			case <-time.After(time.Second):
			}
			continue
		}
		a.updateRuntime(key, func(r *Runtime) {
			r.Busy = false
			r.Connected = false
			r.Error = e.Error()
			r.Status = "连接失败，等待重试"
		})
		select {
		case <-a.ctx.Done():
			return
		case <-time.After(5 * time.Second):
		}
	}
}
