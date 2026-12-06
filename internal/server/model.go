package server

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

type Object = map[string]any

func id() string {
	b := make([]byte, 16)
	if _, e := rand.Read(b); e != nil {
		panic(e)
	}
	return hex.EncodeToString(b)
}
func str(v any) string { s, _ := v.(string); return s }
func obj(v any) Object {
	m, _ := v.(map[string]any)
	if m == nil {
		return Object{}
	}
	return m
}
func num(v any) int64      { n, _ := v.(float64); return int64(n) }
func encoded(v any) []byte { b, _ := json.Marshal(v); return b }
func now() string          { return time.Now().UTC().Format(time.RFC3339Nano) }

type Identity struct {
	Role           string `json:"role"`
	Specialty      string `json:"specialty"`
	ProjectID      string `json:"projectID,omitempty"`
	SourceMemberID string `json:"sourceMemberID,omitempty"`
	Instructions   string `json:"instructions,omitempty"`
}
type Member struct {
	Connection       string   `json:"connection,omitempty"`
	ID               string   `json:"id"`
	Name             string   `json:"name"`
	Host             string   `json:"host"`
	User             string   `json:"user"`
	Port             string   `json:"port"`
	SSHIdentity      string   `json:"sshIdentity,omitempty"`
	IdentityFile     string   `json:"identityFile"`
	Backend          string   `json:"backend"`
	CodexPath        string   `json:"codexPath"`
	DshPath          string   `json:"dshPath"`
	DshProfile       string   `json:"dshProfile"`
	Directory        string   `json:"directory"`
	DaemonURL        string   `json:"daemonURL"`
	Identity         Identity `json:"identity"`
	LastThreadID     string   `json:"lastThreadID,omitempty"`
	LastDshSessionID string   `json:"lastDshSessionID,omitempty"`
}
type Binding struct {
	ID        string `json:"id"`
	RuntimeID string `json:"runtimeID"`
	Name      string `json:"name"`
	Role      string `json:"role"`
	Specialty string `json:"specialty"`
}
type Work struct {
	Actions    []string `json:"actions,omitempty"`
	ID         string   `json:"id"`
	Title      string   `json:"title"`
	Detail     string   `json:"detail"`
	AssigneeID string   `json:"assigneeID"`
	Status     string   `json:"status"`
	Note       string   `json:"note"`
}
type Activity struct {
	ID   string `json:"id"`
	Date any    `json:"date"`
	Text string `json:"text"`
}
type Project struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Goal       string     `json:"goal"`
	Acceptance string     `json:"acceptance"`
	Directory  string     `json:"directory"`
	ManagerID  string     `json:"managerID"`
	Members    []Binding  `json:"members"`
	Status     string     `json:"status"`
	Items      []Work     `json:"items"`
	Activity   []Activity `json:"activity"`
	CreatedAt  any        `json:"createdAt"`
}
type Message struct {
	ID        string `json:"id"`
	Role      string `json:"role"`
	Text      string `json:"text"`
	Kind      string `json:"kind"`
	SessionID string `json:"sessionID"`
	At        string `json:"at"`
}
type Runtime struct {
	Sessions        []Session         `json:"sessions,omitempty"`
	ViewedSessionID string            `json:"viewedSessionID,omitempty"`
	Chat            []ChatEntry       `json:"chat,omitempty"`
	Actions         []string          `json:"actions,omitempty"`
	ID              string            `json:"id"`
	Connected       bool              `json:"connected"`
	Desired         bool              `json:"desired"`
	Busy            bool              `json:"busy"`
	Running         bool              `json:"running"`
	Uncertain       bool              `json:"uncertain"`
	Status          string            `json:"status"`
	Error           string            `json:"error"`
	RunID           string            `json:"runID"`
	Sequence        int64             `json:"sequence"`
	SessionID       string            `json:"sessionID"`
	TurnID          string            `json:"turnID"`
	Permissions     map[string]Object `json:"permissions"`
	Messages        []Message         `json:"messages"`
	Draft           string            `json:"draft"`
	Submitted       bool              `json:"submitted"`
}
type State struct {
	Members  map[string]Member  `json:"members"`
	Projects map[string]Project `json:"projects"`
	Runtimes map[string]Runtime `json:"runtimes"`
}

func emptyState() State {
	return State{map[string]Member{}, map[string]Project{}, map[string]Runtime{}}
}
func newRuntime(key string) Runtime {
	return Runtime{ID: key, Status: "未连接", Permissions: map[string]Object{}, Messages: []Message{}}
}
func (m Member) source() string {
	if m.Identity.SourceMemberID != "" {
		return m.Identity.SourceMemberID
	}
	return m.ID
}
func (m Member) executable() string {
	if m.Backend == "dsh" {
		return m.DshPath
	}
	return m.CodexPath
}

// sshPort treats an omitted port as the SSH default so that "host" and
// "host:22" describe the same account.
func sshPort(m Member) string {
	if m.Port == "" {
		return "22"
	}
	return m.Port
}

