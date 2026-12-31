//go:build !unix

package main

import "os"

// lockFile takes no lock: androidbatt supports only Linux and macOS hosts.
func lockFile(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o644)
}
