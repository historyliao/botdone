package botdoned

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const version = "0.6.0"
const protocol = 1
const maxMessage = 16 << 20

type object map[string]any

func text(v any) string { s, _ := v.(string); return s }
func obj(v any) object {
	if m, ok := v.(map[string]any); ok {
		return m
	}
	if m, ok := v.(object); ok {
		return m
	}
	return object{}
}
func number(v any) int64 {
	f, _ := v.(float64)
	if n, ok := v.(int64); ok {
		return n
	}
	return int64(f)
}
func identity() string {
	b := make([]byte, 16)
	if _, e := rand.Read(b); e != nil {
		panic(e)
	}
	return hex.EncodeToString(b)
}
func encoded(v any) string     { b, _ := json.Marshal(v); return string(b) }
func wireError(e error) object { return object{"error": object{"code": -32000, "message": e.Error()}} }

type config struct {
	Listen            string  `json:"listen"`
	Token             string  `json:"token"`
	Certificate       string  `json:"certificate"`
	PermissionTimeout float64 `json:"permissionTimeout"`
}

func privateFile(path string, data []byte) error {
	temp := path + ".new-" + identity()
	f, e := os.OpenFile(temp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if e != nil {
		return e
	}
	defer os.Remove(temp)
	if _, e = f.Write(data); e != nil {
		f.Close()
		return e
	}
	if e = f.Sync(); e != nil {
		f.Close()
		return e
	}
	if e = f.Close(); e != nil {
		return e
	}
	return os.Link(temp, path)
}
func loadConfig(root string) (config, error) {
	var c config
	path := filepath.Join(root, "config.json")
	data, e := os.ReadFile(path)
	if errors.Is(e, os.ErrNotExist) {
		for _, dir := range []string{root, filepath.Join(root, "credentials"), filepath.Join(root, "logs"), filepath.Join(root, "run")} {
			if e = os.MkdirAll(dir, 0700); e != nil {
				return c, e
			}
			if e = os.Chmod(dir, 0700); e != nil {
				return c, e
			}
		}
		certPath, keyPath := filepath.Join(root, "credentials/server.pem"), filepath.Join(root, "credentials/server.key")
		if pair, err := tls.LoadX509KeyPair(certPath, keyPath); err == nil {
			c = config{Listen: "0.0.0.0:0", Token: identity() + identity(), Certificate: base64.StdEncoding.EncodeToString(pair.Certificate[0]), PermissionTimeout: 300}
			if err = privateFile(path, []byte(encoded(c))); err != nil {
				return c, err
			}
			return c, nil
		}
		os.Remove(certPath)
		os.Remove(keyPath)
		key, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if e != nil {
			return c, e
		}
		serial, e := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
		if e != nil {
			return c, e
		}
		cert := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: "botdoned"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(5, 0, 0), DNSNames: []string{"localhost"}, IPAddresses: []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")}, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
		der, e := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
		if e != nil {
			return c, e
		}
		keyDER, e := x509.MarshalECPrivateKey(key)
		if e != nil {
			return c, e
		}
		if e = privateFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})); e != nil {
			return c, e
		}
		if e = privateFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})); e != nil {
			return c, e
		}
		c = config{Listen: "0.0.0.0:0", Token: identity() + identity(), Certificate: base64.StdEncoding.EncodeToString(der), PermissionTimeout: 300}
		if e = privateFile(path, []byte(encoded(c))); e != nil {
			return c, e
		}
		return c, nil
	}
	if e != nil {
		return c, e
	}
	if e = json.Unmarshal(data, &c); e != nil {
		return c, e
	}
	if len(c.Token) < 32 || c.Listen == "" || c.PermissionTimeout <= 0 {
		return c, fmt.Errorf("invalid botdoned configuration")
	}
	certPEM, e := os.ReadFile(filepath.Join(root, "credentials/server.pem"))
	if e != nil {
		return c, e
	}
	block, _ := pem.Decode(certPEM)
	if block == nil {
		return c, fmt.Errorf("invalid service certificate")
	}
	c.Certificate = base64.StdEncoding.EncodeToString(block.Bytes)
	return c, nil
}