// sameEnvironment compares the effective remote account and server, which is
// what actually makes two members share a working tree. Credentials and client
// paths do not create a different remote environment.
func sameEnvironment(a, b Member) bool {
	if a.SSHIdentity != "" && b.SSHIdentity != "" {
		return a.SSHIdentity == b.SSHIdentity
	}
	// DaemonURL is intentionally excluded here: it changes the WSS route, not
	// the SSH account/directory whose working tree the gate protects.
	return sameRawSSH(a, b)
}
func sameRawSSH(a, b Member) bool {
	return strings.EqualFold(a.Host, b.Host) && a.User == b.User && sshPort(a) == sshPort(b)
}
func rawEnvironmentIdentity(m Member) string {
	raw, _ := json.Marshal(struct {
		Host string `json:"host"`
		User string `json:"user"`
		Port string `json:"port"`
	}{strings.ToLower(m.Host), m.User, sshPort(m)})
	sum := sha256.Sum256(raw)
	return "raw:" + hex.EncodeToString(sum[:16])
}
func (m Member) account() string {
	if m.SSHIdentity != "" {
		return m.SSHIdentity
	}
	return rawEnvironmentIdentity(m)
}

type executionEnvironment struct {
	Account    string `json:"account"`
	Backend    string `json:"backend"`
	Directory  string `json:"directory"`
	DshProfile string `json:"dshProfile"`
	DaemonURL  string `json:"daemonURL"`
}

func (m Member) environment() executionEnvironment {
	profile := m.DshProfile
	if profile == "" {
		profile = "acp"
	}
	return executionEnvironment{
		Account:    m.account(),
		Backend:    m.Backend,
		Directory:  filepath.Clean(m.Directory),
		DshProfile: profile,
		DaemonURL:  m.DaemonURL,
	}
}
func (e executionEnvironment) key() string {
	return "v1:" + string(encoded(e))
}
func sameExecutionEnvironment(a, b Member) bool {
	return a.environment() == b.environment()
}

// ownsSession reports whether the session belongs to the member's current
// environment. Sessions created before environments were tracked have no
// marker and are treated as belonging to the current environment.
func (m Member) ownsSession(s Session) bool {
	return s.Environment == "" || s.Environment == m.environment().key()
}
func ended(p Project) bool         { return p.Status == "completed" || p.Status == "archived" }
func (p *Project) log(text string) { p.Activity = append(p.Activity, Activity{id(), now(), text}) }
func busy(r Runtime) bool          { return r.Busy || r.Running || r.Uncertain }

var hostPattern = regexp.MustCompile(`^[A-Za-z0-9\[][A-Za-z0-9_.:\[\]%-]*$`)
var userPattern = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`)

func validateMember(m Member) error {
	if strings.TrimSpace(m.Name) == "" || !hostPattern.MatchString(m.Host) || m.User != "" && !userPattern.MatchString(m.User) {
		return fmt.Errorf("请填写成员姓名和有效 SSH 主机/用户名")
	}
	if m.Identity.Role != "manager" && m.Identity.Role != "worker" {
		return fmt.Errorf("组织角色必须为 manager 或 worker")
	}
	if m.Backend != "codex" && m.Backend != "dsh" {
		return fmt.Errorf("未知 Agent 引擎")
	}
	if m.Port != "" {
		var n int
		if _, e := fmt.Sscanf(m.Port, "%d", &n); e != nil || n < 1 || n > 65535 || fmt.Sprint(n) != m.Port {
			return fmt.Errorf("SSH 端口无效")
		}
	}
	if !filepath.IsAbs(m.Directory) || strings.ContainsAny(m.Directory+m.IdentityFile+m.executable(), "\n\x00") || m.executable() == "" || strings.Contains(m.executable(), "/") && !filepath.IsAbs(m.executable()) {
		return fmt.Errorf("目录须为绝对路径，Agent 路径须为绝对路径或命令名")
	}
	if !userPattern.MatchString(m.DshProfile) {
		return fmt.Errorf("DSH profile 无效")
	}
	if m.DaemonURL != "" {
		u, e := url.Parse(m.DaemonURL)
		if e != nil || u.Scheme != "wss" || u.Host == "" || u.User != nil {
			return fmt.Errorf("直连地址须为无用户名密码的 wss:// 地址")
		}
	}
	return nil
}
func (s State) gate(m Member) error {
	if current, ok := s.Members[m.ID]; ok {
		m = current
	}
	if m.Identity.ProjectID != "" {
		p, ok := s.Projects[m.Identity.ProjectID]
		if !ok || ended(p) {
			return fmt.Errorf("项目已结束")
		}
	}
	for key, r := range s.Runtimes {
		other := s.Members[key]
		if !busy(r) {
			continue
		}
		if other.source() == m.source() {
			return fmt.Errorf("该成员有活动任务或结果待确认")
		}
		if sameEnvironment(other, m) && filepath.Clean(other.Directory) == filepath.Clean(m.Directory) {
			return fmt.Errorf("共享工作目录有活动任务或结果待确认")
		}
	}
	return nil
}
