//go:build unix

package main

import (
	"os/exec"
	"syscall"
)

// setProcessGroup makes cancelling cmd kill its whole process group, so make's
// children (go, gomobile, gradle) stop with it.
func setProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM) }
}
