package control

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"github.com/gorilla/websocket"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type HTTP struct {
	App           *App
	Token, Origin string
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
	if r.URL.Path == "/api/auth" && r.Method == "POST" {
		if !validOrigin {
			http.Error(w, "Origin 不匹配", 403)
			return
		}
		var v struct {
			Token string `json:"token"`
		}
		if json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&v) != nil || subtle.ConstantTimeCompare([]byte(v.Token), []byte(h.Token)) != 1 {
			http.Error(w, "登录凭据无效", 401)
			return
		}
		http.SetCookie(w, &http.Cookie{Name: "botdone_session", Value: h.Token, Path: "/", HttpOnly: true, Secure: origin.Scheme == "https", SameSite: http.SameSiteStrictMode})
		w.WriteHeader(204)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/api/") {
		cookie, e := r.Cookie("botdone_session")
		if e != nil || subtle.ConstantTimeCompare([]byte(cookie.Value), []byte(h.Token)) != 1 {
			http.Error(w, "请使用 Server 启动时提供的访问链接登录", 401)
			return
		}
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
