package control

import (
	"database/sql"
	"encoding/json"
	"fmt"
	_ "modernc.org/sqlite"
	"os"
	"path/filepath"
	"syscall"
)

type store struct {
	db   *sql.DB
	lock *os.File
}

func openStore(path string) (*store, State, error) {
	s := emptyState()
	if e := os.MkdirAll(filepath.Dir(path), 0700); e != nil {
		return nil, s, e
	}
	lock, e := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return nil, s, e
	}
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); e != nil {
		lock.Close()
		return nil, s, fmt.Errorf("数据库已由另一个 Server 管理")
	}
	file, e := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		lock.Close()
		return nil, s, e
	}
	file.Close()
	db, e := sql.Open("sqlite", path)
	if e != nil {
		lock.Close()
		return nil, s, e
	}
	db.SetMaxOpenConns(1)
	st := &store{db, lock}
	fail := func(e error) (*store, State, error) { st.close(); return nil, s, e }
	var version int
	if e = db.QueryRow("PRAGMA user_version").Scan(&version); e != nil {
		return fail(e)
	}
	if version > 1 {
		return fail(fmt.Errorf("业务数据库由更新版本创建，请升级 Server"))
	}
	if e = os.Chmod(path, 0600); e != nil {
		return fail(e)
	}
	for _, q := range []string{"PRAGMA busy_timeout=5000", "PRAGMA journal_mode=WAL", "CREATE TABLE IF NOT EXISTS records(kind TEXT NOT NULL,id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(kind,id))", "CREATE TABLE IF NOT EXISTS legacy_cache(id TEXT PRIMARY KEY,payload TEXT NOT NULL)", "PRAGMA user_version=1"} {
		if _, e = db.Exec(q); e != nil {
			return fail(e)
		}
	}
	rows, e := db.Query("SELECT kind,id,payload FROM records")
	if e != nil {
		return fail(e)
	}
	for rows.Next() {
		var kind, key, p string
		if e = rows.Scan(&kind, &key, &p); e != nil {
			break
		}
		switch kind {
		case "member":
			var m Member
			e = json.Unmarshal([]byte(p), &m)
			s.Members[key] = m
		case "project":
			var pjt Project
			e = json.Unmarshal([]byte(p), &pjt)
			s.Projects[key] = pjt
		case "runtime":
			var r Runtime
			e = json.Unmarshal([]byte(p), &r)
			if r.Permissions == nil {
				r.Permissions = map[string]Object{}
			}
			s.Runtimes[key] = r
		}
		if e != nil {
			break
		}
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		return fail(e)
	}
	return st, s, nil
}
func (s *store) close() {
	s.db.Close()
	syscall.Flock(int(s.lock.Fd()), syscall.LOCK_UN)
	s.lock.Close()
}
func (s *store) save(state State) error {
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if e = saveRecords(tx, state); e != nil {
		return e
	}
	return tx.Commit()
}
func saveRecords(tx *sql.Tx, state State) error {
	var e error
	rows, e := tx.Query("SELECT kind,id FROM records")
	if e != nil {
		return e
	}
	type key struct{ kind, id string }
	var removed []key
	for rows.Next() {
		var k key
		if e = rows.Scan(&k.kind, &k.id); e != nil {
			break
		}
		exists := false
		switch k.kind {
		case "member":
			_, exists = state.Members[k.id]
		case "project":
			_, exists = state.Projects[k.id]
		case "runtime":
			_, exists = state.Runtimes[k.id]
		}
		if !exists {
			removed = append(removed, k)
		}
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		return e
	}
	for _, k := range removed {
		if _, e = tx.Exec("DELETE FROM records WHERE kind=? AND id=?", k.kind, k.id); e != nil {
			return e
		}
	}
	put := func(kind, key string, v any) error {
		b, e := json.Marshal(v)
		if e != nil {
			return e
		}
		_, e = tx.Exec("INSERT INTO records VALUES(?,?,?) ON CONFLICT(kind,id) DO UPDATE SET payload=excluded.payload WHERE records.payload<>excluded.payload", kind, key, string(b))
		return e
	}
	for k, v := range state.Members {
		if e = put("member", k, v); e != nil {
			return e
		}
	}
	for k, v := range state.Projects {
		if e = put("project", k, v); e != nil {
			return e
		}
	}
	for k, v := range state.Runtimes {
		if e = put("runtime", k, v); e != nil {
			return e
		}
	}
	return nil
}
func (s *store) importLegacy(path string, state *State) error {
	if len(state.Members) > 0 || len(state.Projects) > 0 {
		return nil
	}
	if _, e := os.Stat(path); os.IsNotExist(e) {
		return nil
	}
	source, e := sql.Open("sqlite", "file:"+filepath.ToSlash(path)+"?mode=ro")
	if e != nil {
		return e
	}
	defer source.Close()
	var version int
	if e = source.QueryRow("PRAGMA user_version").Scan(&version); e != nil {
		return e
	}
	if version != 6 {
		return fmt.Errorf("旧数据库版本 %d 尚不支持，请先用旧客户端升级至 v6", version)
	}
	var count int
	if e = s.db.QueryRow("SELECT count(*) FROM legacy_cache WHERE id='__imported__'").Scan(&count); e != nil || count > 0 {
		return e
	}
	rows, e := source.Query("SELECT id,name,host,user,port,identity_file,codex_path,directory,backend,dsh_path,dsh_profile,coalesce(last_thread_id,''),coalesce(last_dsh_session_id,''),metadata,daemon_url FROM bots")
	if e != nil {
		return e
	}
	for rows.Next() {
		var m Member
		var meta string
		e = rows.Scan(&m.ID, &m.Name, &m.Host, &m.User, &m.Port, &m.IdentityFile, &m.CodexPath, &m.Directory, &m.Backend, &m.DshPath, &m.DshProfile, &m.LastThreadID, &m.LastDshSessionID, &meta, &m.DaemonURL)
		if e == nil {
			e = json.Unmarshal([]byte(meta), &m.Identity)
		}
		if e != nil {
			break
		}
		state.Members[m.ID] = m
		state.Runtimes[m.ID] = newRuntime(m.ID)
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		return e
	}
	rows, e = source.Query("SELECT payload FROM project_records")
	if e != nil {
		return e
	}
	for rows.Next() {
		var raw string
		var p Project
		if e = rows.Scan(&raw); e == nil {
			e = json.Unmarshal([]byte(raw), &p)
		}
		if e != nil {
			break
		}
		state.Projects[p.ID] = p
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		return e
	}
	rows, e = source.Query("SELECT bot_id,payload FROM runtime_cache")
	if e != nil {
		return e
	}
	cache := map[string]string{}
	for rows.Next() {
		var key, raw string
		if e = rows.Scan(&key, &raw); e != nil {
			break
		}
		cache[key] = raw
		var saved Object
		if e = json.Unmarshal([]byte(raw), &saved); e != nil {
			break
		}
		r := state.Runtimes[key]
		r.ID = key
		r.SessionID = str(saved["activeSessionID"])
		r.RunID = str(saved["supervisorRunID"])
		r.Sequence = num(saved["supervisorSequence"])
		r.Desired = saved["wasConnected"] == true
		r.Draft = str(saved["draft"])
		r.Uncertain = saved["taskUncertain"] == true
		for session, v := range obj(saved["sessions"]) {
			t := obj(v)
			if messages, ok := t["entries"].([]any); ok {
				for _, v := range messages {
					m := obj(v)
					r.Messages = append(r.Messages, Message{ID: str(m["id"]), Role: func() string {
						switch str(m["kind"]) {
						case "userMessage":
							return "user"
						case "agentMessage":
							return "assistant"
						default:
							return "tool"
						}
					}(), Text: str(m["text"]), Kind: func() string {
						if str(m["kind"]) == "agentMessage" || str(m["kind"]) == "userMessage" {
							return "text"
						}
						return "tool"
					}(), SessionID: session, At: now()})
				}
			}
		}
		state.Runtimes[key] = r
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		return e
	}
	tx, e := s.db.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	if e = saveRecords(tx, *state); e != nil {
		return e
	}
	for k, v := range cache {
		if _, e = tx.Exec("INSERT OR REPLACE INTO legacy_cache VALUES(?,?)", k, v); e != nil {
			return e
		}
	}
	if _, e = tx.Exec("INSERT INTO legacy_cache VALUES('__imported__',?)", path); e != nil {
		return e
	}
	return tx.Commit()
}
