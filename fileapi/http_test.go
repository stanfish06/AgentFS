package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
)

func newAPI(t *testing.T) (http.Handler, string) {
	t.Helper()
	root := t.TempDir()
	v, err := openView(root)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { v.dir.Close() })
	if duplicate, err := openView(root); err == nil {
		duplicate.dir.Close()
		t.Fatal("second writer acquired the same view")
	}
	return v.handler(), root
}

func invoke(api http.Handler, op, params string, data []byte, revision string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(operations[op].method, "/v1/"+op+"?path="+params, bytes.NewReader(data))
	if revision != "" {
		r.Header.Set("If-Match", revision)
	}
	w := httptest.NewRecorder()
	api.ServeHTTP(w, r)
	return w
}

func wantCode(t *testing.T, w *httptest.ResponseRecorder, status int) string {
	t.Helper()
	if w.Code != status {
		t.Fatalf("got %d, want %d: %.128s", w.Code, status, w.Body.String())
	}
	if status >= 400 {
		var failure struct{ Error string }
		if err := json.Unmarshal(w.Body.Bytes(), &failure); err != nil || failure.Error == "" {
			t.Fatalf("missing error code: %.128s", w.Body.String())
		}
	}
	if status >= 300 || status == 204 {
		return ""
	}
	tag := w.Header().Get("ETag")
	if len(tag) != 34 || !strings.HasPrefix(tag, `"`) || !strings.HasSuffix(tag, `"`) {
		t.Fatalf("missing revision: %q", tag)
	}
	return tag
}

func TestMutations(t *testing.T) {
	api, root := newAPI(t)
	wantCode(t, invoke(api, "mkdir", "src", nil, ""), 201)
	const name = "src/notes%20%23%2B"
	saved := wantCode(t, invoke(api, "create", name+"&mode=0755", []byte{0, 1, 2, 3, 4}, ""), 201)
	wantCode(t, invoke(api, "create", name, nil, ""), 409)
	page := invoke(api, "read", name+"&offset=1&limit=3", nil, saved)
	if wantCode(t, page, 200) != saved || !bytes.Equal(page.Body.Bytes(), []byte{1, 2, 3}) ||
		page.Header().Get("X-File-Size") != "5" {
		t.Fatal("wrong read range")
	}
	wantCode(t, invoke(api, "replace", name, nil, ""), 428)
	wantCode(t, invoke(api, "edit", name+"&offset=7&delete=2", nil, saved), 416)
	wantCode(t, invoke(api, "edit", name+"&offset=1&delete=99999999999", nil, saved), 416)
	edited := wantCode(t, invoke(api, "edit", name+"&offset=1&delete=3", []byte{255, 22}, saved), 200)
	data, err := os.ReadFile(filepath.Join(root, "src", "notes #+"))
	if err != nil || !bytes.Equal(data, []byte{0, 255, 22, 4}) {
		t.Fatalf("wrong edit: %v %v", data, err)
	}
	if st, err := os.Stat(filepath.Join(root, "src", "notes #+")); err != nil || st.Mode().Perm() != 0755 {
		t.Fatal("lost executable bit")
	}
	wantCode(t, invoke(api, "read", name, nil, saved), 412)
	wantCode(t, invoke(api, "remove", name, nil, saved), 412)
	wantCode(t, invoke(api, "rename", name+"&to=out", nil, saved), 412)
	current := wantCode(t, invoke(api, "replace", name, []byte("new"), edited), 200)
	wantCode(t, invoke(api, "rename", name+"&to=src", nil, current), 409)
	parent := wantCode(t, invoke(api, "stat", "src", nil, ""), 200)
	wantCode(t, invoke(api, "remove", "src", nil, parent), 409)
	published := wantCode(t, invoke(api, "rename", name+"&to=out", nil, current), 200)
	wantCode(t, invoke(api, "stat", name, nil, ""), 404)
	wantCode(t, invoke(api, "remove", "out", nil, published), 204)
	wantCode(t, invoke(api, "stat", "out", nil, ""), 404)
	empty := wantCode(t, invoke(api, "stat", "src", nil, ""), 200)
	wantCode(t, invoke(api, "remove", "src", nil, empty), 204)
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 0 {
		t.Fatalf("leftover files: %v %v", entries, err)
	}
}

func TestRaces(t *testing.T) {
	api, root := newAPI(t)
	const writers = 8
	var previous string
	for _, op := range []string{"create", "replace"} {
		start := make(chan struct{})
		replies := make(chan *httptest.ResponseRecorder, writers)
		var group sync.WaitGroup
		for i := range writers {
			group.Go(func() { <-start; replies <- invoke(api, op, "output", bytes.Repeat([]byte{byte(i)}, 64000), previous) })
		}
		close(start)
		group.Wait()
		close(replies)
		wins := 0
		for w := range replies {
			switch w.Code {
			case 200, 201:
				previous = wantCode(t, w, w.Code)
				wins++
			default:
				wantCode(t, w, map[string]int{"create": 409, "replace": 412}[op])
			}
		}
		if wins != 1 {
			t.Fatalf("%s applied %d times", op, wins)
		}
		f, err := os.ReadFile(filepath.Join(root, "output"))
		if err != nil || len(f) != 64000 || bytes.Count(f, f[:1]) != len(f) {
			t.Fatalf("torn publication: %v", err)
		}
	}
	// An editor can publish a same-size replacement outside this API.
	if err := os.WriteFile(filepath.Join(root, "edit"), make([]byte, 64000), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(root, "edit"), filepath.Join(root, "output")); err != nil {
		t.Fatal(err)
	}
	wantCode(t, invoke(api, "replace", "output", nil, previous), 412)
}

