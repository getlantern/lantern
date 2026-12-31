//go:build unix

package main

import (
	"os"
	"syscall"
	"unsafe"
)

// terminalSize returns f's terminal size in columns and rows, or zeros.
func terminalSize(f *os.File) (cols, rows int) {
	var ws struct{ row, col, x, y uint16 }
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), uintptr(syscall.TIOCGWINSZ), uintptr(unsafe.Pointer(&ws))); errno != 0 {
		return 0, 0
	}
	return int(ws.col), int(ws.row)
}
