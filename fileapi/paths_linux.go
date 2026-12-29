//go:build linux && (amd64 || arm64)

package main

import (
	"io/fs"
	"os"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

// Linux openat2 adds two restrictions to os.Root: do not follow *any* symlink
// and never cross a mount. The latter excludes even a bind of a host directory.
// os.Root supplies the remaining path operations on the pinned parent.
const (
	openat2    = 437 // include/uapi/asm-generic/unistd.h and x86 syscall_64.tbl
	noXdev     = 0x01
	noSymlinks = 0x04
	beneath    = 0x08
	pathOnly   = 0x200000
)

func validPath(name string) bool {
	return len(name) <= 4095 && fs.ValidPath(name) && !strings.ContainsRune(name, 0)
}

func openBelow(parent *os.File, name string, flags int) (*os.File, error) {
	p, err := syscall.BytePtrFromString(name)
	if err != nil {
		return nil, err
	}
	how := struct{ Flags, Mode, Resolve uint64 }{
		Flags:   uint64(flags | syscall.O_CLOEXEC),
		Resolve: beneath | noSymlinks | noXdev,
	}
	fd, _, errno := syscall.Syscall6(openat2, parent.Fd(), uintptr(unsafe.Pointer(p)),
		uintptr(unsafe.Pointer(&how)), unsafe.Sizeof(how), 0, 0)
	runtime.KeepAlive(parent)
	if errno != 0 {
		return nil, errno
	}
	return os.NewFile(fd, name), nil
}

func pinnedPath(file *os.File) string {
	return "/proc/self/fd/" + strconv.FormatUint(uint64(file.Fd()), 10)
}

// Use the no-replace operation for a public create or move. Checking existence
// before os.Rename would permit a concurrent creator's file to be overwritten.
func renameNew(src *os.File, old string, dst *os.File, name string) error {
	renameat2 := uintptr(316) // x86_64 syscall_64.tbl
	if runtime.GOARCH == "arm64" {
		renameat2 = 276
	}
	a, err := syscall.BytePtrFromString(old)
	if err != nil {
		return err
	}
	b, err := syscall.BytePtrFromString(name)
	if err != nil {
		return err
	}
	const noReplace = 1
	_, _, errno := syscall.Syscall6(renameat2, src.Fd(), uintptr(unsafe.Pointer(a)), dst.Fd(),
		uintptr(unsafe.Pointer(b)), noReplace, 0)
	runtime.KeepAlive(src)
	runtime.KeepAlive(dst)
	if errno != 0 {
		return errno
	}
	return nil
}