func TestCreatePrecondition(t *testing.T) {
	api, _ := newAPI(t)
	for _, op := range []string{"create", "mkdir"} {
		for _, status := range []int{201, 412} {
			req := httptest.NewRequest("POST", "/v1/"+op+"?path="+op, nil)
			req.Header.Set("If-None-Match", "*")
			w := httptest.NewRecorder()
			api.ServeHTTP(w, req)
			wantCode(t, w, status)
		}
	}
}

func TestViewBoundary(t *testing.T) {
	api, root := newAPI(t)
	outside := t.TempDir()
	if err := os.WriteFile(filepath.Join(outside, "secret"), []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "out")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(".", filepath.Join(root, "in")); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(filepath.Join(root, "fifo"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"%2Fetc%2Fpasswd", "..", "src%2F..%2Fx", "a%00b", "%FF", "x&path=y", "a//b"} {
		wantCode(t, invoke(api, "read", name, nil, ""), 400)
	}
	wantCode(t, invoke(api, "mkdir", ".", nil, ""), 400)
	wantCode(t, invoke(api, "read", "out/secret", nil, ""), 403)
	wantCode(t, invoke(api, "create", "in/file", nil, ""), 403)
	wantCode(t, invoke(api, "create", "out/existing", nil, ""), 403)
	wantCode(t, invoke(api, "read", "fifo", nil, ""), 409)
	rev := wantCode(t, invoke(api, "create", "ready", nil, ""), 201)
	wantCode(t, invoke(api, "rename", "ready&to=out/secret", nil, rev), 403)
	wantCode(t, invoke(api, "rename", "ready&to=..", nil, rev), 400)
	data, err := os.ReadFile(filepath.Join(outside, "secret"))
	if err != nil || string(data) != "private" {
		t.Fatal("unexpected change outside the view")
	}
}

func TestRequestLimits(t *testing.T) {
	api, _ := newAPI(t)
	wantCode(t, invoke(api, "list", ".&limit=1001", nil, ""), 400)
	wantCode(t, invoke(api, "stat", "x&extra=1", nil, ""), 400)
	wantCode(t, invoke(api, "create", "x&mode=4755", nil, ""), 400)
	wantCode(t, invoke(api, "read", "x&offset=-1", nil, ""), 400)
	wantCode(t, invoke(api, "read", "x&limit=0", nil, ""), 400)
	wantCode(t, invoke(api, "read", "x&limit=1&limit=2", nil, ""), 400)
	wantCode(t, invoke(api, "replace", "x", nil, "*"), 400)
	wantCode(t, invoke(api, "create", "x", make([]byte, maxBytes+1), ""), 413)
	r := httptest.NewRequest("POST", "/v1/create?path=x", bytes.NewReader(make([]byte, maxBytes+1)))
	r.ContentLength = -1
	w := httptest.NewRecorder()
	api.ServeHTTP(w, r)
	wantCode(t, w, 413)
	wantCode(t, invoke(api, "stat", "x", nil, ""), 404)
	for _, test := range []struct {
		method, path, origin string
		status               int
	}{
		{"GET", "/v1/remove?path=x", "", 405},
		{"POST", "/v1/create?path=x", "https://other.test", 403},
		{"GET", "/v1/workspaces", "", 404},
	} {
		r := httptest.NewRequest(test.method, test.path, nil)
		if test.origin != "" {
			r.Header.Set("Origin", test.origin)
		}
		w := httptest.NewRecorder()
		api.ServeHTTP(w, r)
		wantCode(t, w, test.status)
	}
}

func TestListPages(t *testing.T) {
	api, _ := newAPI(t)
	for i := range 5 {
		wantCode(t, invoke(api, "create", fmt.Sprint(i), nil, ""), 201)
	}
	var rev string
	found := map[string]bool{}
	for offset := int64(0); ; {
		w := invoke(api, "list", fmt.Sprintf(".&limit=2&offset=%d", offset), nil, rev)
		rev = wantCode(t, w, 200)
		var page listing
		if err := json.Unmarshal(w.Body.Bytes(), &page); err != nil || len(page.Entries) > 2 {
			t.Fatal("invalid directory page")
		}
		for _, item := range page.Entries {
			if found[item.Name] || item.Kind != "file" {
				t.Fatalf("unexpected entry %+v", item)
			}
			found[item.Name] = true
		}
		if page.Next == 0 {
			break
		}
		if page.Next <= offset {
			t.Fatal("cursor did not advance")
		}
		offset = page.Next
	}
	if len(found) != 5 {
		t.Fatalf("missing entries %v", found)
	}
	wantCode(t, invoke(api, "create", "new", nil, ""), 201)
	wantCode(t, invoke(api, "list", ".&offset=2", nil, rev), 412)
}
