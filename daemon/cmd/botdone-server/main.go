package main

import (
	"botdone/botdoned/control"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

func run() error {
	syscall.Umask(0077)
	home, e := os.UserHomeDir()
	if e != nil {
		return e
	}
	parent := flag.Int("parent-pid", 0, "owning desktop process; zero for standalone")
	listen := flag.String("listen", "127.0.0.1:0", "HTTP listen address (loopback only)")
	db := flag.String("database", filepath.Join(home, ".botdone/server.sqlite"), "business database")
	legacy := flag.String("legacy", filepath.Join(home, "Library/Application Support/RemoteCodex/bots.sqlite"), "legacy v6 database, imported once")
	web := flag.String("web", "web/dist", "Web assets")
	resources := flag.String("resources", ".build/daemon", "botdoned resources")
	external := flag.String("origin", "", "external HTTPS reverse-proxy origin")
	flag.Parse()
	host, _, e := net.SplitHostPort(*listen)
	if e != nil {
		return e
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("仅允许回环监听；远程访问请使用 SSH 转发或 HTTPS 反向代理")
	}
	if _, e = os.Stat(filepath.Join(*web, "index.html")); e != nil {
		return fmt.Errorf("缺少 Web 构建产物，请先 make web: %w", e)
	}
	a, e := control.Open(control.Config{Database: *db, Legacy: *legacy, Web: *web, Resources: *resources})
	if e != nil {
		return e
	}
	defer a.Close()
	listener, e := net.Listen("tcp", *listen)
	if e != nil {
		return e
	}
	defer listener.Close()
	origin := "http://" + listener.Addr().String()
	if *external != "" {
		origin = *external
	}
	b := make([]byte, 32)
	if _, e = rand.Read(b); e != nil {
		return e
	}
	token := hex.EncodeToString(b)
	handler := control.HTTP{App: a, Token: token, Origin: origin}
	if e = handler.Validate(); e != nil {
		return e
	}
	server := http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 90 * time.Second}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if *parent > 0 {
		go func() {
			ticker := time.NewTicker(time.Second)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
					if os.Getppid() != *parent {
						stop()
						return
					}
				}
			}
		}()
	}
	go func() {
		<-ctx.Done()
		shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		server.Shutdown(shutdown)
	}()
	json.NewEncoder(os.Stdout).Encode(map[string]string{"type": "ready", "url": origin + "/#token=" + token, "origin": origin})
	a.Restore()
	e = server.Serve(listener)
	if e == http.ErrServerClosed {
		return nil
	}
	return e
}
func main() {
	if e := run(); e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
}
