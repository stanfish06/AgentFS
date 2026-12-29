// Run independent clients against the built service over real Unix connections.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type options struct {
	binary, results string
	samples, size   int
}

type trial struct {
	Operation string    `json:"operation"`
	Clients   int       `json:"clients"`
	Wall      int64     `json:"elapsed_ns"`
	Latency   [][]int64 `json:"requests_ns_by_client"`
	P50       int64     `json:"p50_ns"`
	P95       int64     `json:"p95_ns"`
	P99       int64     `json:"p99_ns"`
}

func request(ctx context.Context, client *http.Client, op, params, tag string, data []byte) (string, int64, error) {
	method, status := http.MethodGet, 200
	var body io.Reader
	switch op {
	case "create":
		status = 201
		method = http.MethodPost
		body = bytes.NewReader(data)
	case "edit":
		method = http.MethodPost
		body = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://localhost/v1/"+op+"?path="+params, body)
	if err != nil {
		return "", 0, err
	}
	if tag != "" {
		req.Header.Set("If-Match", tag)
	}
	start := time.Now()
	response, err := client.Do(req)
	if err != nil {
		return "", 0, err
	}
	reply, err := io.ReadAll(response.Body)
	response.Body.Close()
	elapsed := time.Since(start).Nanoseconds()
	if err != nil {
		return "", 0, err
	}
	revision := response.Header.Get("ETag")
	if response.StatusCode != status || revision == "" || revision == tag {
		return "", 0, fmt.Errorf("%s status %d, ETag %q: %.96s", op, response.StatusCode, revision, reply)
	}
	if op == "read" {
		if !bytes.Equal(reply, data) {
			return "", 0, errors.New("read returned different bytes")
		}
	} else {
		var info struct {
			Revision string `json:"revision"`
		}
		if json.Unmarshal(reply, &info) != nil || revision != `"`+info.Revision+`"` {
			return "", 0, errors.New("invalid metadata response")
		}
	}
	return revision, elapsed, nil
}

// One worker owns one connection and one file. The barrier excludes connection
// setup and the initial revision lookup from every timing.
func measure(ctx context.Context, op string, workers int, opts options, socket string, payload []byte) (trial, error) {
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	result := trial{Operation: op, Clients: workers, Latency: make([][]int64, workers)}
	start := make(chan struct{})
	var ready, finished sync.WaitGroup
	ready.Add(workers)
	for id := range workers {
		finished.Go(func() {
			var dials atomic.Int32
			transport := &http.Transport{DisableCompression: true, MaxConnsPerHost: 1, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				dials.Add(1)
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			}}
			defer transport.CloseIdleConnections()
			client := &http.Client{Transport: transport, Timeout: 30 * time.Second}
			file := fmt.Sprintf("seed-%02d", id)
			revision, _, err := request(ctx, client, "stat", file, "", nil)
			times := make([]int64, opts.samples)
			ready.Done()
			<-start
			if err != nil {
				cancel(err)
				return
			}
			for sample := range opts.samples {
				query, data, match := file, payload, ""
				switch op {
				case "create":
					query = fmt.Sprintf("new-%d-%d-%d", workers, id, sample)
				case "edit":
					query += "&offset=0&delete=1"
					data = []byte{byte(sample % 2)}
					match = revision
				}
				revision, times[sample], err = request(ctx, client, op, query, match, data)
				if err != nil {
					cancel(err)
					return
				}
			}
			if dials.Load() != 1 {
				cancel(errors.New("a connection was reopened"))
				return
			}
			result.Latency[id] = times
		})
	}
	ready.Wait()
	before := time.Now()
	close(start)
	finished.Wait()
	result.Wall = time.Since(before).Nanoseconds()
	if err := context.Cause(ctx); err != nil {
		return trial{}, err
	}
	times := slices.Concat(result.Latency...)
	slices.Sort(times)
	quantile := func(percent int) int64 { return times[(percent*len(times)+99)/100-1] }
	result.P50, result.P95, result.P99 = quantile(50), quantile(95), quantile(99)
	return result, nil
}

