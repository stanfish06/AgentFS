package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"sync"
	"syscall"
	"unicode/utf8"
)

const (
	maxBytes   = 4 << 20
	maxEntries = 1000
)

var (
	errInvalid     = errors.New("invalid path or parameters")
	errUnsupported = errors.New("only regular files and directories are supported")
	errStale       = errors.New("revision changed, read it again")
	errLarge       = errors.New("operation exceeds the size limit")
	errRange       = errors.New("offset or deletion extends beyond the file")
	errPublished   = errors.New("operation applied, but its final state could not be confirmed")
)

// A single lock covers rename across two parent directories as well as the
// revision check and publication. No network read or write holds it.
type view struct {
	dir *os.File
	mu  sync.RWMutex
}

func openView(name string) (*view, error) {
	root, err := os.OpenRoot(name)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	fd, err := root.Open(".")
	if err != nil {
		return nil, err
	}
	info, err := fd.Stat()
	if err == nil && info.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		err = errors.New("the service must run as the view owner")
	}
	// Refuse another API writer with a separate revision lock on this view.
	if err == nil {
		err = syscall.Flock(int(fd.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	}
	if err != nil {
		fd.Close()
		return nil, err
	}
	return &view{dir: fd}, nil
}

type metadata struct {
	Kind       string      `json:"kind"`
	Size       int64       `json:"size"`
	Mode       fs.FileMode `json:"mode"`
	ModifiedNS int64       `json:"modified_ns"`
	Revision   string      `json:"revision"`
}

func describe(f *os.File) (metadata, error) {
	info, err := f.Stat()
	if err != nil {
		return metadata{}, err
	}
	kind := "file"
	if info.IsDir() {
		kind = "directory"
	} else if !info.Mode().IsRegular() {
		return metadata{}, errUnsupported
	}
	// Include ctime, since an editor can preserve size and mtime. New inodes
	// on atomic replacement invalidate earlier revisions even for identical bytes.
	st := info.Sys().(*syscall.Stat_t)
	token := sha256.Sum256([]byte(fmt.Sprintf("%d/%d/%d/%d/%d/%d/%d",
		st.Dev, st.Ino, st.Mode, st.Size, st.Mtim.Nano(), st.Ctim.Sec, st.Ctim.Nsec)))
	return metadata{kind, info.Size(), info.Mode().Perm(), info.ModTime().UnixNano(),
		hex.EncodeToString(token[:16])}, nil
}

func inspect(parent *os.File, name string) (metadata, error) {
	file, err := openBelow(parent, name, pathOnly)
	if err != nil {
		return metadata{}, err
	}
	defer file.Close()
	return describe(file)
}

// Check the object before opening it for I/O, including FIFOs and devices.
// Reopen the same descriptor even when a writer replaces its path.
func regular(parent *os.File, name string) (*os.File, metadata, error) {
	pin, err := openBelow(parent, name, pathOnly)
	if err != nil {
		return nil, metadata{}, err
	}
	defer pin.Close()
	m, err := describe(pin)
	if err != nil {
		return nil, metadata{}, err
	}
	if m.Kind != "file" {
		return nil, metadata{}, errUnsupported
	}
	file, err := os.Open(pinnedPath(pin))
	return file, m, err
}

type entry struct {
	Name string `json:"name"`
	Kind string `json:"kind"`
}
type listing struct {
	Entries  []entry `json:"entries"`
	Next     int64   `json:"next,omitempty"`
	Revision string  `json:"revision"`
}

func (v *view) list(q request) (listing, error) {
	dir, err := openBelow(v.dir, q.path, syscall.O_RDONLY|syscall.O_DIRECTORY)
	if err != nil {
		return listing{}, err
	}
	defer dir.Close()
	before, err := describe(dir)
	if err != nil {
		return listing{}, err
	}
	if q.revision != "" && q.revision != before.Revision {
		return listing{}, errStale
	}

	result := listing{Revision: before.Revision, Entries: make([]entry, 0, q.limit)}
	for skip := q.offset; skip > 0; {
		items, err := dir.ReadDir(int(min(skip, maxEntries)))
		if err != nil && err != io.EOF {
			return listing{}, err
		}
		if len(items) == 0 {
			return listing{}, errRange
		}
		skip -= int64(len(items))
	}
	items, err := dir.ReadDir(q.limit + 1)
	if err != nil && err != io.EOF {
		return listing{}, err
	}
	if len(items) > q.limit {
		items = items[:q.limit]
		result.Next = q.offset + int64(q.limit)
	}
	for _, item := range items {
		if !utf8.ValidString(item.Name()) {
			return listing{}, errUnsupported
		}
		kind := "other"
		switch {
		case item.IsDir():
			kind = "directory"
		case item.Type().IsRegular():
			kind = "file"
		case item.Type()&fs.ModeSymlink != 0:
			kind = "symlink"
		}
		result.Entries = append(result.Entries, entry{item.Name(), kind})
	}
	after, err := describe(dir)
	if err != nil {
		return listing{}, err
	}
	if before.Revision != after.Revision {
		return listing{}, errStale
	}
	return result, nil
}

func (v *view) read(q request) (metadata, []byte, error) {
	f, m, err := regular(v.dir, q.path)
	if err != nil {
		return m, nil, err
	}
	defer f.Close()
	if q.revision != "" && q.revision != m.Revision {
		return m, nil, errStale
	}
	if q.offset > m.Size {
		return m, nil, errRange
	}
	data := make([]byte, min(m.Size-q.offset, int64(q.limit)))
	if _, err = f.ReadAt(data, q.offset); err != nil {
		if err == io.EOF {
			return m, nil, errStale
		}
		return m, nil, err
	}
	after, err := describe(f)
	if err == nil && after.Revision != m.Revision {
		err = errStale
	}
	return m, data, err
}

type target struct {
	parent *os.File
	root   *os.Root
	name   string
}

func (v *view) target(name string) (*target, error) {
	if !validPath(name) || name == "." {
		return nil, errInvalid
	}
	parent, err := openBelow(v.dir, path.Dir(name), syscall.O_RDONLY|syscall.O_DIRECTORY)
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(pinnedPath(parent))
	if err != nil {
		parent.Close()
		return nil, err
	}
	return &target{parent, root, path.Base(name)}, nil
}

func (t *target) close() {
	t.root.Close()
	t.parent.Close()
}

func (t *target) expected(revision string) (metadata, error) {
	m, err := inspect(t.parent, t.name)
	if errors.Is(err, os.ErrNotExist) || (err == nil && revision != m.Revision) {
		err = errStale
	}
	return m, err
}

// Construct the entire new file beside the original. Arbitrary external tools
// do not take the service lock, so recheck the source immediately before rename.
func (t *target) publish(q request, body []byte, mode fs.FileMode) error {
	temp := ".agentfs-write-" + rand.Text()
	f, err := t.root.OpenFile(temp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer f.Close()
	defer func() {
		if temp != "" {
			t.root.Remove(temp)
		}
	}()
	var data io.Reader = bytes.NewReader(body)
	if q.op == "edit" {
		src, m, err := regular(t.parent, t.name)
		if err != nil {
			return err
		}
		defer src.Close()
		if m.Revision != q.revision {
			return errStale
		}
		if q.offset > m.Size || q.delete > m.Size-q.offset {
			return errRange
		}
		if m.Size-q.delete > maxBytes-int64(len(body)) {
			return errLarge
		}
		start := q.offset + q.delete
		data = io.MultiReader(io.NewSectionReader(src, 0, q.offset), data,
			io.NewSectionReader(src, start, m.Size-start))
	}
	if _, err = io.Copy(f, data); err != nil {
		return err
	}
	if err = f.Chmod(mode); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	info, err := f.Stat()
	if err != nil {
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	onDisk, err := t.root.Lstat(temp)
	if err != nil || !os.SameFile(info, onDisk) {
		return errStale
	}
	if q.op == "create" {
		err = renameNew(t.parent, temp, t.parent, t.name)
	} else {
		if _, err = t.expected(q.revision); err != nil {
			return err
		}
		err = t.root.Rename(temp, t.name)
	}
	if err == nil {
		temp = ""
	}
	return err
}

func (v *view) mutate(q request, body []byte) (metadata, error) {
	t, err := v.target(q.path)
	if err != nil {
		return metadata{}, err
	}
	defer t.close()
	mode := q.mode
	if q.op != "create" && q.op != "mkdir" {
		current, err := t.expected(q.revision)
		if err != nil {
			return metadata{}, err
		}
		if (q.op == "replace" || q.op == "edit") && current.Kind != "file" {
			return metadata{}, errUnsupported
		}
		mode = current.Mode
	}
	result := t
	switch q.op {
	case "create", "replace", "edit":
		err = t.publish(q, body, mode)
	case "mkdir":
		err = t.root.Mkdir(t.name, mode)
	case "remove":
		err = t.root.Remove(t.name)
	case "rename":
		dest, openErr := v.target(q.to)
		if openErr != nil {
			return metadata{}, openErr
		}
		defer dest.close()
		err = renameNew(t.parent, t.name, dest.parent, dest.name)
		result = dest
	default:
		return metadata{}, errInvalid
	}
	if err != nil {
		return metadata{}, err
	}
	if t.parent.Sync() != nil || (result != t && result.parent.Sync() != nil) {
		return metadata{}, errPublished
	}
	if q.op == "remove" {
		return metadata{}, nil
	}
	m, err := inspect(result.parent, result.name)
	if err != nil {
		return metadata{}, errPublished
	}
	return m, nil
}
