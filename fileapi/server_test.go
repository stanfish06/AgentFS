package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type announcements chan string

func (a announcements) Write(data []byte) (int, error) {
	a <- strings.TrimSpace(string(data))
	return len(data), nil
}

func serviceOptions(t *testing.T) serverOptions {
	t.Helper()
	base := t.TempDir()
	if err := os.Chmod(base, 0700); err != nil {
		t.Fatal(err)
	}
	return serverOptions{root: t.TempDir(), socket: filepath.Join(base, "f.sock")}
}

func runService(t *testing.T, opts serverOptions) string {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	ready := make(announcements, 2)
	result := make(chan error, 1)
	go func() { result <- serve(ctx, opts, ready) }()
	next := func() string {
		t.Helper()
		select {
		case line := <-ready:
			return line
		case err := <-result:
			cancel()
			t.Fatalf("startup failed: %v", err)
		case <-time.After(5 * time.Second):
			cancel()
			t.Fatal("startup timed out")
		}
		return ""
	}
	if line := next(); line != "agentfs-files: ready" {
		cancel()
		t.Fatalf("unexpected readiness %q", line)
	}
	t.Cleanup(func() {
		cancel()
		select {
		case err := <-result:
			if err != nil {
				t.Errorf("shutdown failed: %v", err)
			}
		case <-time.After(12 * time.Second):
			t.Error("shutdown timed out")
		}
		if _, err := os.Lstat(opts.socket); !os.IsNotExist(err) {
			t.Errorf("socket remains after shutdown: %v", err)
		}
	})
	if opts.listen != "" {
		return next()
	}
	return ""
}

func TestUnix(t *testing.T) {
	opts := serviceOptions(t)
	runService(t, opts)
	info, err := os.Stat(opts.socket)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("socket permissions")
	}
	var dials atomic.Int32
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		dials.Add(1)
		return (&net.Dialer{}).DialContext(ctx, "unix", opts.socket)
	}}
	defer transport.CloseIdleConnections()
	conn := http.Client{Transport: transport, Timeout: 5 * time.Second}
	for i := range 3 {
		res, err := conn.Get("http://localhost/v1/list?path=.")
		if err != nil {
			t.Fatal(err)
		}
		_, err = io.Copy(io.Discard, res.Body)
		res.Body.Close()
		if err != nil || res.StatusCode != 200 || res.Proto != "HTTP/1.1" {
			t.Fatalf("request %d: %v %s", i, err, res.Status)
		}
	}
	if dials.Load() != 1 {
		t.Fatalf("made %d connections for three requests", dials.Load())
	}

	call := func(data []byte, args ...string) []byte {
		t.Helper()
		var result bytes.Buffer
		err := client(t.Context(), append([]string{"--socket", opts.socket}, args...), bytes.NewReader(data), &result)
		if err != nil {
			t.Fatal(err)
		}
		return result.Bytes()
	}
	sample := []byte{0, 1, 0xff, 2, 3}
	call(sample, "create", "x + #?%")
	if got := call(nil, "read", "x + #?%", "--offset", "1", "--limit", "3"); !bytes.Equal(got, sample[1:4]) {
		t.Fatal("CLI lost bytes")
	}
	large := bytes.Repeat([]byte{0, 4, 0, 10, 200}, maxBytes/5+200)
	if err := os.WriteFile(filepath.Join(opts.root, "large"), large, 0600); err != nil {
		t.Fatal(err)
	}
	if got := call(nil, "read", "large"); !bytes.Equal(got, large) {
		t.Fatalf("large read returned %d of %d bytes", len(got), len(large))
	}
}

