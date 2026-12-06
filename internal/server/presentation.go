package server

func decorate(s *State) {
	for key, m := range s.Members {
		m.Connection = m.connection()
		s.Members[key] = m
	}
	for key, r := range s.Runtimes {
		m := s.Members[key]
		environment := m.environment().key()
		for i := range r.Sessions {
			r.Sessions[i].Foreign = r.Sessions[i].Environment != "" && r.Sessions[i].Environment != environment
		}
		r.Actions = []string{"open-session", "sessions", "draft", "service-status", "service-logs", "service-restart"}
		if !r.Desired && !r.Connected && !r.Busy {
			r.Actions = append(r.Actions, "connect")
		}
		if r.Desired || r.Connected {
			r.Actions = append(r.Actions, "disconnect")
		}
		if r.Connected && r.Running {
			r.Actions = append(r.Actions, "cancel")
		}
		if !r.Running && !r.Busy {
			r.Actions = append(r.Actions, "stop-instance")
			if r.Uncertain {
				r.Actions = append(r.Actions, "confirm-outcome")
			}
		}
		if s.gate(m) == nil && !r.Busy && !r.Running && !r.Uncertain {
			r.Actions = append(r.Actions, "send", "new-session", "resume-session")
		}
		if !r.Connected && !r.Desired && !busy(r) && m.Identity.ProjectID == "" {
			r.Actions = append(r.Actions, "edit")
			associated := false
			for _, p := range s.Projects {
				for _, b := range p.Members {
					associated = associated || b.ID == key
				}
			}
			if !associated && r.RunID == "" {
				r.Actions = append(r.Actions, "delete-member")
			}
		}
		for _, prompt := range r.Permissions {
			prompt["choices"] = permissionChoices(prompt)
			prompt["presentation"] = permissionView(prompt, r)
		}
		r.Chat = chatEntries(r)
		s.Runtimes[key] = r
	}
	for key, p := range s.Projects {
		active := false
		for _, b := range p.Members {
			r := s.Runtimes[b.RuntimeID]
			active = active || r.Running || r.Busy
		}
		for _, w := range p.Items {
			active = active || w.Status == "running" || w.Status == "submitting"
		}
		for i, w := range p.Items {
			w.Actions = []string{}
			if !ended(p) && !active {
				if w.Status == "review" || w.Status == "uncertain" {
					w.Actions = append(w.Actions, "review")
				}
				if w.Status == "todo" {
					for _, b := range p.Members {
						if b.ID == w.AssigneeID && s.gate(s.Members[b.RuntimeID]) == nil {
							w.Actions = append(w.Actions, "dispatch")
						}
					}
				}
			}
			p.Items[i] = w
		}
		s.Projects[key] = p
	}
}

type choice struct {
	ID   string `json:"optionId"`
	Name string `json:"name"`
}

func permissionChoices(p Object) []choice {
	params := obj(p["params"])
	switch str(p["method"]) {
	case "session/request_permission":
		var choices []choice
		if options, ok := params["options"].([]any); ok {
			for _, v := range options {
				o := obj(v)
				choices = append(choices, choice{str(o["optionId"]), str(o["name"])})
			}
		}
		return choices
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
		choices := []choice{}
		allowed, ok := params["availableDecisions"].([]any)
		if !ok || len(allowed) == 0 {
			return []choice{{"accept", "允许一次"}, {"decline", "拒绝"}}
		}
		for _, v := range allowed {
			switch str(v) {
			case "accept":
				choices = append(choices, choice{"accept", "允许一次"})
			case "decline", "cancel":
				choices = append(choices, choice{str(v), "拒绝"})
			}
		}
		return choices
	case "item/tool/requestUserInput":
		return []choice{{"submit", "提交回答"}, {"cancel", "取消回答"}}
	default:
		return []choice{{"reject", "拒绝不支持的请求"}}
	}
}