func run(ctx context.Context, opts options) error {
	if opts.samples < 1 || opts.samples > 10000 || opts.size < 1 || opts.size > 4<<20 ||
		int64(opts.size)*int64(opts.samples)*25 > 1<<30 {
		return errors.New("use 1 to 10000 samples, 1 byte to 4 MiB files and at most 1 GiB of created data")
	}
	base, err := filepath.Abs(opts.results)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(base, 0700); err != nil {
		return err
	}
	dir, err := os.MkdirTemp(base, "fileapi-")
	if err != nil {
		return err
	}
	fmt.Println("Run directory", dir)
	root := filepath.Join(dir, "workspace")
	if err = os.Mkdir(root, 0700); err != nil {
		return err
	}
	defer os.RemoveAll(root)
	var fs syscall.Statfs_t
	if err = syscall.Statfs(root, &fs); err != nil {
		return err
	}
	payload := bytes.Repeat([]byte{'x'}, opts.size)
	for i := range 16 {
		if err = os.WriteFile(filepath.Join(root, fmt.Sprintf("seed-%02d", i)), payload, 0600); err != nil {
			return err
		}
	}
	// A results path inside a long checkout can exceed sockaddr_un.sun_path.
	runtimeDir, err := os.MkdirTemp("", "agentfs-api-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(runtimeDir)
	socket := filepath.Join(runtimeDir, "api.sock")
	cmd := exec.Command(opts.binary, "serve", "--root", root, "--socket", socket)
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM}
	cmd.Stderr = os.Stderr
	if err = cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() {
		defer close(done)
		done <- cmd.Wait()
	}()
	defer func() {
		cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(12 * time.Second):
			cmd.Process.Kill()
			<-done
		}
	}()
	startup := time.After(10 * time.Second)
	for {
		conn, err := net.DialTimeout("unix", socket, 100*time.Millisecond)
		if err == nil {
			conn.Close()
			break
		}
		select {
		case err := <-done:
			return fmt.Errorf("service exited before startup: %v", err)
		case <-startup:
			return fmt.Errorf("service startup: %w", err)
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(10 * time.Millisecond):
		}
	}

	report := struct {
		Go         string  `json:"go"`
		Filesystem string  `json:"filesystem_magic"`
		Bytes      int     `json:"file_bytes"`
		Samples    int     `json:"samples_per_client"`
		Trials     []trial `json:"trials"`
	}{Go: runtime.Version(), Filesystem: fmt.Sprintf("%#x", fs.Type), Bytes: opts.size, Samples: opts.samples}
	fmt.Printf("%d requests/client, %d bytes/file, fs=%s, %s\n", opts.samples, opts.size, report.Filesystem, report.Go)
	fmt.Println("operation clients  requests/s     p50 ms    p95 ms    p99 ms")
	// Mutating trials come last. Every read observes the original seed bytes.
	for _, op := range []string{"stat", "read", "create", "edit"} {
		for _, n := range []int{1, 8, 16} {
			t, err := measure(ctx, op, n, opts, socket, payload)
			if err != nil {
				return fmt.Errorf("%s with %d clients: %w", op, n, err)
			}
			fmt.Printf("%-9s %7d %11.1f %10.3f %9.3f %9.3f\n", op, n, float64(opts.samples*n)*1e9/float64(t.Wall), float64(t.P50)/1e6, float64(t.P95)/1e6, float64(t.P99)/1e6)
			report.Trials = append(report.Trials, t)
		}
	}
	// Verify written payloads outside the timed request windows. A status-only
	// success with the wrong bytes invalidates the entire run.
	expectedEdit := bytes.Clone(payload)
	expectedEdit[0] = byte((opts.samples - 1) % 2)
	for _, n := range []int{1, 8, 16} {
		for id := range n {
			if err = ctx.Err(); err != nil {
				return err
			}
			seed := fmt.Sprintf("seed-%02d", id)
			if data, err := os.ReadFile(filepath.Join(root, seed)); err != nil || !bytes.Equal(data, expectedEdit) {
				return fmt.Errorf("edit verification failed for %s", seed)
			}
			for sample := range opts.samples {
				name := fmt.Sprintf("new-%d-%d-%d", n, id, sample)
				if data, err := os.ReadFile(filepath.Join(root, name)); err != nil || !bytes.Equal(data, payload) {
					return fmt.Errorf("create verification failed for %s", name)
				}
			}
		}
	}
	data, err := json.MarshalIndent(report, "", "  ")
	if err != nil {
		return err
	}
	tmp := filepath.Join(dir, "report.partial")
	if err = os.WriteFile(tmp, append(data, '\n'), 0600); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(dir, "report.json"))
}

func main() {
	var opts options
	flag.StringVar(&opts.binary, "binary", "../zig-out/bin/agentfs-files", "service binary")
	flag.StringVar(&opts.results, "results", "../bench/results", "directory on the filesystem under test")
	flag.IntVar(&opts.samples, "samples", 100, "samples per client")
	flag.IntVar(&opts.size, "bytes", 4096, "file size")
	flag.Parse()
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if err := run(ctx, opts); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
