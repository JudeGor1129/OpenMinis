// Native I/O for the two pinned computer definitions. Never exported to arbitrary scripts.
package main

import "C"
import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"golang.org/x/crypto/ssh"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

type mpMap map[string]any
type mpInput struct {
	ID, Op, Token, Host, User, Password, PrivateKey, Pin, Cmd, Stdin, Channel, Data, Html, Root string
	Port, Cols, Rows                                                                            int
	Files                                                                                       map[string]json.RawMessage
}
type mpSession struct {
	sync.Mutex
	closed     bool
	token      string
	phone, web *http.Server
	address    string
	ssh        *ssh.Client
	channels   map[string]*mpChannel
	conns      map[string]net.Conn
}
type mpChannel struct {
	s    *ssh.Session
	in   io.WriteCloser
	out  chan mpMap
	stop chan struct{}
}

var mpSessions sync.Map
var mpFail = errors.New("computer operation failed")

func mpID() string { b := make([]byte, 16); rand.Read(b); return hex.EncodeToString(b) }

//export MPComputerCall
func MPComputerCall(raw *C.char) *C.char {
	var q mpInput
	var result any
	err := json.Unmarshal([]byte(C.GoString(raw)), &q)
	if err == nil {
		result, err = mpDo(q)
	}
	if err != nil {
		result = mpMap{"error": true}
	}
	b, _ := json.Marshal(result)
	return C.CString(string(b))
}
func mpLogin(q mpInput) (*ssh.Client, string, error) {
	var pin string
	if q.Host == "" || q.Port < 1 || q.Port > 65535 {
		return nil, "", mpFail
	}
	cfg := &ssh.ClientConfig{User: q.User, HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
		pin = ssh.FingerprintSHA256(key)
		if q.Op == "probe" || pin != q.Pin {
			return mpFail
		}
		return nil
	}}
	if q.Op != "probe" {
		if strings.TrimSpace(q.PrivateKey) != "" {
			key, e := ssh.ParsePrivateKey([]byte(q.PrivateKey))
			if e != nil {
				return nil, "", e
			}
			cfg.Auth = []ssh.AuthMethod{ssh.PublicKeys(key)}
		} else if q.Password != "" {
			cfg.Auth = []ssh.AuthMethod{ssh.Password(q.Password)}
		} else {
			return nil, "", mpFail
		}
	}
	a := net.JoinHostPort(q.Host, strconv.Itoa(q.Port))
	conn, e := net.DialTimeout("tcp", a, 12*time.Second)
	if e != nil {
		return nil, "", e
	}
	conn.SetDeadline(time.Now().Add(20 * time.Second))
	c, ch, r, e := ssh.NewClientConn(conn, a, cfg)
	if e != nil {
		conn.Close()
		return nil, pin, e
	}
	conn.SetDeadline(time.Time{})
	return ssh.NewClient(c, ch, r), pin, nil
}
func mpDo(q mpInput) (any, error) {
	if q.Op == "probe" {
		_, pin, _ := mpLogin(q)
		if pin == "" {
			return nil, mpFail
		}
		return mpMap{"pin": pin}, nil
	}
	if q.ID == "" {
		return nil, mpFail
	}
	if q.Op == "init" {
		if len(q.Token) < 32 {
			return nil, mpFail
		}
		s := &mpSession{token: q.Token, channels: make(map[string]*mpChannel), conns: make(map[string]net.Conn)}
		l, e := net.Listen("tcp", "127.0.0.1:0")
		if e != nil {
			return nil, e
		}
		s.address = l.Addr().String()
		s.phone = &http.Server{Handler: http.HandlerFunc(s.command), ReadTimeout: 15 * time.Second, WriteTimeout: 15 * time.Second, MaxHeaderBytes: 16384}
		mpSessions.Store(q.ID, s)
		go s.phone.Serve(l)
		return mpMap{}, nil
	}
	v, ok := mpSessions.Load(q.ID)
	if !ok {
		return nil, mpFail
	}
	s := v.(*mpSession)
	s.Lock()
	c := s.ssh
	ch := s.channels[q.Channel]
	conn := s.conns[q.Channel]
	s.Unlock()
	switch q.Op {
	case "shutdown":
		mpSessions.Delete(q.ID)
		s.Lock()
		s.closed = true
		s.phone.Close()
		if s.web != nil {
			s.web.Close()
		}
		if s.ssh != nil {
			s.ssh.Close()
		}
		for _, x := range s.conns {
			x.Close()
		}
		for _, x := range s.channels {
			close(x.stop)
		}
		s.channels = nil
		s.Unlock()
	case "browser":
		return s.openPage(q)
	case "pipe":
		x, e := net.DialTimeout("tcp", s.address, 3*time.Second)
		if e != nil {
			return nil, e
		}
		k := mpID()
		s.Lock()
		defer s.Unlock()
		if s.closed || len(s.conns) > 32 {
			x.Close()
			return nil, mpFail
		}
		s.conns[k] = x
		return mpMap{"id": k}, nil
	case "read", "end", "writePipe", "closePipe":
		if conn == nil {
			return nil, mpFail
		}
		if q.Op == "read" {
			buf := make([]byte, 32768)
			n, _ := conn.Read(buf)
			if n == 0 {
				return nil, nil
			}
			return buf[:n], nil
		}
		if q.Op == "writePipe" {
			b, e := base64.StdEncoding.DecodeString(q.Data)
			if e != nil {
				return nil, e
			}
			_, e = conn.Write(b)
			return true, e
		}
		if q.Op == "end" {
			return true, conn.(*net.TCPConn).CloseWrite()
		}
		conn.Close()
		s.Lock()
		delete(s.conns, q.Channel)
		s.Unlock()
	case "connect":
		client, _, e := mpLogin(q)
		if e != nil {
			return nil, e
		}
		s.Lock()
		defer s.Unlock()
		if s.closed {
			client.Close()
			return nil, mpFail
		}
		s.ssh = client
	case "alive":
		return mpMap{"alive": c != nil}, nil
	case "forward":
		if c == nil {
			return nil, mpFail
		}
		l, e := c.Listen("tcp", "127.0.0.1:0")
		if e != nil {
			return nil, e
		}
		go func() {
			for {
				a, e := l.Accept()
				if e != nil {
					return
				}
				go func() {
					defer a.Close()
					b, e := net.DialTimeout("tcp", s.address, 4*time.Second)
					if e != nil {
						return
					}
					defer b.Close()
					go io.Copy(b, a)
					io.Copy(a, b)
				}()
			}
		}()
		return mpMap{"port": l.Addr().(*net.TCPAddr).Port}, nil
	case "run", "exec", "shell":
		return s.start(c, q)
	case "pull", "cancel", "write", "resize":
		if ch == nil {
			return nil, mpFail
		}
		switch q.Op {
		case "pull":
			select {
			case m := <-ch.out:
				return m, nil
			case <-ch.stop:
				return nil, mpFail
			}
		case "cancel":
			s.Lock()
			if s.channels[q.Channel] != nil {
				delete(s.channels, q.Channel)
				close(ch.stop)
			}
			s.Unlock()
			ch.s.Close()
		case "write":
			b, e := base64.StdEncoding.DecodeString(q.Data)
			if e != nil || ch.in == nil {
				return nil, mpFail
			}
			_, e = ch.in.Write(b)
			return true, e
		case "resize":
			return true, ch.s.WindowChange(q.Rows, q.Cols)
		}
	default:
		return nil, mpFail
	}
	return mpMap{}, nil
}
func (s *mpSession) command(w http.ResponseWriter, r *http.Request) {
	if r.Method != "POST" || subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+s.token)) != 1 {
		http.Error(w, "denied", 403)
		return
	}
	// No generic shell, file, proxy or OS bridge. Expose just these read-only commands.
	var text string
	switch r.URL.Path {
	case "/v1/commands/apple-time":
		text = time.Now().Format(time.RFC3339)
	case "/v1/commands/minis-info":
		text = "Minis iOS · provider API 1"
	default:
		http.NotFound(w, r)
		return
	}
	w.Header().Set("X-Minis-Exit", "0")
	io.WriteString(w, text+"\n")
}

