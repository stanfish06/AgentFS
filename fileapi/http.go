package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"syscall"
)

type request struct {
	op, path, to, revision string
	mode                   fs.FileMode
	limit                  int
	offset, delete         int64
}

type operation struct {
	method      string
	parameters  string
	body        bool
	conditional bool
}

var operations = map[string]operation{
	"list":    {method: "GET", parameters: "offset limit"},
	"stat":    {method: "GET"},
	"read":    {method: "GET", parameters: "offset limit"},
	"create":  {method: "POST", parameters: "mode", body: true},
	"replace": {method: "POST", body: true, conditional: true},
	"edit":    {method: "POST", parameters: "offset delete", body: true, conditional: true},
	"mkdir":   {method: "POST", parameters: "mode"},
	"rename":  {method: "POST", parameters: "to", conditional: true},
	"remove":  {method: "POST", conditional: true},
}

var errPrecondition = errors.New("send the last revision in If-Match")

func parse(r *http.Request, op string, spec operation) (request, error) {
	values, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		return request{}, errInvalid
	}
	q := request{op: op, path: values.Get("path"), mode: 0644, limit: maxBytes}
	if op == "mkdir" {
		q.mode = 0755
	}
	if op == "list" {
		q.limit = 100
	}
	if !validPath(q.path) || (q.path == "." && op != "list" && op != "stat") {
		return q, errInvalid
	}
	for key, args := range values {
		if len(args) != 1 || args[0] == "" || strings.ContainsAny(key, " \t\n") {
			return q, errInvalid
		}
		if key == "path" {
			continue
		}
		if !strings.Contains(" "+spec.parameters+" ", " "+key+" ") {
			return q, errInvalid
		}
		if key == "to" {
			q.to = args[0]
			if !validPath(q.to) || q.to == "." {
				return q, errInvalid
			}
			continue
		}
		base := 10
		if key == "mode" {
			base = 8
		}
		n, err := strconv.ParseUint(args[0], base, 63)
		if err != nil {
			return q, errInvalid
		}
		switch key {
		case "mode":
			if n > 0777 {
				return q, errInvalid
			}
			q.mode = fs.FileMode(n)
		case "limit":
			if n == 0 || n > maxBytes || (op == "list" && n > maxEntries) {
				return q, errInvalid
			}
			q.limit = int(n)
		case "offset":
			q.offset = int64(n)
		case "delete":
			q.delete = int64(n)
		default:
			return q, errInvalid
		}
	}
	if (op == "rename" && q.to == "") || (op == "edit" && (!values.Has("offset") || !values.Has("delete"))) {
		return q, errInvalid
	}

	if tags := r.Header.Values("If-Match"); len(tags) > 0 {
		if len(tags) != 1 || len(tags[0]) != 34 || tags[0][0] != '"' || tags[0][33] != '"' || op == "create" || op == "mkdir" {
			return q, errInvalid
		}
		q.revision = tags[0][1:33]
		if _, err = hex.DecodeString(q.revision); err != nil {
			return q, errInvalid
		}
	} else if spec.conditional {
		return q, errPrecondition
	}
	if tags := r.Header.Values("If-None-Match"); len(tags) > 0 &&
		(len(tags) != 1 || tags[0] != "*" || (op != "create" && op != "mkdir")) {
		return q, errInvalid
	}
	return q, nil
}

func writeJSON(w http.ResponseWriter, code int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(value)
}

func reject(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}

