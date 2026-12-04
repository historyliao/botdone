package server

import (
	"context"
	"fmt"
	"net"
	"path/filepath"
	"strings"
	"time"
)

func (m Member) connection() string {
	host := m.Host
	if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
		host = "[" + host + "]"
	}
	if m.Port != "" {
		host += ":" + m.Port
	}
	if m.User != "" {
		host = m.User + "@" + host
	}
	return host
}
func (m *Member) normalizeConnection() error {
	value := strings.TrimSpace(m.Connection)
	m.Connection = ""
	if value == "" {
		return nil
	}
	if strings.ContainsAny(value, " \t\r\n\x00/?#") {
		return fmt.Errorf("SSH 连接请填写别名或 user@host:port")
	}
	m.Host = value
	m.User = ""
	m.Port = ""
	if strings.Contains(value, "@") {
		parts := strings.Split(value, "@")
		if len(parts) != 2 || parts[0] == "" {
			return fmt.Errorf("SSH 用户名无效")
		}
		m.User = parts[0]
		m.Host = parts[1]
	}
	if strings.HasPrefix(m.Host, "[") && strings.HasSuffix(m.Host, "]") {
		m.Host = strings.TrimSuffix(strings.TrimPrefix(m.Host, "["), "]")
	} else if strings.HasPrefix(m.Host, "[") || strings.Count(m.Host, ":") == 1 {
		host, port, e := net.SplitHostPort(m.Host)
		if e != nil || port == "" {
			return fmt.Errorf("SSH 端口格式无效，请使用 host:port 或 [IPv6]:port")
		}
		m.Host = host
		m.Port = port
	}
	return nil
}
func lookupScript(m Member) string {
	engine := m.Backend
	preferred := ""
	if filepath.IsAbs(m.executable()) {
		preferred = "if [ -x " + quote(m.executable()) + " ]; then printf 'BOTDONE_AGENT=%s\\n' " + quote(m.executable()) + "; exit 0; fi\n"
	}
	return preferred + `candidate=$("${SHELL:-/bin/sh}" -lc ` + quote("command -v "+engine) + ` 2>/dev/null) || candidate=''
case "$candidate" in /*) if [ -x "$candidate" ]; then printf 'BOTDONE_AGENT=%s\n' "$candidate"; exit 0; fi;; esac
for candidate in "$HOME/.local/bin/` + engine + `" /opt/homebrew/bin/` + engine + ` /usr/local/bin/` + engine + ` /usr/bin/` + engine + ` "$HOME"/.nvm/versions/node/*/bin/` + engine + `; do
 if [ -x "$candidate" ] && [ ! -d "$candidate" ]; then printf 'BOTDONE_AGENT=%s\n' "$candidate"; exit 0; fi
done
exit 1`
}
func parseAgentPath(raw []byte) (string, error) {
	for _, line := range strings.Split(string(raw), "\n") {
		if strings.HasPrefix(line, "BOTDONE_AGENT=") {
			path := strings.TrimPrefix(line, "BOTDONE_AGENT=")
			if filepath.IsAbs(path) && !strings.ContainsAny(path, "\r\x00") {
				return path, nil
			}
		}
	}
	return "", fmt.Errorf("远端未返回有效的 Agent 路径")
}
func (a *App) discover(m Member) (Member, error) {
	ctx, cancel := context.WithTimeout(a.ctx, 30*time.Second)
	defer cancel()
	a.updateRuntime(m.ID, func(r *Runtime) { r.Status = "查找远端 " + m.Backend })
	raw, _, e := ssh(ctx, m, lookupScript(m), nil)
	if e != nil {
		return m, fmt.Errorf("远端 %s 探测失败，请检查 SSH 连接、Agent 安装及登录环境 PATH：%w", m.Backend, e)
	}
	path, e := parseAgentPath(raw)
	if e != nil {
		return m, e
	}
	if m.Backend == "dsh" {
		m.DshPath = path
	} else {
		m.CodexPath = path
	}
	m.DshProfile = "acp"
	return m, nil
}