type mpWriter struct {
	ch *mpChannel
	k  string
}

func (w mpWriter) Write(p []byte) (int, error) {
	select {
	case w.ch.out <- mpMap{w.k: string(p)}:
		return len(p), nil
	case <-w.ch.stop:
		return 0, io.ErrClosedPipe
	}
}
func (s *mpSession) start(c *ssh.Client, q mpInput) (any, error) {
	if c == nil {
		return nil, mpFail
	}
	x, e := c.NewSession()
	if e != nil {
		return nil, e
	}
	id := mpID()
	ch := &mpChannel{x, nil, make(chan mpMap, 8), make(chan struct{})}
	x.Stdout = mpWriter{ch, "stdout"}
	x.Stderr = mpWriter{ch, "stderr"}
	if q.Op == "shell" {
		ch.in, e = x.StdinPipe()
		if e == nil {
			e = x.RequestPty("xterm", q.Rows, q.Cols, ssh.TerminalModes{})
		}
		if e == nil {
			e = x.Shell()
		}
	} else {
		x.Stdin = strings.NewReader(q.Stdin)
		e = x.Start(q.Cmd)
	}
	if e != nil {
		x.Close()
		return nil, e
	}
	go func() {
		exit := 0
		if err := x.Wait(); err != nil {
			exit = 255
			if ex, ok := err.(*ssh.ExitError); ok {
				exit = ex.ExitStatus()
			}
		}
		select {
		case ch.out <- mpMap{"exit": exit}:
		case <-ch.stop:
		}
	}()
	if q.Op == "run" {
		defer close(ch.stop)
		defer x.Close()
		var a, b strings.Builder
		for m := range ch.out {
			if code, ok := m["exit"]; ok {
				return mpMap{"exit": code, "stdout": a.String(), "stderr": b.String()}, nil
			}
			if v, ok := m["stdout"].(string); ok {
				a.WriteString(v)
			}
			if v, ok := m["stderr"].(string); ok {
				b.WriteString(v)
			}
			if a.Len()+b.Len() > 1048576 {
				return nil, mpFail
			}
		}
	}
	s.Lock()
	defer s.Unlock()
	if s.closed {
		close(ch.stop)
		x.Close()
		return nil, mpFail
	}
	s.channels[id] = ch
	return mpMap{"channel": id}, nil
}

