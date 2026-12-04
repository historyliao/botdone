package server

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"fmt"
	"github.com/gorilla/websocket"
	"net/http"
	"net/url"
	"os/exec"
	"sync"
	"time"
)

type response struct {
	value Object
	err   error
}
type remote struct {
	app     *App
	key     string
	mu      sync.Mutex
	writeMu sync.Mutex
	pending map[string]chan response
	conn    *websocket.Conn
	tunnel  *exec.Cmd
	ready   chan struct{}
	done    chan struct{}
	once    sync.Once
	reap    sync.Once
	err     error
	lease   string
	initial Object
	run     string
}

func (p *remote) close() {
	p.once.Do(func() {
		close(p.done)
		p.mu.Lock()
		if p.conn != nil {
			p.conn.Close()
		}
		if p.tunnel != nil && p.tunnel.Process != nil {
			p.tunnel.Process.Kill()
		}
		p.mu.Unlock()
	})
}
func (p *remote) waitTunnel() {
	p.reap.Do(func() {
		p.mu.Lock()
		t := p.tunnel
		p.mu.Unlock()
		if t != nil {
			t.Wait()
		}
	})
}
func (p *remote) call(ctx context.Context, method string, params Object) (Object, error) {
	key := id()
	ch := make(chan response, 1)
	p.mu.Lock()
	p.pending[key] = ch
	conn := p.conn
	p.mu.Unlock()
	defer func() { p.mu.Lock(); delete(p.pending, key); p.mu.Unlock() }()
	if conn == nil {
		return nil, fmt.Errorf("连接未建立")
	}
	p.writeMu.Lock()
	conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
	e := conn.WriteJSON(Object{"jsonrpc": "2.0", "id": key, "method": method, "params": params})
	p.writeMu.Unlock()
	if e != nil {
		return nil, e
	}
	select {
	case r := <-ch:
		return r.value, r.err
	case <-p.done:
		return nil, fmt.Errorf("远端连接中断，提交结果需核实")
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
func (p *remote) backend(message Object, long bool) (Object, error) {
	ctx := p.app.ctx
	var cancel context.CancelFunc
	if !long {
		ctx, cancel = context.WithTimeout(ctx, 35*time.Second)
		defer cancel()
	}
	r, e := p.call(ctx, "bots/backend", Object{"lease": p.lease, "requestId": id(), "message": message})
	if e != nil {
		return nil, e
	}
	if er := obj(r["error"]); len(er) > 0 {
		return nil, fmt.Errorf("%s", str(er["message"]))
	}
	return obj(r["result"]), nil
}
func (a *App) ensureRemote(key string) (*remote, error) {
	a.mu.Lock()
	existing := a.peers[key]
	if existing != nil {
		a.mu.Unlock()
		select {
		case <-existing.ready:
			return existing, existing.err
		case <-a.ctx.Done():
			return nil, a.ctx.Err()
		}
	}
	m, ok := a.state.Members[key]
	r := a.state.Runtimes[key]
	if !ok {
		a.mu.Unlock()
		return nil, fmt.Errorf("成员不存在")
	}
	p := &remote{app: a, key: key, pending: map[string]chan response{}, ready: make(chan struct{}), done: make(chan struct{})}
	a.peers[key] = p
	a.mu.Unlock()
	m, e := a.discover(m)
	var ep endpoint
	if e == nil {
		ep, e = a.deploy(m)
	}
	select {
	case <-p.done:
		e = fmt.Errorf("连接已取消")
	default:
	}
	if e == nil {
		e = p.open(m, ep, r)
	}
	p.err = e
	close(p.ready)
	if e != nil {
		p.close()
		p.waitTunnel()
		a.mu.Lock()
		if a.peers[key] == p {
			delete(a.peers, key)
		}
		a.mu.Unlock()
		return nil, e
	}
	return p, nil
}
func (p *remote) open(m Member, ep endpoint, saved Runtime) error {
	select {
	case <-p.done:
		return fmt.Errorf("连接已取消")
	default:
	}
	raw, e := base64.StdEncoding.DecodeString(ep.Certificate)
	if e != nil {
		return e
	}
	cert, e := x509.ParseCertificate(raw)
	if e != nil {
		return e
	}
	roots := x509.NewCertPool()
	roots.AddCert(cert)
	address, e := url.Parse(ep.URL)
	if e != nil || address.Scheme != "wss" || address.Host == "" || ep.Token == "" {
		return fmt.Errorf("远端 WSS 信息无效")
	}
	if m.DaemonURL != "" {
		address, e = url.Parse(m.DaemonURL)
		if e != nil {
			return e
		}
	} else {
		local, cmd, e := p.app.tunnel(m, address.Hostname(), address.Port())
		if e != nil {
			return e
		}
		p.mu.Lock()
		p.tunnel = cmd
		p.mu.Unlock()
		select {
		case <-p.done:
			cmd.Process.Kill()
			p.waitTunnel()
			return fmt.Errorf("连接已取消")
		default:
		}
		address.Host = local
		address.Path = "/ws"
	}
	dialer := websocket.Dialer{HandshakeTimeout: 20 * time.Second, TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, InsecureSkipVerify: true, VerifyConnection: func(cs tls.ConnectionState) error {
		if len(cs.PeerCertificates) == 0 || !bytes.Equal(cs.PeerCertificates[0].Raw, raw) {
			return fmt.Errorf("botdoned 证书与 SSH 提供的身份不一致")
		}
		_, e := cs.PeerCertificates[0].Verify(x509.VerifyOptions{Roots: roots})
		return e
	}}}
	ctx, cancel := context.WithTimeout(p.app.ctx, 180*time.Second)
	defer cancel()
	conn, _, e := dialer.DialContext(ctx, address.String(), http.Header{"Authorization": []string{"Bearer " + ep.Token}})
	if e != nil {
		return e
	}
	conn.SetReadLimit(16 << 20)
	p.mu.Lock()
	p.conn = conn
	p.mu.Unlock()
	select {
	case <-p.done:
		conn.Close()
		p.mu.Lock()
		tunnel := p.tunnel
		p.mu.Unlock()
		if tunnel != nil {
			tunnel.Process.Kill()
			p.waitTunnel()
		}
		return fmt.Errorf("连接已取消")
	default:
	}
	p.app.launch(p.read)
	resume := saved.SessionID
	if resume == "" {
		resume = m.LastThreadID
		if m.Backend == "dsh" {
			resume = m.LastDshSessionID
		}
	}
	attached, e := p.call(ctx, "bots/attach", Object{"version": 1, "botId": m.ID, "resumeSessionId": resume, "taskUncertain": saved.Uncertain, "spec": Object{"backend": m.Backend, "executable": m.executable(), "cwd": m.Directory, "profile": m.DshProfile}})
	if e != nil {
		return e
	}
	p.lease = str(attached["lease"])
	if p.lease == "" {
		return fmt.Errorf("该成员被另一个客户端控制，请先断开旧客户端")
	}
	p.initial = obj(attached["initialization"])
	snap := obj(attached["snapshot"])
	p.run = str(snap["runId"])
	if e = p.app.updateRuntime(m.ID, func(r *Runtime) {
		if r.RunID != p.run {
			r.Sequence = 0
		}
		r.RunID = p.run
		r.Connected = true
		r.Error = ""
		r.Permissions = map[string]Object{}
		r.SessionID = str(snap["sessionId"])
		r.Running = snap["running"] == true
		r.Uncertain = r.Uncertain || snap["uncertain"] == true
		r.Status = "已连接"
	}); e != nil {
		return e
	}
	_, e = p.call(ctx, "bots/subscribe", Object{"runId": p.run, "after": func() int64 {
		if saved.RunID == p.run {
			return saved.Sequence
		}
		return 0
	}()})
	if e != nil {
		return e
	}
	return nil
}
func (p *remote) read() {
	defer func() {
		p.close()
		p.waitTunnel()
		a := p.app
		a.mu.Lock()
		if a.peers[p.key] == p {
			delete(a.peers, p.key)
		}
		a.mu.Unlock()
		if a.ctx.Err() != nil {
			return
		}
		<-p.ready
		if p.err != nil {
			return
		}
		a.updateRuntime(p.key, func(r *Runtime) {
			r.Connected = false
			r.Uncertain = r.Uncertain || r.Running || r.Submitted
			r.Running = false
			r.Busy = false
			r.Status = "连接中断"
			r.Error = "远端连接中断，任务不会自动重发"
			r.Permissions = map[string]Object{}
		})
		a.reconnect(p.key)
	}()
	for {
		var message Object
		if p.conn.ReadJSON(&message) != nil {
			return
		}
		if str(message["method"]) == "" {
			p.mu.Lock()
			ch := p.pending[str(message["id"])]
			p.mu.Unlock()
			if ch != nil {
				r := response{value: obj(message["result"])}
				if message["error"] != nil {
					r.err = fmt.Errorf("%s", str(obj(message["error"])["message"]))
				}
				select {
				case ch <- r:
				default:
				}
			}
		} else {
			if message["method"] == "bots/permission" {
				obj(message["params"])["runId"] = p.run
			}
			if e := p.app.remoteEvent(p.key, message); e != nil {
				return
			}
		}
	}
}
func (a *App) detach(key string) error {
	e := a.updateRuntime(key, func(r *Runtime) { r.Desired = false; r.Connected = false; r.Status = "已暂离" })
	if e != nil {
		return e
	}
	a.mu.Lock()
	p := a.peers[key]
	a.mu.Unlock()
	if p != nil {
		p.close()
	}
	return nil
}
