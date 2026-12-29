package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const usage = `agentfs-files serve --root VIEW --socket PATH [--listen HOST:PORT --cert PEM --key PEM --client-ca PEM]
agentfs-files --socket PATH OPERATION RELATIVE_PATH [OPTIONS]
agentfs-files --url https://HOST:PORT --cert PEM --key PEM --ca PEM OPERATION RELATIVE_PATH [OPTIONS]

  list . [--offset N --limit N]    Show a page of names and types
  stat PATH                         Show metadata and revision
  read PATH [--offset N --limit N]  Stream file bytes to stdout
  mkdir PATH [--mode 0755]          Make a directory
  create PATH [--mode 0644]         Create a file from stdin
  replace PATH --revision REV       Replace a file with stdin
  edit PATH --revision REV --offset N --delete N   Splice stdin into a file
  rename PATH --revision REV --to DEST            Move without overwrite
  remove PATH --revision REV        Remove a file or empty directory

Offsets, lengths and delete counts use bytes for files, entries for directories.
Use --revision on list or read to reject changes between pages.
The local socket may also be set with AGENTFS_FILES_SOCKET.
`

func runServer(ctx context.Context, args []string) error {
	var opts serverOptions
	f := flag.NewFlagSet("serve", flag.ContinueOnError)
	f.StringVar(&opts.root, "root", "", "absolute path of one live view")
	f.StringVar(&opts.socket, "socket", os.Getenv("AGENTFS_FILES_SOCKET"), "path under a private directory")
	f.StringVar(&opts.listen, "listen", "", "optional HTTPS host:port")
	f.StringVar(&opts.cert, "cert", "", "server certificate chain (PEM)")
	f.StringVar(&opts.key, "key", "", "server private key (PEM)")
	f.StringVar(&opts.clientCA, "client-ca", "", "trusted client certificate authority (PEM)")
	if err := f.Parse(args); err != nil {
		return err
	}
	if f.NArg() != 0 {
		return errors.New("serve accepts options only")
	}
	return serve(ctx, opts, os.Stderr)
}

func client(ctx context.Context, args []string, in io.Reader, out io.Writer) error {
	flags := flag.NewFlagSet("agentfs-files", flag.ContinueOnError)
	flags.Usage = func() { fmt.Fprint(flags.Output(), usage) }
	socket := flags.String("socket", "", "local socket")
	base := flags.String("url", "", "HTTPS endpoint")
	cert := flags.String("cert", "", "client certificate chain")
	key := flags.String("key", "", "client key")
	ca := flags.String("ca", "", "server certificate authority")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() < 2 {
		return errors.New("specify an operation and a path, see --help")
	}
	op := flags.Arg(0)
	spec, ok := operations[op]
	if !ok {
		return fmt.Errorf("unknown operation %q", op)
	}
	parameters := flag.NewFlagSet(op, flag.ContinueOnError)
	rev := parameters.String("revision", "", "revision from stat")
	query := url.Values{"path": []string{flags.Arg(1)}}
	for _, name := range strings.Fields(spec.parameters) {
		parameters.Func(name, "set "+name, func(value string) error { query.Add(name, value); return nil })
	}
	if err := parameters.Parse(flags.Args()[2:]); err != nil {
		return err
	}
	if parameters.NArg() != 0 {
		return errors.New("unexpected positional argument")
	}
	if spec.conditional && *rev == "" {
		return errors.New("set --revision to the value from stat")
	}

	transport := &http.Transport{DisableCompression: true}
	if *base == "" {
		if *socket == "" {
			*socket = os.Getenv("AGENTFS_FILES_SOCKET")
		}
		if *socket == "" || *cert != "" || *key != "" || *ca != "" {
			return errors.New("use --socket for local requests or --url and credentials for HTTPS")
		}
		*base = "http://localhost"
		transport.DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", *socket)
		}
	} else {
		u, err := url.Parse(*base)
		if err != nil || *socket != "" || u.Scheme != "https" || u.Host == "" || u.User != nil ||
			(u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" {
			return errors.New("use --url https://HOST:PORT without --socket")
		}
		*base = "https://" + u.Host
		transport.TLSClientConfig, err = credentials(*cert, *key, *ca, false)
		if err != nil {
			return err
		}
	}
	defer transport.CloseIdleConnections()
	var body io.Reader
	if spec.body {
		data, err := io.ReadAll(io.LimitReader(in, maxBytes+1))
		if err != nil {
			return err
		}
		if len(data) > maxBytes {
			return errLarge
		}
		body = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(ctx, spec.method, *base+"/v1/"+op+"?"+query.Encode(), body)
	if err != nil {
		return err
	}
	if *rev != "" {
		req.Header.Set("If-Match", `"`+*rev+`"`)
	}
	cli := &http.Client{Transport: transport, Timeout: 45 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	// Page large reads over the same connection, refusing to combine revisions.
	offset, _ := strconv.ParseInt(query.Get("offset"), 10, 64)
	for {
		resp, err := cli.Do(req)
		if err != nil {
			return err
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			data, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
			resp.Body.Close()
			return fmt.Errorf("%s: %s", resp.Status, bytes.TrimSpace(data))
		}
		n, err := io.Copy(out, resp.Body)
		resp.Body.Close()
		if err != nil || op != "read" || query.Has("limit") {
			return err
		}
		size, err := strconv.ParseInt(resp.Header.Get("X-File-Size"), 10, 64)
		if err != nil || size < offset || n > size-offset {
			return errors.New("invalid read response size")
		}
		offset += n
		if offset == size {
			return nil
		}
		revision := resp.Header.Get("ETag")
		if n == 0 || revision == "" {
			return errors.New("incomplete read response")
		}
		req = req.Clone(ctx)
		req.Header.Set("If-Match", revision)
		query.Set("offset", strconv.FormatInt(offset, 10))
		req.URL.RawQuery = query.Encode()
	}
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	var err error
	if len(os.Args) > 1 && os.Args[1] == "serve" {
		err = runServer(ctx, os.Args[2:])
	} else {
		err = client(ctx, os.Args[1:], os.Stdin, os.Stdout)
	}
	if err != nil && !errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(os.Stderr, "agentfs-files:", err)
		os.Exit(1)
	}
}