// Serve only the requested manifest via a random loopback path. No filesystem fallback.
func (s *mpSession) openPage(q mpInput) (any, error) {
	if !filepath.IsAbs(q.Root) || len(q.Files) > 1024 {
		return nil, mpFail
	}
	if err := os.MkdirAll(q.Root, 0700); err != nil {
		return nil, err
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	prefix := "/" + mpID() + "/"
	client := &http.Client{Timeout: 120 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return mpFail }}
	serve := func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.Host != l.Addr().String() || !strings.HasPrefix(r.URL.Path, prefix) {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Cross-Origin-Opener-Policy", "same-origin")
		w.Header().Set("Cross-Origin-Embedder-Policy", "require-corp")
		w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
		w.Header().Set("Content-Security-Policy", "default-src 'self' blob:; script-src 'self' 'unsafe-inline' 'unsafe-eval' blob:; connect-src 'self' blob:; frame-src 'none'")
		name := strings.TrimPrefix(r.URL.Path, prefix)
		if name == "" {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			io.WriteString(w, q.Html)
			return
		}
		f, ok := q.Files[name]
		if !ok {
			http.NotFound(w, r)
			return
		}
		ct := mime.TypeByExtension(filepath.Ext(name))
		if strings.HasSuffix(name, ".wasm") {
			ct = "application/wasm"
		}
		if ct == "" {
			ct = "application/octet-stream"
		}
		w.Header().Set("Content-Type", ct)
		var text string
		if json.Unmarshal(f, &text) == nil {
			io.WriteString(w, text)
			return
		}
		var file struct{ URL, SHA256 string }
		if json.Unmarshal(f, &file) != nil {
			http.NotFound(w, r)
			return
		}
		u, e := url.Parse(file.URL)
		hash, e2 := hex.DecodeString(file.SHA256)
		if e != nil || u.Scheme != "https" || u.User != nil || e2 != nil || len(hash) != 32 {
			http.NotFound(w, r)
			return
		}
		switch u.Hostname() {
		case "dl-cdn.alpinelinux.org", "raw.githubusercontent.com", "cdn.jsdelivr.net", "fastly.jsdelivr.net":
		default:
			http.NotFound(w, r)
			return
		}
		path := filepath.Join(q.Root, hex.EncodeToString(hash))
		data, e := os.ReadFile(path)
		valid := func() bool { sum := sha256.Sum256(data); return bytes.Equal(sum[:], hash) }
		if e != nil || !valid() {
			resp, e := client.Get(file.URL)
			if e != nil {
				http.NotFound(w, r)
				return
			}
			defer resp.Body.Close()
			data, e = io.ReadAll(io.LimitReader(resp.Body, 64<<20))
			if e != nil || resp.StatusCode != 200 || !valid() {
				http.NotFound(w, r)
				return
			}
			os.WriteFile(path, data, 0600)
		}
		w.Write(data)
	}
	srv := &http.Server{Handler: http.HandlerFunc(serve), ReadHeaderTimeout: 15 * time.Second}
	s.Lock()
	defer s.Unlock()
	if s.closed {
		l.Close()
		return nil, mpFail
	}
	if s.web != nil {
		s.web.Close()
	}
	s.web = srv
	go srv.Serve(l)
	return mpMap{"url": "http://" + l.Addr().String() + prefix}, nil
}
