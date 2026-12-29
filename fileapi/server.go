package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

type serverOptions struct {
	root, socket, listen, cert, key, clientCA string
}

func credentials(certPath, keyPath, caPath string, server bool) (*tls.Config, error) {
	if certPath == "" || keyPath == "" || caPath == "" {
		return nil, errors.New("TLS requires a certificate, a key and a peer CA")
	}
	cert, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil {
		return nil, err
	}
	pem, err := os.ReadFile(caPath)
	if err != nil {
		return nil, err
	}
	ca := x509.NewCertPool()
	if !ca.AppendCertsFromPEM(pem) {
		return nil, errors.New("invalid peer CA")
	}
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{cert}}
	if server {
		cfg.ClientAuth = tls.RequireAndVerifyClientCert
		cfg.ClientCAs = ca
	} else {
		cfg.RootCAs = ca
	}
	return cfg, nil
}

func outside(root, name string) error {
	// Resolve links before cleaning any '..' components, as open does.
	resolved, err := filepath.EvalSymlinks(name)
	if err != nil {
		return err
	}
	resolved, err = filepath.Abs(resolved)
	if err != nil {
		return err
	}
	relative, err := filepath.Rel(root, resolved)
	if err != nil || filepath.IsLocal(relative) {
		return errors.New("keep the socket directory and authentication files outside the view")
	}
	return nil
}

type ownedSocket struct {
	*net.UnixListener
	name  string
	bound os.FileInfo
}

// The server and the caller can both close a listener. Clean up only once
// and only while the private directory still names this socket.
func (s *ownedSocket) Close() error {
	if err := s.UnixListener.Close(); err != nil {
		return err
	}
	current, err := os.Lstat(s.name)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err == nil && os.SameFile(s.bound, current) {
		return os.Remove(s.name)
	}
	return err
}

func privateSocket(name string) (net.Listener, error) {
	dir, err := os.Stat(filepath.Dir(name))
	if err != nil {
		return nil, err
	}
	if !dir.IsDir() || dir.Mode().Perm()&0077 != 0 || dir.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return nil, errors.New("use a private socket directory owned by the service user (0700)")
	}
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: name, Net: "unix"})
	if err != nil {
		return nil, err
	}
	l.SetUnlinkOnClose(false)
	info, err := os.Lstat(name)
	if err != nil {
		l.Close()
		return nil, err
	}
	socket := &ownedSocket{l, name, info}
	if err = os.Chmod(name, 0600); err != nil {
		socket.Close()
		return nil, err
	}
	return socket, nil
}

// Admission precedes TLS handshakes and allocating HTTP workers, including
// idle keep-alive connections. Unix and HTTPS have separate budgets.
type limitedListener struct {
	net.Listener
	clients chan struct{}
}
type limitedConn struct {
	net.Conn
	once    sync.Once
	clients chan struct{}
}

func (c *limitedConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(func() { <-c.clients })
	return err
}

func (l limitedListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		select {
		case l.clients <- struct{}{}:
			return &limitedConn{Conn: c, clients: l.clients}, nil
		default:
			c.Close()
		}
	}
}

func serve(ctx context.Context, opts serverOptions, ready io.Writer) error {
	if os.Geteuid() == 0 {
		return errors.New("run as the unprivileged owner of the view")
	}
	if !filepath.IsAbs(opts.root) || !filepath.IsAbs(opts.socket) {
		return errors.New("--root and --socket require absolute paths")
	}
	if filepath.Clean(opts.socket) != opts.socket {
		return errors.New("use a clean absolute socket path")
	}
	root, err := filepath.EvalSymlinks(opts.root)
	if err != nil {
		return err
	}
	if err = outside(root, filepath.Dir(opts.socket)); err != nil {
		return err
	}
	var config *tls.Config
	if opts.listen != "" {
		for _, name := range []string{opts.cert, opts.key, opts.clientCA} {
			if name == "" {
				return errors.New("--listen requires --cert, --key and --client-ca")
			}
			if err = outside(root, name); err != nil {
				return err
			}
		}
		config, err = credentials(opts.cert, opts.key, opts.clientCA, true)
		if err != nil {
			return err
		}
	} else if opts.cert != "" || opts.key != "" || opts.clientCA != "" {
		return errors.New("TLS options require --listen")
	}
	v, err := openView(root)
	if err != nil {
		return err
	}
	defer v.dir.Close()

	local, err := privateSocket(opts.socket)
	if err != nil {
		return err
	}
	defer local.Close()
	listeners := []net.Listener{limitedListener{local, make(chan struct{}, 64)}}
	if config != nil {
		remote, err := net.Listen("tcp", opts.listen)
		if err != nil {
			return err
		}
		defer remote.Close()
		listeners = append(listeners, tls.NewListener(limitedListener{remote, make(chan struct{}, 64)}, config))
	}
	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	server := &http.Server{
		Handler: v.handler(), Protocols: protocols,
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 30 * time.Second,
		WriteTimeout: 30 * time.Second, IdleTimeout: 90 * time.Second, MaxHeaderBytes: 8192,
	}
	results := make(chan error, len(listeners))
	for _, l := range listeners {
		go func() { results <- server.Serve(l) }()
	}
	fmt.Fprintln(ready, "agentfs-files: ready")
	if len(listeners) > 1 {
		fmt.Fprintln(ready, "https://"+listeners[1].Addr().String())
	}
	select {
	case <-ctx.Done():
	case err = <-results:
	}
	stop, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if shutdownErr := server.Shutdown(stop); shutdownErr != nil {
		server.Close()
		return shutdownErr
	}
	return err
}