func TestShutdownLeavesReplacementAlone(t *testing.T) {
	opts := serviceOptions(t)
	l, err := privateSocket(opts.socket)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if err := os.Rename(opts.socket, opts.socket+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(opts.socket, []byte("replacement"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := l.Close(); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(opts.socket); err != nil || string(data) != "replacement" {
		t.Fatalf("shutdown removed another file: %v", err)
	}
}

func TestUnixInterruptedBody(t *testing.T) {
	opts := serviceOptions(t)
	runService(t, opts)
	conn, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: opts.socket, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err = conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	const truncated = "POST /v1/create?path=partial HTTP/1.1\r\nHost: localhost\r\nContent-Length: 20\r\nConnection: close\r\n\r\nabc"
	if _, err = io.WriteString(conn, truncated); err != nil {
		t.Fatal(err)
	}
	if err = conn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if _, err = io.Copy(io.Discard, conn); err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(filepath.Join(opts.root, "partial")); !os.IsNotExist(err) {
		t.Fatal("incomplete request published a file")
	}
	if err = client(t.Context(), []string{"--socket", opts.socket, "create", "partial"}, strings.NewReader("complete"), io.Discard); err != nil {
		t.Fatal(err)
	}
}

func TestRefuseUnsafeEndpoints(t *testing.T) {
	opts := serviceOptions(t)
	opts.listen = "127.0.0.1:0"
	stop, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	if err := serve(stop, opts, io.Discard); err == nil {
		t.Fatal("allowed unauthenticated listener")
	}
	opts.listen = ""
	parent := filepath.Dir(opts.socket)
	if err := os.Mkdir(filepath.Join(opts.root, "inner"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(opts.root, "inner"), filepath.Join(parent, "link")); err != nil {
		t.Fatal(err)
	}
	opts.socket = parent + "/link/../f.sock"
	if err := serve(stop, opts, io.Discard); err == nil {
		t.Fatal("socket reached view through symlink and parent traversal")
	}
	opts.socket = filepath.Join(opts.root, "files.sock")
	if err := serve(stop, opts, io.Discard); err == nil {
		t.Fatal("created socket in view")
	}
	opts = serviceOptions(t)
	if err := os.Chmod(filepath.Dir(opts.socket), 0755); err != nil {
		t.Fatal(err)
	}
	if err := serve(stop, opts, io.Discard); err == nil {
		t.Fatal("allowed a shared socket directory")
	}
	if err := client(stop, []string{"--url", "http://localhost:0", "stat", "."}, nil, io.Discard); err == nil {
		t.Fatal("allowed plaintext URL")
	}
}

func credentialsForTest(t *testing.T, dir string) (caFile, serverCert, serverKey, clientCert, clientKey string) {
	t.Helper()
	save := func(name, kind string, body []byte) string {
		t.Helper()
		path := filepath.Join(dir, name+".pem")
		if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: body}), 0600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	pub, secret, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	der, err := x509.CreateCertificate(rand.Reader, ca, ca, pub, secret)
	if err != nil {
		t.Fatal(err)
	}
	caFile = save("root", "CERTIFICATE", der)
	leaf := func(name string, serial int64, usage x509.ExtKeyUsage) (string, string) {
		t.Helper()
		pub, key, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		cert := &x509.Certificate{SerialNumber: big.NewInt(serial), NotBefore: ca.NotBefore, NotAfter: ca.NotAfter,
			IPAddresses: []net.IP{net.ParseIP("127.0.0.1")}, ExtKeyUsage: []x509.ExtKeyUsage{usage}, KeyUsage: x509.KeyUsageDigitalSignature}
		der, err := x509.CreateCertificate(rand.Reader, cert, ca, pub, secret)
		if err != nil {
			t.Fatal(err)
		}
		keyBytes, err := x509.MarshalPKCS8PrivateKey(key)
		if err != nil {
			t.Fatal(err)
		}
		return save(name, "CERTIFICATE", der), save(name+"-key", "PRIVATE KEY", keyBytes)
	}
	serverCert, serverKey = leaf("server", 2, x509.ExtKeyUsageServerAuth)
	clientCert, clientKey = leaf("client", 3, x509.ExtKeyUsageClientAuth)
	return
}

func TestMutualTLS(t *testing.T) {
	opts := serviceOptions(t)
	ca, cert, key, clientCert, clientKey := credentialsForTest(t, t.TempDir())
	opts.listen = "127.0.0.1:0"
	opts.cert, opts.key, opts.clientCA = cert, key, ca
	address := runService(t, opts)
	remote := []string{"--url", address, "--ca", ca, "--cert", clientCert, "--key", clientKey, "create", "shared"}
	if err := client(t.Context(), remote, strings.NewReader("hello"), io.Discard); err != nil {
		t.Fatal(err)
	}
	var result bytes.Buffer
	if err := client(t.Context(), []string{"--socket", opts.socket, "read", "shared"}, nil, &result); err != nil || result.String() != "hello" {
		t.Fatalf("Unix and TLS do not share a view: %v %q", err, result.String())
	}
	for _, missingCert := range []bool{true, false} {
		cfg, err := credentials(clientCert, clientKey, ca, false)
		if err != nil {
			t.Fatal(err)
		}
		if missingCert {
			cfg.Certificates = nil
		} else {
			cfg.MinVersion = tls.VersionTLS12
			cfg.MaxVersion = tls.VersionTLS12
		}
		c := http.Client{Transport: &http.Transport{TLSClientConfig: cfg}, Timeout: 5 * time.Second}
		resp, err := c.Get(address + "/v1/read?path=shared")
		if err == nil {
			resp.Body.Close()
			t.Fatalf("TLS handshake accepted missingCert=%v", missingCert)
		}
	}
}

func TestSharedRevisionAcrossListeners(t *testing.T) {
	opts := serviceOptions(t)
	ca, cert, key, clientCert, clientKey := credentialsForTest(t, t.TempDir())
	opts.listen = "127.0.0.1:0"
	opts.cert, opts.key, opts.clientCA = cert, key, ca
	address := runService(t, opts)
	endpoints := map[string][]string{
		"local":  {"--socket", opts.socket},
		"remote": {"--url", address, "--ca", ca, "--cert", clientCert, "--key", clientKey},
	}
	var saved bytes.Buffer
	if err := client(t.Context(), append(endpoints["local"], "create", "note"), strings.NewReader("base"), &saved); err != nil {
		t.Fatal(err)
	}
	var base metadata
	if err := json.Unmarshal(saved.Bytes(), &base); err != nil || base.Revision == "" {
		t.Fatalf("missing revision: %s", saved.Bytes())
	}
	// Both callers saw the same revision. Only one may publish it.
	type result struct {
		writer string
		err    error
	}
	start := make(chan struct{})
	replies := make(chan result, len(endpoints))
	for name, endpoint := range endpoints {
		go func() {
			args := append(endpoint, "replace", "note", "--revision", base.Revision)
			<-start
			replies <- result{name, client(t.Context(), args, strings.NewReader(name), io.Discard)}
		}()
	}
	close(start)
	var winner string
	for range endpoints {
		r := <-replies
		if r.err == nil && winner == "" {
			winner = r.writer
		} else if r.err == nil || !strings.HasPrefix(r.err.Error(), "412 ") {
			t.Errorf("unexpected %s result: %v", r.writer, r.err)
		}
	}
	if winner == "" {
		t.Fatal("neither request applied")
	}
	for name, endpoint := range endpoints {
		var got bytes.Buffer
		if err := client(t.Context(), append(endpoint, "read", "note"), nil, &got); err != nil || got.String() != winner {
			t.Fatalf("%s read %q, wanted %q: %v", name, got.String(), winner, err)
		}
	}
}
