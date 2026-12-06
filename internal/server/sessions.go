package server

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

type Session struct {
	ID        string `json:"id"`
	Title     string `json:"title"`
	Preview   string `json:"preview,omitempty"`
	CreatedAt string `json:"createdAt"`
	UpdatedAt string `json:"updatedAt"`
	Draft     string `json:"draft,omitempty"`
	// Environment records which execution target created the session. Empty
	// means the session belongs to the member's current environment.
	Environment string `json:"environment,omitempty"`
	Foreign     bool   `json:"foreign,omitempty"`
}

func viewedSession(r Runtime) string {
	if r.ViewedSessionID != "" {
		return r.ViewedSessionID
	}
	return r.SessionID
}
func sessionIndex(r *Runtime, key string) int {
	for i := range r.Sessions {
		if r.Sessions[i].ID == key {
			return i
		}
	}
	return -1
}
func normalizeSessions(r *Runtime, environment string) {
	indices := map[string]int{}
	for i, s := range r.Sessions {
		indices[s.ID] = i
	}
	ensure := func(key, at string) int {
		if i, ok := indices[key]; ok {
			return i
		}
		i := len(r.Sessions)
		r.Sessions = append(r.Sessions, Session{ID: key, CreatedAt: at, UpdatedAt: at, Environment: environment})
		indices[key] = i
		return i
	}
	for _, m := range r.Messages {
		if m.SessionID == "" {
			continue
		}
		i := ensure(m.SessionID, m.At)
		s := &r.Sessions[i]
		if s.CreatedAt == "" || m.At != "" && timestampBefore(m.At, s.CreatedAt) {
			s.CreatedAt = m.At
		}
		if s.UpdatedAt == "" || timestampBefore(s.UpdatedAt, m.At) {
			s.UpdatedAt = m.At
		}
		if m.Role == "user" && s.Title == "" {
			s.Title = compactText(strings.Join(strings.Fields(m.Text), " "), 48)
		}
		if (m.Role == "user" || m.Role == "assistant") && m.Text != "" {
			s.Preview = compactText(strings.Join(strings.Fields(m.Text), " "), 90)
		}
	}
	if r.SessionID != "" {
		ensure(r.SessionID, now())
	}
	if environment != "" {
		for i := range r.Sessions {
			if r.Sessions[i].Environment == "" {
				r.Sessions[i].Environment = environment
			}
		}
	}
	sort.SliceStable(r.Sessions, func(i, j int) bool { return timestampBefore(r.Sessions[j].UpdatedAt, r.Sessions[i].UpdatedAt) })
}
func timestampBefore(a, b string) bool {
	x, e1 := time.Parse(time.RFC3339Nano, a)
	y, e2 := time.Parse(time.RFC3339Nano, b)
	if e1 == nil && e2 == nil {
		return x.Before(y)
	}
	return a < b
}
func saveSessionDraft(r *Runtime, key, text string) error {
	if key != "" {
		i := sessionIndex(r, key)
		if i < 0 {
			return fmt.Errorf("会话不属于该成员")
		}
		r.Sessions[i].Draft = text
	}
	if key == viewedSession(*r) {
		r.Draft = text
	}
	return nil
}
func selectSession(r *Runtime, key string) error {
	i := sessionIndex(r, key)
	if i < 0 {
		return fmt.Errorf("会话不属于该成员")
	}
	if e := saveSessionDraft(r, viewedSession(*r), r.Draft); e != nil {
		return e
	}
	r.ViewedSessionID = key
	r.Draft = r.Sessions[i].Draft
	return nil
}
func (a *App) openSession(v Action) error {
	return a.mutate(func(s *State) error {
		r, ok := s.Runtimes[v.ID]
		if !ok {
			return fmt.Errorf("成员不存在")
		}
		if e := selectSession(&r, v.SessionID); e != nil {
			return e
		}
		s.Runtimes[v.ID] = r
		return nil
	})
}