func control(root, method string) (object, error) {
	c, e := loadConfig(root)
	if e != nil {
		return nil, e
	}
	data, e := os.ReadFile(filepath.Join(root, "run/endpoint.json"))
	if e != nil {
		return nil, e
	}
	var endpoint object
	if e = json.Unmarshal(data, &endpoint); e != nil {
		return nil, e
	}
	der, e := base64.StdEncoding.DecodeString(c.Certificate)
	if e != nil {
		return nil, e
	}
	cert, e := x509.ParseCertificate(der)
	if e != nil {
		return nil, e
	}
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	client := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, ServerName: "localhost", MinVersion: tls.VersionTLS12}, Proxy: nil}}
	address := strings.TrimPrefix(text(endpoint["url"]), "wss://")
	req, e := http.NewRequest("POST", "https://"+strings.TrimSuffix(address, "/ws")+"/control", strings.NewReader(encoded(object{"method": method})))
	if e != nil {
		return nil, e
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)
	resp, e := client.Do(req)
	if e != nil {
		return nil, e
	}
	defer resp.Body.Close()
	var result object
	e = json.NewDecoder(io.LimitReader(resp.Body, maxMessage)).Decode(&result)
	if e != nil {
		return nil, e
	}
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("%s", text(result["error"]))
	}
	return result, nil
}

func directListen(address string) string {
	host, port, e := net.SplitHostPort(address)
	if e != nil {
		return address
	}
	ip := net.ParseIP(host)
	if ip != nil && ip.IsLoopback() {
		host = "::"
		if ip.To4() != nil {
			host = "0.0.0.0"
		}
	}
	return net.JoinHostPort(host, port)
}

func serve(root string) error {
	c, e := loadConfig(root)
	if e != nil {
		return e
	}
	lock, e := os.OpenFile(filepath.Join(root, "run/daemon.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer lock.Close()
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); e != nil {
		return fmt.Errorf("botdoned is already running: %w", e)
	}
	service, e := newService(root, c.PermissionTimeout)
	if e != nil {
		return e
	}
	defer service.db.Close()
	listen := directListen(c.Listen)
	network := "tcp"
	listenHost, _, _ := net.SplitHostPort(listen)
	if ip := net.ParseIP(listenHost); ip != nil && ip.To4() != nil {
		network = "tcp4"
	}
	listener, e := net.Listen(network, listen)
	if e != nil {
		return e
	}
	address := listener.Addr().(*net.TCPAddr)
	host := address.IP.String()
	if address.IP.IsUnspecified() {
		if address.IP.To4() != nil {
			host = "127.0.0.1"
		} else {
			host = "::1"
		}
	}
	endpoint := object{"url": "wss://" + net.JoinHostPort(host, fmt.Sprint(address.Port)) + "/ws", "version": version, "protocol": protocol}
	temp := filepath.Join(root, "run/endpoint.tmp")
	os.Remove(temp)
	if e = privateFile(temp, []byte(encoded(endpoint))); e != nil {
		return e
	}
	if e = os.Rename(temp, filepath.Join(root, "run/endpoint.json")); e != nil {
		return e
	}
	mux := http.NewServeMux()
	authenticate := func(w http.ResponseWriter, r *http.Request) bool {
		if r.Header.Get("Authorization") != "Bearer "+c.Token {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return false
		}
		return true
	}
	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		if authenticate(w, r) {
			service.socket(w, r)
		}
	})
	mux.HandleFunc("/control", func(w http.ResponseWriter, r *http.Request) {
		if !authenticate(w, r) {
			return
		}
		if r.Method != "POST" {
			http.Error(w, "POST required", 405)
			return
		}
		var input object
		if json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&input) != nil {
			http.Error(w, "invalid control request", 400)
			return
		}
		result, e := service.control(text(input["method"]))
		w.Header().Set("Content-Type", "application/json")
		if e != nil {
			w.WriteHeader(409)
			json.NewEncoder(w).Encode(object{"error": e.Error()})
			return
		}
		json.NewEncoder(w).Encode(result)
	})
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second, TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12}}
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(signals)
	stopped := make(chan error, 1)
	go func() {
		stopped <- server.ServeTLS(listener, filepath.Join(root, "credentials/server.pem"), filepath.Join(root, "credentials/server.key"))
	}()
	select {
	case <-signals:
	case e = <-stopped:
		if !errors.Is(e, http.ErrServerClosed) {
			return e
		}
	}
	server.Close()
	service.stopAll()
	return nil
}