func fail(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, errPrecondition):
		reject(w, 428, "revision_required")
	case errors.Is(err, errStale):
		reject(w, 412, "stale_revision")
	case errors.Is(err, errInvalid), errors.Is(err, syscall.EINVAL), errors.Is(err, syscall.ENAMETOOLONG):
		reject(w, 400, "invalid_request")
	case errors.Is(err, errLarge):
		reject(w, 413, "size_limit")
	case errors.Is(err, errRange):
		reject(w, 416, "outside_file")
	case errors.Is(err, fs.ErrNotExist):
		reject(w, 404, "not_found")
	case errors.Is(err, syscall.ENOTEMPTY):
		reject(w, 409, "directory_not_empty")
	case errors.Is(err, fs.ErrExist):
		reject(w, 409, "already_exists")
	case errors.Is(err, errUnsupported), errors.Is(err, syscall.EISDIR), errors.Is(err, syscall.ENOTDIR):
		reject(w, 409, "unsupported_type")
	case errors.Is(err, fs.ErrPermission), errors.Is(err, syscall.ELOOP), errors.Is(err, syscall.EXDEV):
		reject(w, 403, "forbidden")
	case errors.Is(err, syscall.ENOSPC), errors.Is(err, syscall.EDQUOT):
		reject(w, 507, "full")
	case errors.Is(err, errPublished):
		reject(w, 500, "applied_verify_state")
	default:
		reject(w, 500, "io_error")
	}
}

func (v *view) handler() http.Handler {
	// Gate allocations before reading a body, without blocking other clients
	// behind a writer that has not finished sending its input.
	slots := make(chan struct{}, 16)
	origin := http.NewCrossOriginProtection()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if err := origin.Check(r); err != nil {
			reject(w, 403, "cross_origin")
			return
		}
		if r.Header.Get("Content-Encoding") != "" {
			reject(w, 415, "unsupported_encoding")
			return
		}
		name, ok := strings.CutPrefix(r.URL.Path, "/v1/")
		spec, known := operations[name]
		if !ok || !known {
			reject(w, 404, "unknown_operation")
			return
		}
		if r.Method != spec.method {
			w.Header().Set("Allow", spec.method)
			reject(w, 405, "method_not_allowed")
			return
		}
		select {
		case slots <- struct{}{}:
			defer func() { <-slots }()
		default:
			reject(w, 503, "busy")
			return
		}
		q, err := parse(r, name, spec)
		if err != nil {
			fail(w, err)
			return
		}
		var body []byte
		if spec.body {
			if r.ContentLength > maxBytes {
				fail(w, errLarge)
				return
			}
			body, err = io.ReadAll(http.MaxBytesReader(w, r.Body, maxBytes))
			if err != nil {
				var large *http.MaxBytesError
				if errors.As(err, &large) {
					fail(w, errLarge)
				} else {
					fail(w, errInvalid)
				}
				return
			}
		} else if r.ContentLength != 0 || len(r.TransferEncoding) > 0 {
			fail(w, errInvalid)
			return
		}

		var meta metadata
		var data []byte
		var items listing
		if spec.method == http.MethodGet {
			v.mu.RLock()
			switch name {
			case "stat":
				meta, err = inspect(v.dir, q.path)
				if err == nil && q.revision != "" && q.revision != meta.Revision {
					err = errStale
				}
			case "read":
				meta, data, err = v.read(q)
			case "list":
				items, err = v.list(q)
			}
			v.mu.RUnlock()
		} else {
			v.mu.Lock()
			if err = r.Context().Err(); err == nil {
				meta, err = v.mutate(q, body)
			}
			v.mu.Unlock()
		}
		if err != nil {
			if r.Header.Get("If-None-Match") == "*" && errors.Is(err, fs.ErrExist) {
				reject(w, http.StatusPreconditionFailed, "already_exists")
				return
			}
			fail(w, err)
			return
		}
		if name == "remove" {
			w.WriteHeader(204)
			return
		}
		if name == "list" {
			w.Header().Set("ETag", strconv.Quote(items.Revision))
			writeJSON(w, 200, items)
			return
		}
		w.Header().Set("ETag", strconv.Quote(meta.Revision))
		if name == "read" {
			w.Header().Set("Content-Type", "application/octet-stream")
			w.Header().Set("X-File-Size", strconv.FormatInt(meta.Size, 10))
			w.Header().Set("Content-Length", strconv.Itoa(len(data)))
			w.WriteHeader(200)
			_, _ = w.Write(data)
			return
		}
		code := 200
		if name == "create" || name == "mkdir" {
			code = 201
		}
		writeJSON(w, code, meta)
	})
}
