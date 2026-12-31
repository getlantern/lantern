package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

// treeInfo identifies a git checkout as built.
type treeInfo struct {
	Dir      string `json:"dir,omitempty"`
	Commit   string `json:"commit,omitempty"`
	Branch   string `json:"branch,omitempty"`
	Describe string `json:"describe,omitempty"`
	// Dirty reports whether tracked or untracked files differ from Commit;
	// DiffFile then names the file holding the difference.
	Dirty    bool   `json:"dirty"`
	DiffFile string `json:"diff_file,omitempty"`
	// Untracked lists the untracked files the diff includes in full.
	Untracked []string `json:"untracked,omitempty"`
}

func git(ctx context.Context, dir string, args ...string) (string, error) {
	out, err := gitRaw(ctx, dir, args...)
	return strings.TrimSpace(string(out)), err
}

// gitRaw returns git's output untrimmed, as a diff must be kept.
func gitRaw(ctx context.Context, dir string, args ...string) ([]byte, error) {
	var stdout, stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", dir}, args...)...)
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("git %s in %s: %w: %s", strings.Join(args, " "), dir, err, strings.TrimSpace(stderr.String()))
	}
	return stdout.Bytes(), nil
}

// readTree records dir's commit and returns its uncommitted changes, untracked
// files included, as a binary git diff against HEAD, leaving out the paths in
// exclude.
func readTree(ctx context.Context, dir string, exclude ...string) (treeInfo, []byte, error) {
	info := treeInfo{Dir: dir}
	var err error
	if info.Commit, err = git(ctx, dir, "rev-parse", "HEAD"); err != nil {
		return info, nil, err
	}
	info.Branch, _ = git(ctx, dir, "symbolic-ref", "--short", "-q", "HEAD")
	info.Describe, _ = git(ctx, dir, "describe", "--tags", "--always")
	paths := []string{"--", "."}
	for _, e := range exclude {
		paths = append(paths, ":(exclude,literal)"+e)
	}
	diff, err := gitRaw(ctx, dir, append([]string{"diff", "--binary", "HEAD"}, paths...)...)
	if err != nil {
		return info, nil, err
	}
	var buf bytes.Buffer
	buf.Write(diff)
	untracked, err := gitRaw(ctx, dir, append([]string{"ls-files", "--others", "--exclude-standard", "-z"}, paths...)...)
	if err != nil {
		return info, nil, err
	}
	for _, f := range strings.Split(string(untracked), "\x00") {
		if f == "" {
			continue
		}
		info.Untracked = append(info.Untracked, f)
		var out bytes.Buffer
		cmd := exec.CommandContext(ctx, "git", "-C", dir, "diff", "--binary", "--no-index", "--", "/dev/null", f)
		cmd.Stdout = &out
		// git diff --no-index exits 1 when the files differ.
		var exit *exec.ExitError
		if err := cmd.Run(); err != nil && !(errors.As(err, &exit) && exit.ExitCode() == 1) {
			return info, nil, fmt.Errorf("diffing untracked %s: %w", f, err)
		}
		buf.Write(out.Bytes())
	}
	info.Dirty = buf.Len() > 0
	if info.Dirty {
		info.Describe += "-dirty"
	}
	return info, buf.Bytes(), nil
}
