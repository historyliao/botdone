package server

import (
	"encoding/json"
	"fmt"
	"github.com/gorilla/websocket"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type HTTP struct {
	App    *App
	Origin string
}

func (h HTTP) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	origin, e := url.Parse(h.Origin)
	if e != nil || r.Host != origin.Host {
		http.Error(w, "无效 Host", http.StatusForbidden)
		return
	}
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'")
	validOrigin := r.Header.Get("Origin") == h.Origin
	if strings.HasPrefix(r.URL.Path, "/api/") {
		if r.Method != "GET" && !validOrigin {
			http.Error(w, "Origin 不匹配", 403)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		switch r.URL.Path {
		case "/api/state":
			if r.Method != "GET" {
				http.Error(w, "Method not allowed", 405)
				return
			}
			writeJSON(w, 200, h.App.Snapshot())
		case "/api/actions":
			if r.Method != "POST" {
				http.Error(w, "Method not allowed", 405)
				return
			}
			var v Action
			dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
			dec.DisallowUnknownFields()
			if e := dec.Decode(&v); e != nil {
				writeJSON(w, 400, Object{"error": "请求格式无效"})
				return
			}
			result, e := h.App.Action(v)
			if e != nil {
				writeJSON(w, 409, Object{"error": e.Error()})
				return
			}
			writeJSON(w, 200, Object{"result": result})
		case "/api/events":
			if !validOrigin {
				http.Error(w, "Origin 不匹配", 403)
				return
			}
			h.events(w, r)
		default:
			http.NotFound(w, r)
		}
		return
	}
	if r.Method != "GET" && r.Method != "HEAD" {
		http.Error(w, "Method not allowed", 405)
		return
	}
	root := h.App.config.Web
	target := filepath.Join(root, filepath.Clean("/"+r.URL.Path))
	if _, e := os.Stat(target); os.IsNotExist(e) && filepath.Ext(r.URL.Path) == "" {
		r.URL.Path = "/"
	}
	http.FileServer(http.Dir(root)).ServeHTTP(w, r)
}
func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}
func (h HTTP) events(w http.ResponseWriter, r *http.Request) {
	u := websocket.Upgrader{CheckOrigin: func(r *http.Request) bool { return r.Header.Get("Origin") == h.Origin }}
	c, e := u.Upgrade(w, r, nil)
	if e != nil {
		return
	}
	defer c.Close()
	ch := make(chan struct{}, 1)
	h.App.mu.Lock()
	h.App.watchers[ch] = true
	h.App.mu.Unlock()
	defer func() { h.App.mu.Lock(); delete(h.App.watchers, ch); h.App.mu.Unlock() }()
	done := make(chan struct{})
	go func() {
		defer close(done)
		c.SetReadLimit(1024)
		c.SetReadDeadline(time.Now().Add(70 * time.Second))
		c.SetPongHandler(func(string) error { return c.SetReadDeadline(time.Now().Add(70 * time.Second)) })
		for {
			if _, _, e := c.ReadMessage(); e != nil {
				return
			}
		}
	}()
	ch <- struct{}{}
	tick := time.NewTicker(25 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-done:
			return
		case <-h.App.ctx.Done():
			return
		case <-ch:
			c.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if c.WriteJSON(Object{"type": "invalidate"}) != nil {
				return
			}
		case <-tick.C:
			if c.WriteControl(websocket.PingMessage, []byte{}, time.Now().Add(10*time.Second)) != nil {
				return
			}
		}
	}
}
func (h HTTP) Validate() error {
	u, e := url.Parse(h.Origin)
	if e != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") {
		return fmt.Errorf("无效服务 Origin")
	}
	return nil
}