func backupDatabase(root string) error {
	lock, e := os.OpenFile(filepath.Join(root, "run/daemon.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer lock.Close()
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); e != nil {
		return fmt.Errorf("stop botdoned before database backup")
	}
	path := filepath.Join(root, "state.sqlite")
	if _, e = os.Stat(path); os.IsNotExist(e) {
		return nil
	}
	db, e := sql.Open("sqlite", path)
	if e != nil {
		return e
	}
	defer db.Close()
	temp := path + ".backup-" + identity()
	defer os.Remove(temp)
	if _, e = db.Exec("VACUUM INTO '" + strings.ReplaceAll(temp, "'", "''") + "'"); e != nil {
		return e
	}
	return os.Rename(temp, path+".pre-upgrade")
}

func migrateLegacy(root, source string) error {
	if _, e := os.Stat(filepath.Join(root, "state.sqlite")); e == nil {
		return nil
	}
	if _, e := os.Stat(source); os.IsNotExist(e) {
		return nil
	}
	sockets := []string{filepath.Join(filepath.Dir(source), "run/control.sock")}
	if runtime := os.Getenv("XDG_RUNTIME_DIR"); runtime != "" {
		sockets = append(sockets, filepath.Join(runtime, "bots/control.sock"))
	}
	for _, socket := range sockets {
		conn, e := net.DialTimeout("unix", socket, 500*time.Millisecond)
		if e == nil {
			conn.Close()
			return fmt.Errorf("legacy service is still running; stop it before migration")
		}
	}
	db, e := sql.Open("sqlite", source)
	if e != nil {
		return e
	}
	defer db.Close()
	temp := filepath.Join(root, "state.sqlite.migrating")
	if _, e = os.Stat(temp); e == nil {
		return fmt.Errorf("unfinished legacy migration exists: %s", temp)
	}
	if _, e = db.Exec("VACUUM INTO '" + strings.ReplaceAll(temp, "'", "''") + "'"); e != nil {
		os.Remove(temp)
		return e
	}
	return os.Rename(temp, filepath.Join(root, "state.sqlite"))
}

func Run() {
	syscall.Umask(0077)
	home, e := os.UserHomeDir()
	if e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
	flags := flag.NewFlagSet("botdoned", flag.ExitOnError)
	root := flags.String("root", filepath.Join(home, ".botdone"), "service directory")
	if e = flags.Parse(os.Args[1:]); e != nil {
		os.Exit(1)
	}
	method := "serve"
	if flags.NArg() > 0 {
		method = flags.Arg(0)
	}
	switch method {
	case "version":
		fmt.Println(version)
		return
	case "hash":
		data, e := os.ReadFile(os.Args[0])
		if e != nil {
			fmt.Fprintln(os.Stderr, e)
			os.Exit(1)
		}
		sum := sha256.Sum256(data)
		fmt.Println(hex.EncodeToString(sum[:]))
		return
	case "init":
		_, e = loadConfig(*root)
	case "serve":
		e = serve(*root)
	case "backup":
		e = backupDatabase(*root)
	case "migrate-legacy":
		if flags.NArg() != 2 {
			e = fmt.Errorf("migrate-legacy requires the old database path")
		} else {
			e = migrateLegacy(*root, flags.Arg(1))
		}
	case "inspect":
		var result object
		result, e = control(*root, "status")
		if e == nil {
			var c config
			c, e = loadConfig(*root)
			if e == nil {
				data, readErr := os.ReadFile(filepath.Join(*root, "run/endpoint.json"))
				e = readErr
				if e == nil {
					json.Unmarshal(data, &result)
					result["token"] = c.Token
					result["certificate"] = c.Certificate
					fmt.Println(encoded(result))
				}
			}
		}
	case "status", "prepare-upgrade", "resume":
		var result object
		result, e = control(*root, method)
		if e == nil {
			fmt.Println(encoded(result))
		}
	default:
		e = fmt.Errorf("unsupported command: %s", method)
	}
	if e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
}
