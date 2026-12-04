package control

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

type endpoint struct {
	URL         string `json:"url"`
	Token       string `json:"token"`
	Certificate string `json:"certificate"`
	Protocol    int    `json:"protocol"`
	Version     string `json:"version"`
}

func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\"'\"'") + "'" }
func expand(s string) string {
	if strings.HasPrefix(s, "~/") {
		h, _ := os.UserHomeDir()
		return filepath.Join(h, s[2:])
	}
	return s
}
func sshOptions(m Member) []string {
	args := []string{"-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"}
	if m.User != "" {
		args = append(args, "-l", m.User)
	}
	if m.Port != "" {
		args = append(args, "-p", m.Port)
	}
	if m.IdentityFile != "" {
		args = append(args, "-i", expand(m.IdentityFile))
	}
	return args
}
func ssh(ctx context.Context, m Member, command string, input []byte) ([]byte, string, error) {
	cmd := exec.CommandContext(ctx, "ssh", append(sshOptions(m), "--", m.Host, command)...)
	cmd.Stdin = bytes.NewReader(input)
	var out, diagnostic bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &diagnostic
	e := cmd.Run()
	if e != nil {
		return nil, diagnostic.String(), fmt.Errorf("SSH 管理失败：%s (%w)", diagnostic.String(), e)
	}
	return out.Bytes(), diagnostic.String(), nil
}
func (a *App) deploy(m Member) (endpoint, error) {
	a.deployMu.Lock()
	defer a.deployMu.Unlock()
	var ep endpoint
	ctx, cancel := context.WithTimeout(a.ctx, 150*time.Second)
	defer cancel()
	stage := func(s string) { a.updateRuntime(m.ID, func(r *Runtime) { r.Status = s }) }
	stage("检测远端系统与架构")
	raw, _, e := ssh(ctx, m, "uname -s; uname -m", nil)
	if e != nil {
		return ep, e
	}
	platform := strings.Fields(string(raw))
	if len(platform) != 2 || platform[0] != "Linux" {
		return ep, fmt.Errorf("远端自动部署仅支持 Linux")
	}
	arch := ""
	switch platform[1] {
	case "x86_64", "amd64":
		arch = "amd64"
	case "aarch64", "arm64":
		arch = "arm64"
	default:
		return ep, fmt.Errorf("不支持架构 %s", platform[1])
	}
	name := "botdoned-linux-" + arch
	binary, e := os.ReadFile(filepath.Join(a.config.Resources, name))
	if e != nil {
		return ep, e
	}
	manifest, e := os.ReadFile(filepath.Join(a.config.Resources, "manifest.json"))
	if e != nil {
		return ep, e
	}
	var mfest struct {
		Version string            `json:"version"`
		SHA     map[string]string `json:"sha256"`
	}
	if e = json.Unmarshal(manifest, &mfest); e != nil {
		return ep, e
	}
	hash := sha256.Sum256(binary)
	digest := hex.EncodeToString(hash[:])
	if mfest.SHA[name] != digest || mfest.Version == "" {
		return ep, fmt.Errorf("botdoned 资源校验失败")
	}
	stage("检查 botdoned 版本与状态")
	probe, _, e := ssh(ctx, m, "if [ -x \"$HOME/.botdone/botdoned\" ]; then sha256sum \"$HOME/.botdone/botdoned\" | cut -d ' ' -f 1; systemctl --user is-active --quiet botdoned.service && \"$HOME/.botdone/botdoned\" inspect 2>/dev/null || true; fi", nil)
	if e != nil {
		return ep, e
	}
	parts := bytes.SplitN(bytes.TrimSpace(probe), []byte("\n"), 2)
	if len(parts) == 2 && string(parts[0]) == digest && json.Unmarshal(parts[1], &ep) == nil && ep.Protocol == 1 {
		return ep, nil
	}
	installer, e := os.ReadFile(filepath.Join(a.config.Resources, "install_botdoned.sh"))
	if e != nil {
		return ep, e
	}
	stage("安装或更新 botdoned")
	raw, diagnostic, e := ssh(ctx, m, "sh -c "+quote(string(installer))+" botdone-install "+quote(digest)+" "+quote(mfest.Version), binary)
	if e != nil {
		return ep, e
	}
	if strings.Contains(diagnostic, "upgrade deferred") {
		stage("服务忙，暂用旧版本，空闲后升级")
		key := m.Host + "\x00" + m.User + "\x00" + m.Port + "\x00" + m.IdentityFile
		a.mu.Lock()
		scheduled := a.deferred[key]
		if !scheduled {
			a.deferred[key] = true
		}
		a.mu.Unlock()
		if !scheduled {
			a.launch(func() { defer func() { a.mu.Lock(); delete(a.deferred, key); a.mu.Unlock() }(); a.deferredUpgrade(m) })
		}
	}
	if e = json.Unmarshal(raw, &ep); e != nil {
		return ep, fmt.Errorf("远端连接信息无效")
	}
	if ep.Protocol != 1 {
		return ep, fmt.Errorf("远端协议不兼容")
	}
	return ep, nil
}
func (a *App) deferredUpgrade(m Member) {
	for {
		select {
		case <-a.ctx.Done():
			return
		case <-time.After(30 * time.Second):
		}
		ctx, cancel := context.WithTimeout(a.ctx, 15*time.Second)
		raw, _, e := ssh(ctx, m, "\"$HOME/.botdone/botdoned\" status", nil)
		cancel()
		var s Object
		if e == nil && json.Unmarshal(raw, &s) == nil && s["busy"] == false {
			ep, err := a.deploy(m)
			if err == nil {
				rawManifest, _ := os.ReadFile(filepath.Join(a.config.Resources, "manifest.json"))
				var manifest struct {
					Version string `json:"version"`
				}
				json.Unmarshal(rawManifest, &manifest)
				if ep.Version == manifest.Version {
					return
				}
			}
		}
	}
}

