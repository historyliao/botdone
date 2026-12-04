package botdoned

import (
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	_ "modernc.org/sqlite"
)

type spec struct {
	Backend    string `json:"backend"`
	Cwd        string `json:"cwd"`
	Executable string `json:"executable"`
	Profile    string `json:"profile"`
}
type command struct {
	done     chan struct{}
	response object
}
type service struct {
	mu                sync.Mutex
	db                *sql.DB
	runners           map[string]*runner
	commands          map[string]*command
	draining          bool
	active            int
	permissionTimeout time.Duration
}
type peer struct {
	attachMu   sync.Mutex
	mu         sync.Mutex
	conn       *websocket.Conn
	out        chan object
	done       chan struct{}
	once       sync.Once
	runner     *runner
	lease      string
	subscribed bool
}

func (p *peer) close() { p.once.Do(func() { close(p.done); p.conn.Close() }) }
func (p *peer) emit(message object) {
	select {
	case <-p.done:
		return
	default:
	}
	select {
	case p.out <- message:
	default:
		p.close()
	}
}
func (p *peer) replay(message object) error {
	select {
	case <-p.done:
		return errors.New("subscriber disconnected")
	case p.out <- message:
		return nil
	}
}
func newService(root string, timeout float64) (*service, error) {
	db, e := sql.Open("sqlite", filepath.Join(root, "state.sqlite"))
	if e != nil {
		return nil, e
	}
	db.SetMaxOpenConns(1)
	for _, query := range []string{"PRAGMA busy_timeout=5000", "PRAGMA journal_mode=WAL", "PRAGMA synchronous=FULL"} {
		if _, e = db.Exec(query); e != nil {
			db.Close()
			return nil, e
		}
	}
	var v int
	if e = db.QueryRow("PRAGMA user_version").Scan(&v); e != nil || v > 1 {
		db.Close()
		return nil, fmt.Errorf("unsupported daemon database schema")
	}
	_, e = db.Exec(`CREATE TABLE IF NOT EXISTS runs(bot TEXT PRIMARY KEY,run TEXT NOT NULL,spec TEXT NOT NULL,snapshot TEXT NOT NULL);
 CREATE TABLE IF NOT EXISTS events(bot TEXT,run TEXT,seq INTEGER,payload TEXT NOT NULL,PRIMARY KEY(bot,run,seq));
 CREATE TABLE IF NOT EXISTS commands(bot TEXT,request TEXT,run TEXT NOT NULL,response TEXT,PRIMARY KEY(bot,request));PRAGMA user_version=1;`)
	if e != nil {
		db.Close()
		return nil, e
	}
	if e = os.Chmod(filepath.Join(root, "state.sqlite"), 0600); e != nil {
		db.Close()
		return nil, e
	}
	return &service{db: db, runners: map[string]*runner{}, commands: map[string]*command{}, permissionTimeout: time.Duration(timeout * float64(time.Second))}, nil
}
func (s *service) control(method string) (object, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	busy := s.active > 0
	for _, r := range s.runners {
		r.mu.Lock()
		busy = busy || r.running || len(r.permissions) > 0
		r.mu.Unlock()
	}
	switch method {
	case "status":
	case "resume":
		s.draining = false
	case "prepare-upgrade":
		if busy {
			return nil, fmt.Errorf("busy: tasks, requests or approvals are active; upgrade deferred")
		}
		s.draining = true
	default:
		return nil, fmt.Errorf("unknown control command")
	}
	return object{"version": version, "protocol": protocol, "busy": busy, "draining": s.draining}, nil
}
func (s *service) socket(w http.ResponseWriter, req *http.Request) {
	upgrade := websocket.Upgrader{ReadBufferSize: 4096, WriteBufferSize: 4096, CheckOrigin: func(r *http.Request) bool { return r.Header.Get("Origin") == "" }}
	conn, e := upgrade.Upgrade(w, req, nil)
	if e != nil {
		return
	}
	p := &peer{conn: conn, out: make(chan object, 128), done: make(chan struct{})}
	conn.SetReadLimit(maxMessage)
	go func() {
		defer p.close()
		for {
			select {
			case <-p.done:
				return
			case message := <-p.out:
				conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
				if conn.WriteJSON(message) != nil {
					return
				}
			}
		}
	}()
	defer func() {
		p.close()
		p.mu.Lock()
		r := p.runner
		p.mu.Unlock()
		if r != nil {
			r.mu.Lock()
			delete(r.peers, p)
			r.mu.Unlock()
		}
	}()
	for {
		var message object
		if conn.ReadJSON(&message) != nil {
			return
		}
		go func(m object) {
			result, e := s.dispatch(p, text(m["method"]), obj(m["params"]))
			response := object{"id": m["id"], "result": result}
			if e != nil {
				response = wireError(e)
				response["id"] = m["id"]
			}
			if _, ok := m["id"]; ok {
				p.emit(response)
			}
		}(message)
	}
}
func (s *service) dispatch(p *peer, method string, params object) (object, error) {
	s.mu.Lock()
	mutation := method != "bots/subscribe" && method != "bots/snapshot" && method != "bots/detach"
	if mutation && s.draining {
		s.mu.Unlock()
		return nil, fmt.Errorf("botdoned is preparing an upgrade; reconnect after restart")
	}
	if mutation {
		s.active++
	}
	s.mu.Unlock()
	if mutation {
		defer func() { s.mu.Lock(); s.active--; s.mu.Unlock() }()
	}
	if method == "bots/attach" {
		p.attachMu.Lock()
		defer p.attachMu.Unlock()
		p.mu.Lock()
		already := p.runner != nil
		p.mu.Unlock()
		if already {
			return nil, fmt.Errorf("client already attached")
		}

		if number(params["version"]) != protocol {
			return nil, fmt.Errorf("incompatible bots management protocol")
		}
		bot := text(params["botId"])
		if !regexp.MustCompile(`^[A-Fa-f0-9-]{32,36}$`).MatchString(bot) {
			return nil, fmt.Errorf("invalid Bot identity")
		}
		value := obj(params["spec"])
		sp := spec{text(value["backend"]), text(value["cwd"]), text(value["executable"]), text(value["profile"])}
		if (sp.Backend != "codex" && sp.Backend != "dsh") || !filepath.IsAbs(sp.Cwd) || sp.Executable == "" || strings.ContainsAny(sp.Executable, "\x00\n") || (strings.Contains(sp.Executable, "/") && !filepath.IsAbs(sp.Executable)) || !regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`).MatchString(sp.Profile) {
			return nil, fmt.Errorf("invalid backend configuration")
		}
		resume := text(params["resumeSessionId"])
		if len(resume) > 4096 {
			return nil, fmt.Errorf("invalid saved session identity")
		}
		s.mu.Lock()
		r := s.runners[bot]
		if r != nil {
			r.mu.Lock()
			dead := r.dead
			same := r.spec == sp
			r.mu.Unlock()
			if !dead && !same {
				s.mu.Unlock()
				return nil, fmt.Errorf("stop the old Bot before changing configuration")
			}
			if dead {
				r = nil
			}
		}
		if r == nil {
			r = newRunner(s, bot, sp, resume, params["taskUncertain"] == true)
			s.runners[bot] = r
			go r.start()
		}
		s.mu.Unlock()
		<-r.ready
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.startError != nil {
			return nil, r.startError
		}
		if r.dead {
			return nil, fmt.Errorf("backend exited: %s", r.diagnostic)
		}
		p.mu.Lock()
		p.runner = r
		p.mu.Unlock()
		r.peers[p] = true
		ownerClosed := r.owner == nil
		if !ownerClosed {
			select {
			case <-r.owner.done:
				ownerClosed = true
			default:
			}
		}
		if ownerClosed {
			r.owner = p
			p.lease = identity()
		}
		return object{"version": protocol, "lease": nullable(p.lease), "initialization": r.initialized, "snapshot": r.snapshotLocked()}, nil
	}
	p.mu.Lock()
	r := p.runner
	p.mu.Unlock()
	if r == nil {
		return nil, fmt.Errorf("attach first")
	}
	if method == "bots/subscribe" {
		r.mu.Lock()
		defer r.mu.Unlock()
		cursor := int64(0)
		if text(params["runId"]) == r.run {
			cursor = number(params["after"])
		}
		if cursor < 0 || cursor > r.seq {
			return nil, fmt.Errorf("invalid event cursor")
		}
		rows, e := s.db.Query("SELECT seq,payload FROM events WHERE bot=? AND run=? AND seq>? ORDER BY seq", r.bot, r.run, cursor)
		if e != nil {
			return nil, e
		}
		for rows.Next() {
			var seq int64
			var payload string
			if e = rows.Scan(&seq, &payload); e != nil {
				rows.Close()
				return nil, e
			}
			var message object
			if e = jsonDecode(payload, &message); e != nil {
				rows.Close()
				return nil, e
			}
			if e = p.replay(object{"method": "bots/event", "params": object{"runId": r.run, "seq": seq, "message": message}}); e != nil {
				rows.Close()
				return nil, e
			}
		}
		e = rows.Err()
		rows.Close()
		if e != nil {
			return nil, e
		}
		p.subscribed = true
		for context, permission := range r.permissions {
			m := clone(permission.message)
			m["id"] = context
			p.emit(object{"method": "bots/permission", "params": object{"message": m}})
		}
		p.emit(object{"method": "bots/snapshot", "params": r.snapshotLocked()})
		return object{}, nil
	}
	if method == "bots/snapshot" {
		r.mu.Lock()
		defer r.mu.Unlock()
		return r.snapshotLocked(), nil
	}
	if method == "bots/detach" {
		p.close()
		return object{}, nil
	}
	r.mu.Lock()
	valid := r.owner == p && p.lease != "" && text(params["lease"]) == p.lease
	r.mu.Unlock()
	if !valid {
		return nil, fmt.Errorf("Bot is controlled by another client or lease expired")
	}
	if method == "bots/stop" {
		return object{}, r.stop(params["force"] == true)
	}
	if method != "bots/backend" {
		return nil, fmt.Errorf("unsupported bots method")
	}
	request := text(params["requestId"])
	if request == "" || len(request) > 200 {
		return nil, fmt.Errorf("invalid request identity")
	}
	key := r.bot + ":" + request
	s.mu.Lock()
	if pending := s.commands[key]; pending != nil {
		s.mu.Unlock()
		<-pending.done
		return pending.response, nil
	}
	var saved sql.NullString
	e := s.db.QueryRow("SELECT response FROM commands WHERE bot=? AND request=?", r.bot, request).Scan(&saved)
	if e == nil {
		s.mu.Unlock()
		if !saved.Valid {
			return nil, fmt.Errorf("submission outcome is uncertain; inspect before retrying")
		}
		var response object
		e = jsonDecode(saved.String, &response)
		return response, e
	}
	if e != sql.ErrNoRows {
		s.mu.Unlock()
		return nil, e
	}
	if _, e = s.db.Exec("INSERT INTO commands VALUES(?,?,?,NULL)", r.bot, request, r.run); e != nil {
		s.mu.Unlock()
		return nil, e
	}
	pending := &command{done: make(chan struct{})}
	s.commands[key] = pending
	s.mu.Unlock()
	message := obj(params["message"])
	result, e := r.execute(message)
	response := object{"result": result}
	if e != nil {
		response = wireError(e)
	}
	_, writeErr := s.db.Exec("UPDATE commands SET response=? WHERE bot=? AND request=?", encoded(response), r.bot, request)
	if writeErr != nil {
		response = wireError(fmt.Errorf("cannot persist task result: %w", writeErr))
	}
	s.mu.Lock()
	pending.response = response
	close(pending.done)
	delete(s.commands, key)
	s.mu.Unlock()
	return response, nil
}
func (s *service) stopAll() {
	s.mu.Lock()
	all := make([]*runner, 0, len(s.runners))
	for _, r := range s.runners {
		all = append(all, r)
	}
	s.mu.Unlock()
	for _, r := range all {
		r.stop(true)
	}
}
