//go:build !unix

package main

import "os"

func terminalSize(*os.File) (cols, rows int) { return 0, 0 }