func (a *App) tunnel(m Member, remoteHost, port string) (string, *exec.Cmd, error) {
	ln, e := net.Listen("tcp", "127.0.0.1:0")
	if e != nil {
		return "", nil, e
	}
	address := ln.Addr().String()
	ln.Close()
	forward := address + ":" + net.JoinHostPort(remoteHost, port)
	args := append(sshOptions(m), "-N", "-o", "ExitOnForwardFailure=yes", "-L", forward, "--", m.Host)
	cmd := exec.CommandContext(a.ctx, "ssh", args...)
	cmd.Stdout = io.Discard
	cmd.Stderr = io.Discard
	if e = cmd.Start(); e != nil {
		return "", nil, e
	}
	for i := 0; i < 100; i++ {
		c, e := net.DialTimeout("tcp", address, 50*time.Millisecond)
		if e == nil {
			c.Close()
			return address, cmd, nil
		}
		select {
		case <-a.ctx.Done():
			cmd.Process.Kill()
			cmd.Wait()
			return "", nil, a.ctx.Err()
		case <-time.After(50 * time.Millisecond):
		}
	}
	cmd.Process.Kill()
	cmd.Wait()
	return "", nil, fmt.Errorf("SSH 隧道启动超时")
}
func (a *App) manage(v Action) (any, error) {
	s := a.Snapshot()
	m, ok := s.Members[v.ID]
	if !ok {
		return nil, fmt.Errorf("成员不存在")
	}
	command := ""
	switch v.Type {
	case "service-status":
		command = "\"$HOME/.botdone/botdoned\" status"
	case "service-logs":
		command = "journalctl --user -u botdoned.service -n 60 --no-pager"
	case "service-restart":
		command = "exec 9>\"$HOME/.botdone/run/install.lock\"; flock -w 30 9 || exit 1; \"$HOME/.botdone/botdoned\" prepare-upgrade >/dev/null || exit 1; if ! systemctl --user restart botdoned.service; then \"$HOME/.botdone/botdoned\" resume >/dev/null 2>&1 || true; exit 1; fi; for attempt in $(seq 1 50); do \"$HOME/.botdone/botdoned\" status 2>/dev/null && exit 0; sleep 0.1; done; exit 1"
	}
	ctx, cancel := context.WithTimeout(a.ctx, 40*time.Second)
	defer cancel()
	raw, diag, e := ssh(ctx, m, command, nil)
	return string(raw) + diag, e
}
