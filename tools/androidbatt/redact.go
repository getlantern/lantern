package main

import (
	"bytes"
	"io"
	"os"
	"strings"
)

// redactor writes whole lines to w with the values of the named environment
// variables replaced by their names. It holds a partial line until the next
// newline or Flush. It is not safe for concurrent use.
type redactor struct {
	w   io.Writer
	r   *strings.Replacer
	buf []byte
}

func newRedactor(w io.Writer, env []string) *redactor {
	return &redactor{w: w, r: envReplacer(env)}
}

// envReplacer replaces the values of the named environment variables with
// their names.
func envReplacer(env []string) *strings.Replacer {
	var pairs []string
	for _, k := range env {
		if v := os.Getenv(k); v != "" {
			pairs = append(pairs, v, "["+k+"]")
		}
	}
	return strings.NewReplacer(pairs...)
}

func (r *redactor) Write(p []byte) (int, error) {
	r.buf = append(r.buf, p...)
	i := bytes.LastIndexByte(r.buf, '\n')
	if i < 0 {
		return len(p), nil
	}
	_, err := io.WriteString(r.w, r.r.Replace(string(r.buf[:i+1])))
	// The lines are dropped even on error, since w may have taken part of them.
	r.buf = append(r.buf[:0], r.buf[i+1:]...)
	if err != nil {
		return 0, err
	}
	return len(p), nil
}

// Flush writes any partial line.
func (r *redactor) Flush() error {
	if len(r.buf) == 0 {
		return nil
	}
	_, err := io.WriteString(r.w, r.r.Replace(string(r.buf)))
	r.buf = r.buf[:0]
	return err
}
