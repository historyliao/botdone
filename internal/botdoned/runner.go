package botdoned

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

func jsonDecode(s string, v any) error { return json.Unmarshal([]byte(s), v) }
func clone(m object) object {
	copy := object{}
	for k, v := range m {
		copy[k] = v
	}
	return copy
}
func nullable(s string) any {
	if s == "" {
		return nil
	}
	return s
}

type permission struct {
	message  object
	deadline time.Time
}
type reply struct {
	value object
	err   error
}
type runner struct {
	mu                               sync.Mutex
	writeMu                          sync.Mutex
	service                          *service
	bot, run                         string
	spec                             spec
	seq                              int64
	session, turn, model, diagnostic string
	running, uncertain, dead         bool
	config                           any
	initialized                      object
	permissions                      map[string]permission
	peers                            map[*peer]bool
	owner                            *peer
	pending                          map[string]chan reply
	serial                           int
	process                          *exec.Cmd
	input                            io.WriteCloser
	ready, exited                    chan struct{}
	startError                       error
}

func newRunner(s *service, bot string, sp spec, resume string, uncertain bool) *runner {
	r := &runner{service: s, bot: bot, run: identity(), spec: sp, session: resume, uncertain: uncertain, config: []any{}, initialized: object{}, permissions: map[string]permission{}, peers: map[*peer]bool{}, pending: map[string]chan reply{}, ready: make(chan struct{}), exited: make(chan struct{})}
	var priorSpec, state string
	var decodedSpec spec
	if s.db.QueryRow("SELECT spec,snapshot FROM runs WHERE bot=?", bot).Scan(&priorSpec, &state) == nil && jsonDecode(priorSpec, &decodedSpec) == nil && decodedSpec == sp {
		var previous object
		if jsonDecode(state, &previous) == nil {
			r.session = text(previous["sessionId"])
			r.config = previous["configOptions"]
			r.model = text(previous["model"])
			r.uncertain = previous["running"] == true || previous["uncertain"] == true
		}
	}
	return r
}
func (r *runner) snapshotLocked() object {
	return object{"botId": r.bot, "runId": r.run, "seq": r.seq, "sessionId": nullable(r.session), "turnId": nullable(r.turn), "running": r.running, "uncertain": r.uncertain, "dead": r.dead, "configOptions": r.config, "model": r.model, "diagnostic": r.diagnostic}
}
func (r *runner) recordLocked(message object) (err error) {
	defer func() {
		if err != nil {
			r.dead = true
			r.uncertain = true
			if r.process != nil && r.process.Process != nil {
				r.process.Process.Signal(syscall.SIGTERM)
			}
		}
	}()
	next := r.seq + 1
	tx, e := r.service.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if _, e = tx.Exec("INSERT INTO events VALUES(?,?,?,?)", r.bot, r.run, next, encoded(message)); e != nil {
		return e
	}
	r.seq = next
	if _, e = tx.Exec("INSERT OR REPLACE INTO runs VALUES(?,?,?,?)", r.bot, r.run, encoded(r.spec), encoded(r.snapshotLocked())); e != nil {
		return e
	}
	if e = tx.Commit(); e != nil {
		r.dead = true
		r.uncertain = true
		if r.process != nil && r.process.Process != nil {
			r.process.Process.Signal(syscall.SIGTERM)
		}
		return e
	}
	for p := range r.peers {
		if p.subscribed {
			p.emit(object{"method": "bots/event", "params": object{"runId": r.run, "seq": r.seq, "message": message}})
		}
	}
	return nil
}
func (r *runner) stateLocked() error {
	return r.recordLocked(object{"method": "bots/state", "params": r.snapshotLocked()})
}
func (r *runner) write(message object) error {
	r.writeMu.Lock()
	defer r.writeMu.Unlock()
	r.mu.Lock()
	input := r.input
	dead := r.dead
	r.mu.Unlock()
	if input == nil || dead {
		return fmt.Errorf("backend disconnected; task outcome may be uncertain")
	}
	return json.NewEncoder(input).Encode(message)
}
func (r *runner) call(method string, params object, timeout time.Duration) (object, error) {
	r.mu.Lock()
	r.serial++
	id := fmt.Sprintf("backend-%d", r.serial)
	result := make(chan reply, 1)
	r.pending[id] = result
	r.mu.Unlock()
	defer func() { r.mu.Lock(); delete(r.pending, id); r.mu.Unlock() }()
	if e := r.write(object{"jsonrpc": "2.0", "id": id, "method": method, "params": params}); e != nil {
		return nil, e
	}
	var timer <-chan time.Time
	var t *time.Timer
	if timeout > 0 {
		t = time.NewTimer(timeout)
		defer t.Stop()
		timer = t.C
	}
	select {
	case response := <-result:
		return response.value, response.err
	case <-timer:
		return nil, fmt.Errorf("%s timed out; outcome is uncertain", method)
	}
}
func (r *runner) start() {
	defer close(r.ready)
	fail := func(e error) {
		r.mu.Lock()
		r.startError = e
		r.dead = true
		r.uncertain = r.uncertain || r.running
		input := r.input
		r.mu.Unlock()
		if input != nil {
			input.Close()
		}
		if r.process != nil && r.process.Process != nil {
			syscall.Kill(-r.process.Process.Pid, syscall.SIGTERM)
		}
	}
	args := []string{"app-server", "--listen", "stdio://"}
	if r.spec.Backend == "dsh" {
		args = []string{"--profile", r.spec.Profile}
	}
	process := exec.Command(r.spec.Executable, args...)
	process.Dir = r.spec.Cwd
	process.Env = os.Environ()
	process.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if filepath.IsAbs(r.spec.Executable) {
		path := filepath.Dir(r.spec.Executable) + ":" + os.Getenv("PATH")
		process.Env = append(process.Env, "PATH="+path)
	}
	input, e := process.StdinPipe()
	if e != nil {
		fail(e)
		return
	}
	output, e := process.StdoutPipe()
	if e != nil {
		fail(e)
		return
	}
	stderr, e := process.StderrPipe()
	if e != nil {
		fail(e)
		return
	}
	r.mu.Lock()
	r.process = process
	r.input = input
	r.mu.Unlock()
	if e = process.Start(); e != nil {
		fail(e)
		close(r.exited)
		return
	}
	var readers sync.WaitGroup
	readers.Add(2)
	go func() { defer readers.Done(); r.read(output) }()
	go func() {
		defer readers.Done()
		b := make([]byte, 4096)
		for {
			n, e := stderr.Read(b)
			if n > 0 {
				r.mu.Lock()
				r.diagnostic = bounded(r.diagnostic + string(b[:n]))
				r.mu.Unlock()
			}
			if e != nil {
				return
			}
		}
	}()
	go func() {
		readers.Wait()
		process.Wait()
		r.mu.Lock()
		r.dead = true
		r.uncertain = r.uncertain || r.running
		r.running = false
		r.permissions = map[string]permission{}
		for _, pending := range r.pending {
			select {
			case pending <- reply{err: fmt.Errorf("backend disconnected; task outcome uncertain")}:
			default:
			}
		}
		r.stateLocked()
		r.mu.Unlock()
		close(r.exited)
	}()
	params := object{"clientInfo": object{"name": "botdoned", "version": version}}
	if r.spec.Backend == "dsh" {
		params = object{"protocolVersion": 1, "clientCapabilities": object{"fs": object{"readTextFile": false, "writeTextFile": false}, "terminal": false}, "clientInfo": object{"name": "botdoned", "version": version}}
	}
	initialization, e := r.call("initialize", params, 30*time.Second)
	if e != nil {
		fail(e)
		return
	}
	if r.spec.Backend == "dsh" && number(initialization["protocolVersion"]) != 1 {
		fail(fmt.Errorf("backend returned incompatible ACP version"))
		return
	}
	r.mu.Lock()
	r.initialized = initialization
	session := r.session
	r.mu.Unlock()
	if r.spec.Backend == "codex" {
		if e = r.write(object{"method": "initialized"}); e != nil {
			fail(e)
			return
		}
	}
	if session != "" {
		method := "thread/resume"
		params = object{"threadId": session, "cwd": r.spec.Cwd, "approvalPolicy": "on-request", "sandbox": "workspace-write"}
		if r.spec.Backend == "dsh" {
			method = "session/resume"
			params = object{"sessionId": session, "cwd": r.spec.Cwd, "mcpServers": []any{}}
			if _, ok := obj(obj(initialization["agentCapabilities"])["sessionCapabilities"])["resume"]; !ok {
				e = fmt.Errorf("backend cannot resume saved session")
			}
		}
		var resumed object
		if e == nil {
			resumed, e = r.call(method, params, 30*time.Second)
		}
		r.mu.Lock()
		if e != nil {
			r.diagnostic = bounded(r.diagnostic + "\nSession restore failed: " + e.Error())
			r.uncertain = true
			r.session = ""
		} else if r.spec.Backend == "dsh" {
			r.config = resumed["configOptions"]
			if r.config == nil {
				r.config = []any{}
			}
		}
		r.mu.Unlock()
	}
	r.mu.Lock()
	if e = r.stateLocked(); e != nil {
		r.startError = e
	}
	r.mu.Unlock()
}
func bounded(s string) string {
	if len(s) > 32768 {
		return s[len(s)-32768:]
	}
	return s
}
func (r *runner) read(stream io.Reader) {
	scanner := bufio.NewScanner(stream)
	scanner.Buffer(make([]byte, 4096), maxMessage)
	for scanner.Scan() {
		var message object
		if e := json.Unmarshal(scanner.Bytes(), &message); e != nil {
			r.mu.Lock()
			r.diagnostic = bounded(r.diagnostic + e.Error())
			r.mu.Unlock()
			if r.process != nil && r.process.Process != nil {
				syscall.Kill(-r.process.Process.Pid, syscall.SIGTERM)
			}
			break
		}
		method := text(message["method"])
		if method == "" {
			r.mu.Lock()
			pending := r.pending[text(message["id"])]
			r.mu.Unlock()
			if pending != nil {
				response := reply{value: obj(message["result"])}
				if message["error"] != nil {
					response.err = fmt.Errorf("%s", text(obj(message["error"])["message"]))
				}
				select {
				case pending <- response:
				default:
				}
			}
			continue
		}
		r.mu.Lock()
		if _, ok := message["id"]; ok {
			context := identity()
			r.permissions[context] = permission{clone(message), time.Now().Add(r.service.permissionTimeout)}
			message = clone(message)
			message["id"] = context
			go r.expire(context)
		}
		params := obj(message["params"])
		switch method {
		case "turn/started":
			r.running = true
			r.turn = text(obj(params["turn"])["id"])
		case "turn/completed":
			r.running = false
			r.uncertain = false
			r.turn = ""
			r.resolveLocked(nil)
		case "serverRequest/resolved":
			r.resolveLocked(params["requestId"])
		case "session/update":
			update := obj(params["update"])
			if text(update["sessionUpdate"]) == "config_option_update" {
				r.config = update["configOptions"]
			}
		}
		e := r.recordLocked(message)
		if e != nil {
			r.diagnostic = bounded(r.diagnostic + e.Error())
			r.dead = true
			if r.process != nil && r.process.Process != nil {
				r.process.Process.Signal(syscall.SIGTERM)
			}
		}
		r.mu.Unlock()
	}
	if e := scanner.Err(); e != nil {
		r.mu.Lock()
		r.diagnostic = bounded(r.diagnostic + e.Error())
		r.mu.Unlock()
	}
}
func (r *runner) resolveLocked(original any) {
	for context, p := range r.permissions {
		if original == nil || encoded(p.message["id"]) == encoded(original) {
			delete(r.permissions, context)
			r.recordLocked(object{"method": "bots/permission_resolved", "params": object{"contextId": context}})
		}
	}
}
func (r *runner) expire(context string) {
	timer := time.NewTimer(r.service.permissionTimeout)
	defer timer.Stop()
	select {
	case <-r.exited:
		return
	case <-timer.C:
	}
	r.mu.Lock()
	p, ok := r.permissions[context]
	if !ok || r.dead {
		r.mu.Unlock()
		return
	}
	delete(r.permissions, context)
	r.mu.Unlock()
	result := object{"decision": "decline"}
	if r.spec.Backend == "dsh" {
		result = object{"outcome": object{"outcome": "cancelled"}}
	}
	if r.write(object{"jsonrpc": "2.0", "id": p.message["id"], "result": result}) == nil {
		r.mu.Lock()
		r.recordLocked(object{"method": "bots/permission_resolved", "params": object{"contextId": context}})
		r.mu.Unlock()
	}
}
func (r *runner) execute(message object) (object, error) {
	method := text(message["method"])
	params := obj(message["params"])
	if method == "" {
		context := text(message["id"])
		r.mu.Lock()
		p, ok := r.permissions[context]
		if !ok || time.Now().After(p.deadline) {
			r.mu.Unlock()
			return nil, fmt.Errorf("permission expired or belongs to an old run")
		}
		delete(r.permissions, context)
		r.mu.Unlock()
		response := clone(message)
		response["id"] = p.message["id"]
		response["jsonrpc"] = "2.0"
		if e := r.write(response); e != nil {
			return nil, e
		}
		r.mu.Lock()
		e := r.recordLocked(object{"method": "bots/permission_resolved", "params": object{"contextId": context}})
		r.mu.Unlock()
		return object{}, e
	}
	r.mu.Lock()
	if method == "initialize" {
		value := r.initialized
		r.mu.Unlock()
		return value, nil
	}
	if method == "initialized" {
		r.mu.Unlock()
		return object{}, nil
	}
	switch method {
	case "session/new", "session/resume", "session/close", "thread/start", "thread/resume":
		if r.running {
			r.mu.Unlock()
			return nil, fmt.Errorf("stop the task before changing sessions")
		}
	}
	task := method == "session/prompt" || method == "turn/start"
	if task {
		if r.running {
			r.mu.Unlock()
			return nil, fmt.Errorf("a task is already running")
		}
		r.running = true
		r.uncertain = false
		if e := r.stateLocked(); e != nil {
			r.mu.Unlock()
			return nil, e
		}
	}
	if method == "session/prompt" {
		var parts []string
		if blocks, ok := params["prompt"].([]any); ok {
			for _, block := range blocks {
				parts = append(parts, text(obj(block)["text"]))
			}
		}
		if e := r.recordLocked(object{"method": "bots/user", "params": object{"sessionId": params["sessionId"], "id": identity(), "text": strings.Join(parts, "\n")}}); e != nil {
			r.mu.Unlock()
			return nil, e
		}
	}
	r.mu.Unlock()
	if _, ok := message["id"]; !ok {
		value := clone(message)
		value["jsonrpc"] = "2.0"
		return object{}, r.write(value)
	}
	timeout := 30 * time.Second
	if method == "session/prompt" {
		timeout = 0
	}
	result, e := r.call(method, params, timeout)
	r.mu.Lock()
	defer r.mu.Unlock()
	if e != nil {
		if task {
			r.running = false
			r.uncertain = true
			r.stateLocked()
		}
		return nil, e
	}
	switch method {
	case "session/new", "session/resume":
		r.session = text(result["sessionId"])
		if r.session == "" {
			r.session = text(params["sessionId"])
		}
		r.config = result["configOptions"]
		if r.config == nil {
			r.config = []any{}
		}
	case "thread/start", "thread/resume":
		r.session = text(obj(result["thread"])["id"])
		r.model = text(result["model"])
	case "turn/start":
		if r.running {
			r.turn = text(obj(result["turn"])["id"])
		}
	case "session/close":
		r.session = ""
	case "session/prompt":
		r.running = false
		r.uncertain = false
		r.resolveLocked(nil)
		r.recordLocked(object{"method": "bots/task_result", "params": object{"sessionId": r.session, "stopReason": result["stopReason"]}})
	}
	return result, r.stateLocked()
}
func (r *runner) stop(force bool) error {
	r.mu.Lock()
	if r.running && !force {
		r.mu.Unlock()
		return fmt.Errorf("cancel and await the current task first")
	}
	process := r.process
	dead := r.dead
	r.mu.Unlock()
	if process != nil && process.Process != nil && (!dead || force) {
		syscall.Kill(-process.Process.Pid, syscall.SIGTERM)
		select {
		case <-r.exited:
		case <-time.After(3 * time.Second):
			syscall.Kill(-process.Process.Pid, syscall.SIGKILL)
			<-r.exited
		}
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.dead = true
	return r.stateLocked()
}
