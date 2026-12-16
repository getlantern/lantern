package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"go/parser"
	"go/scanner"
	"go/token"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

const radianceModule = "github.com/getlantern/radiance"

// toolDir is this command's directory in lantern. Its changes never reach the
// APK, so the build leaves them out of the lantern diff and dirty state.
const toolDir = "tools/androidbatt"

// editMarker is appended to lantern's go.mod, before any edit, until the
// build has restored every file it changed, so a build killed before
// restoring is detected by the next one.
const editMarker = "// androidbatt: temporary edit, copy back every file, at its path in lantern, from "

// lanternMakefile is loaded alongside lantern's Makefile to add two targets. Building the APK
// through lantern's own android_apk_for_abi keeps its flags, ABI checks and
// signing in step with what lantern ships; android-apk-release itself can't be
// used because it also builds armeabi-v7a, which the arm64-only AAR fails.
const lanternMakefile = `
androidbatt-print:
	@echo 'ANDROID_LIB_PATH=$(ANDROID_LIB_PATH)'
	@echo 'ANDROID_LIB_BUILD=$(ANDROID_LIB_BUILD)'
	@echo 'GO_VERSION=$(GO_VERSION)'

androidbatt-apk: android-identity-profile $(MAYBE_STEALTH_PROFILE)
	$(call android_apk_for_abi,arm64-v8a,android-arm64,$(ANDROIDBATT_APK))
`

type replaceRule struct {
	Old string `json:"old"`
	New string `json:"new"`
}

// lanternTree is a lantern checkout being built from. Files it edits are
// backed up and put back by finish.
type lanternTree struct {
	dir      string
	makefile string
	backup   string
	saved    map[string]bool // relative path -> existed before
	vars     map[string]string
	lock     *os.File
	// keepBackup is set when finish could not restore everything.
	keepBackup bool
	makeEnv    []string
}

// openLantern locks the checkout at dir against other androidbatt builds
// until close is called.
func openLantern(ctx context.Context, dir, work string) (l *lanternTree, err error) {
	dir, err = filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	// Git and go report resolved paths, which a symlinked dir wouldn't match.
	if resolved, err := filepath.EvalSymlinks(dir); err == nil {
		dir = resolved
	}
	gitDir, err := git(ctx, dir, "rev-parse", "--absolute-git-dir")
	if err != nil {
		return nil, fmt.Errorf("%s is not a git checkout: %w", dir, err)
	}
	lock, err := lockFile(filepath.Join(gitDir, "androidbatt.lock"))
	if err != nil {
		return nil, fmt.Errorf("another androidbatt build is using %s: %w", dir, err)
	}
	// The backup lives beside the lock, not in the temporary directory, so a
	// host reboot mid-build can't lose it.
	backup, err := os.MkdirTemp(gitDir, "androidbatt-backup-")
	if err != nil {
		lock.Close()
		return nil, err
	}
	defer func() {
		if err != nil {
			os.RemoveAll(backup)
			lock.Close()
		}
	}()
	for _, f := range []string{"go.mod", "go.sum"} {
		if fi, err := os.Lstat(filepath.Join(dir, f)); err == nil && fi.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("%s/%s is a symlink; the build edits it in place", dir, f)
		}
	}
	gomod, err := os.ReadFile(filepath.Join(dir, "go.mod"))
	if err != nil {
		return nil, fmt.Errorf("%s is not a lantern checkout: %w", dir, err)
	}
	if i := bytes.Index(gomod, []byte(editMarker)); i >= 0 {
		line, _, _ := bytes.Cut(gomod[i:], []byte("\n"))
		return nil, fmt.Errorf("%s/go.mod still has an edit from an interrupted androidbatt build (%s); copy back every file in that backup, at its path in lantern, as androidbatt's README describes, before building", dir, line)
	}
	if !bytes.Contains(gomod, []byte(radianceModule+" ")) {
		return nil, fmt.Errorf("%s/go.mod does not require %s", dir, radianceModule)
	}
	l = &lanternTree{
		lock:     lock,
		dir:      dir,
		makefile: filepath.Join(work, "androidbatt.mk"),
		backup:   backup,
		saved:    map[string]bool{},
		vars:     map[string]string{},
	}
	if err := os.WriteFile(l.makefile, []byte(lanternMakefile), 0o644); err != nil {
		return nil, err
	}
	out, err := l.makeOutput(ctx, "-s", "--no-print-directory", "androidbatt-print")
	if err != nil {
		return nil, err
	}
	sc := bufio.NewScanner(strings.NewReader(out))
	for sc.Scan() {
		if k, v, ok := strings.Cut(sc.Text(), "="); ok {
			l.vars[k] = v
		}
	}
	if l.vars["ANDROID_LIB_PATH"] == "" || l.vars["ANDROID_LIB_BUILD"] == "" {
		return nil, fmt.Errorf("lantern's Makefile in %s defines no ANDROID_LIB_PATH; this lantern ref predates androidbatt's support", dir)
	}
	return l, nil
}

// close releases the lock and removes the backup unless finish failed.
func (l *lanternTree) close() {
	if !l.keepBackup {
		os.RemoveAll(l.backup)
	}
	l.lock.Close()
}

func (l *lanternTree) makeCmd(ctx context.Context, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "make", append([]string{"-f", "Makefile", "-f", l.makefile, "android.abis=arm64-v8a"}, args...)...)
	cmd.Dir = l.dir
	// Under make build-androidbatt, MAKEFLAGS would pass that make's
	// command-line variables on as overrides of lantern's own, and
	// GNUMAKEFLAGS could override buildGoEnv.
	cmd.Env = append(slices.DeleteFunc(os.Environ(), func(kv string) bool {
		k, _, _ := strings.Cut(kv, "=")
		return k == "MAKEFLAGS" || k == "GNUMAKEFLAGS" || k == "MFLAGS" || k == "MAKELEVEL"
	}), append(slices.Clone(buildGoEnv), l.makeEnv...)...)
	setProcessGroup(cmd)
	return cmd
}

func (l *lanternTree) makeOutput(ctx context.Context, args ...string) (string, error) {
	var stderr bytes.Buffer
	cmd := l.makeCmd(ctx, args...)
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("make %s in %s: %w: %s", strings.Join(args, " "), l.dir, err, strings.TrimSpace(stderr.String()))
	}
	return string(out), nil
}

func (l *lanternTree) make(ctx context.Context, log io.Writer, args ...string) error {
	cmd := l.makeCmd(ctx, args...)
	cmd.Stdout, cmd.Stderr = log, log
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("make %s in %s: %w", strings.Join(args, " "), l.dir, err)
	}
	return nil
}

// checkAssets reports a file that lantern's pubspec.yaml bundles but the
// checkout lacks, which would fail a full build minutes in. app.env is
// git-ignored, so a new worktree has none.
func (l *lanternTree) checkAssets() error {
	pubspec, err := os.ReadFile(filepath.Join(l.dir, "pubspec.yaml"))
	if err != nil {
		return err
	}
	for _, line := range strings.Split(string(pubspec), "\n") {
		item, ok := strings.CutPrefix(strings.TrimSpace(line), "-")
		item, _, _ = strings.Cut(item, "#")
		if !ok || strings.Trim(strings.TrimSpace(item), `"'`) != "app.env" {
			continue
		}
		if _, err := os.Stat(filepath.Join(l.dir, "app.env")); err != nil {
			return fmt.Errorf("lantern's pubspec.yaml bundles app.env, which %s lacks; lantern's README-dev.md says where to get it, or build with -swap: %w", l.dir, err)
		}
	}
	return nil
}

// save backs up rel, or remembers that it did not exist, before it changes.
func (l *lanternTree) save(rel string) error {
	if _, done := l.saved[rel]; done {
		return nil
	}
	src, dst := filepath.Join(l.dir, rel), filepath.Join(l.backup, rel)
	fi, err := os.Lstat(src)
	if errors.Is(err, os.ErrNotExist) {
		l.saved[rel] = false
		return nil
	}
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	if err := copyEntry(src, dst, fi); err != nil {
		return err
	}
	l.saved[rel] = true
	return nil
}

// copyEntry copies a regular file with its permissions, or a symlink as a
// symlink, replacing dst.
func copyEntry(src, dst string, fi os.FileInfo) error {
	if err := os.Remove(dst); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		target, err := os.Readlink(src)
		if err != nil {
			return err
		}
		return os.Symlink(target, dst)
	}
	b, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	return os.WriteFile(dst, b, fi.Mode().Perm())
}

// restore puts back the given saved files, or all of them when none are named.
// A file whose restore fails stays saved, so its backup is kept.
func (l *lanternTree) restore(rels ...string) error {
	if len(rels) == 0 {
		for rel := range l.saved {
			rels = append(rels, rel)
		}
	}
	var errs []error
	for _, rel := range rels {
		existed, ok := l.saved[rel]
		if !ok {
			continue
		}
		if err := l.restoreFile(rel, existed); err != nil {
			errs = append(errs, err)
			continue
		}
		delete(l.saved, rel)
	}
	return errors.Join(errs...)
}

func (l *lanternTree) restoreFile(rel string, existed bool) error {
	dst := filepath.Join(l.dir, rel)
	if !existed {
		if err := os.Remove(dst); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	src := filepath.Join(l.backup, rel)
	fi, err := os.Lstat(src)
	if err != nil {
		return err
	}
	return copyEntry(src, dst, fi)
}

// pointAtRadiance makes lantern build radiance from src. Replaces only apply
// in the main module, so radiance's own replace directives are copied into
// lantern's go.mod; where lantern replaces the same module differently,
// radiance's wins and the overridden rule is returned.
func (l *lanternTree) pointAtRadiance(ctx context.Context, src string, log io.Writer) (applied, overridden []replaceRule, err error) {
	radReplaces, err := goModReplaces(ctx, src)
	if err != nil {
		return nil, nil, err
	}
	lanReplaces, err := goModReplaces(ctx, l.dir)
	if err != nil {
		return nil, nil, err
	}
	applied = append(radReplaces, replaceRule{Old: radianceModule, New: src})
	existing := map[string]string{}
	for _, r := range lanReplaces {
		existing[r.Old] = r.New
	}
	args := []string{"mod", "edit"}
	for _, r := range applied {
		if prev, ok := existing[r.Old]; ok && prev != r.New && r.Old != radianceModule {
			overridden = append(overridden, replaceRule{Old: r.Old, New: prev})
		}
		args = append(args, "-replace="+r.Old+"="+r.New)
	}
	if err := l.goCmd(ctx, log, args...); err != nil {
		return nil, nil, err
	}
	if err := l.goCmd(ctx, log, "mod", "tidy"); err != nil {
		return nil, nil, err
	}
	return applied, overridden, nil
}

// markEdit backs up go.mod and go.sum and appends editMarker to go.mod. Every
// other file must be saved first.
func (l *lanternTree) markEdit() error {
	for _, rel := range []string{"go.mod", "go.sum"} {
		if err := l.save(rel); err != nil {
			return err
		}
	}
	f, err := os.OpenFile(filepath.Join(l.dir, "go.mod"), os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(f, "\n%s%s\n", editMarker, l.backup)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// pinnedRadiance describes the radiance lantern's go.mod at dir builds: a
// local replace's git checkout with its diff, else the replacement's or the
// required module version.
func pinnedRadiance(ctx context.Context, dir string) (info treeInfo, diff []byte, chosenBy string, err error) {
	mod, err := goModJSON(ctx, dir)
	if err != nil {
		return info, nil, "", err
	}
	version := mod.radianceVersion()
	var rep *goModReplace
	for i, r := range mod.Replace {
		// As in Go, a replace of the required version outranks an unversioned one.
		if r.Old.Path == radianceModule && (r.Old.Version == version || r.Old.Version == "" && rep == nil) {
			rep = &mod.Replace[i]
		}
	}
	switch {
	case rep == nil:
		info.Describe = radianceModule + "@" + version
		return info, nil, "lantern's go.mod require", nil
	case rep.New.Version != "":
		info.Describe = rep.New.Path + "@" + rep.New.Version
		return info, nil, "lantern's go.mod replace", nil
	}
	local := rep.New.Path
	if !filepath.IsAbs(local) {
		local = filepath.Join(dir, local)
	}
	chosenBy = "lantern's go.mod replace => " + rep.New.Path
	if !isRepoRoot(ctx, local) {
		return treeInfo{Dir: local, Describe: local}, nil, chosenBy + " (not the root of a git checkout, so no commit or diff)", nil
	}
	info, diff, err = readTree(ctx, local)
	return info, diff, chosenBy, err
}

// isRepoRoot reports whether dir is the top of a git checkout, not just
// inside one.
func isRepoRoot(ctx context.Context, dir string) bool {
	top, err := git(ctx, dir, "rev-parse", "--show-toplevel")
	if err != nil {
		return false
	}
	a, errA := filepath.EvalSymlinks(top)
	b, errB := filepath.EvalSymlinks(dir)
	return errA == nil && errB == nil && a == b
}

type goMod struct {
	Require []struct{ Path, Version string }
	Replace []goModReplace
}

type goModReplace struct {
	Old, New struct{ Path, Version string }
}

func (m goMod) radianceVersion() string {
	for _, r := range m.Require {
		if r.Path == radianceModule {
			return r.Version
		}
	}
	return ""
}

func goModJSON(ctx context.Context, dir string) (goMod, error) {
	var mod goMod
	cmd := exec.CommandContext(ctx, "go", "mod", "edit", "-json")
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), buildGoEnv...)
	out, err := cmd.Output()
	if err != nil {
		return mod, fmt.Errorf("go mod edit -json in %s: %w", dir, err)
	}
	return mod, json.Unmarshal(out, &mod)
}

// buildGoEnv makes the build use go.mod alone, which is what build.json
// records; a go.work could replace radiance without showing there.
var buildGoEnv = []string{"GOWORK=off"}

// ignoredWorkspace returns the go.work Go would otherwise use in lantern, or
// "".
func (l *lanternTree) ignoredWorkspace(ctx context.Context) string {
	cmd := exec.CommandContext(ctx, "go", "env", "GOWORK")
	cmd.Dir = l.dir
	out, err := cmd.Output()
	if w := strings.TrimSpace(string(out)); err == nil && w != "off" {
		return w
	}
	return ""
}

// checkOutputsIgnored refuses outputs inside the checkout that git doesn't
// ignore: tracked files, or ones the next build would count as lantern
// changes.
func (l *lanternTree) checkOutputsIgnored(ctx context.Context, out string) error {
	if dir, err := filepath.EvalSymlinks(filepath.Dir(out)); err == nil {
		out = filepath.Join(dir, filepath.Base(out))
	}
	for _, suffix := range append([]string{""}, buildSidecars...) {
		rel, err := filepath.Rel(l.dir, out+suffix)
		if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			continue
		}
		// The ./ keeps a leading ':' from reading as pathspec magic.
		if _, err := git(ctx, l.dir, "check-ignore", "-q", "--", "./"+filepath.ToSlash(rel)); err != nil {
			return fmt.Errorf("%s is inside lantern and not git-ignored; write -o elsewhere or under bin/", rel)
		}
	}
	return nil
}

func (l *lanternTree) goCmd(ctx context.Context, log io.Writer, args ...string) error {
	cmd := exec.CommandContext(ctx, "go", args...)
	cmd.Dir = l.dir
	cmd.Env = append(os.Environ(), append(buildGoEnv, "GOFLAGS=")...)
	cmd.Stdout, cmd.Stderr = log, log
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("go %s in %s: %w", strings.Join(args, " "), l.dir, err)
	}
	return nil
}

// goModReplaces returns dir's go.mod replace directives with local paths made
// absolute.
func goModReplaces(ctx context.Context, dir string) ([]replaceRule, error) {
	mod, err := goModJSON(ctx, dir)
	if err != nil {
		return nil, err
	}
	var rules []replaceRule
	for _, r := range mod.Replace {
		old := r.Old.Path
		if r.Old.Version != "" {
			old += "@" + r.Old.Version
		}
		newPath := r.New.Path
		if r.New.Version != "" {
			newPath += "@" + r.New.Version
		} else if !filepath.IsAbs(newPath) {
			newPath = filepath.Join(dir, newPath)
		}
		rules = append(rules, replaceRule{Old: old, New: newPath})
	}
	return rules, nil
}

// changedTracked returns lantern's tracked files whose working copy or
// staged copy differs from HEAD.
func (l *lanternTree) changedTracked(ctx context.Context) (map[string]bool, error) {
	changed := map[string]bool{}
	for _, staged := range []bool{false, true} {
		args := []string{"diff", "--name-only", "-z"}
		if staged {
			args = append(args, "--cached")
		}
		out, err := gitRaw(ctx, l.dir, append(args, "HEAD")...)
		if err != nil {
			return nil, err
		}
		for _, f := range strings.Split(string(out), "\x00") {
			if f != "" {
				changed[f] = true
			}
		}
	}
	return changed, nil
}

// finish puts lantern back as it was before the build: the saved files, then
// tracked files the build regenerated (see restoreRegenerated), and go.mod
// last, only if everything else was restored, so its edit marker stays while
// anything is left to recover. before is changedTracked from before the build.
func (l *lanternTree) finish(ctx context.Context, before map[string]bool) ([]string, error) {
	var rels []string
	for rel := range l.saved {
		if rel != "go.mod" {
			rels = append(rels, rel)
		}
	}
	err := l.restore(rels...)
	keep := maps.Clone(before)
	keep["go.mod"] = true
	regenerated, rerr := l.restoreRegenerated(ctx, keep)
	if err = errors.Join(err, rerr); err == nil {
		err = l.restore("go.mod")
	}
	l.keepBackup = err != nil
	return regenerated, err
}

// restoreRegenerated restores from HEAD the working copies of tracked files
// lantern's build changed, such as generated Dart, that were unchanged before
// it, leaving the index alone, and returns them.
func (l *lanternTree) restoreRegenerated(ctx context.Context, before map[string]bool) ([]string, error) {
	after, err := l.changedTracked(ctx)
	if err != nil {
		return nil, err
	}
	var files []string
	for f := range after {
		if !before[f] {
			files = append(files, f)
		}
	}
	if len(files) == 0 {
		return nil, nil
	}
	slices.Sort(files)
	_, err = git(ctx, l.dir, append([]string{"--literal-pathspecs", "restore", "--source=HEAD", "--worktree", "--"}, files...)...)
	return files, err
}

// mobilePackage is the Go package, relative to lantern, that lantern's
// Android library binds.
const mobilePackage = "lantern-core/mobile"

// goOverlay returns a GOFLAGS setting whose build overlay replaces lantern's
// mobile.go with a copy that, when the library loads, sets RADIANCE_LOG_LEVEL
// to level unless it is empty, and with execTrace starts execTraceCode's
// tracer. It leaves lantern's tree as it is. Radiance persists the level in
// the app's settings, where it outlasts the build.
//
// The overlay replaces a file rather than adding one: gobind lists the
// package through the overlay but parses its files from disk, and panics
// when the two file lists differ.
func (l *lanternTree) goOverlay(ctx context.Context, work, level string, execTrace bool) (string, error) {
	// go env includes a GOFLAGS saved with go env -w, which the overlay's
	// GOFLAGS would otherwise hide.
	cmd := exec.CommandContext(ctx, "go", "env", "GOFLAGS")
	cmd.Dir = l.dir
	cmd.Env = append(os.Environ(), buildGoEnv...)
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("go env GOFLAGS: %w", err)
	}
	goflags := strings.TrimSpace(string(out))
	for _, flag := range strings.Fields(goflags) {
		if strings.HasPrefix(strings.TrimLeft(flag, `-'"`), "overlay=") {
			return "", fmt.Errorf("GOFLAGS already sets %s, which androidbatt's overlay would replace; build with -log-level '' and without -exec-trace", flag)
		}
	}
	target := filepath.Join(l.dir, mobilePackage, "mobile.go")
	src, err := os.ReadFile(target)
	if err != nil {
		return "", fmt.Errorf("lantern's Go library is no longer in %s: %w", mobilePackage, err)
	}
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, target, src, parser.ImportsOnly)
	if err != nil {
		return "", err
	}
	at := f.Name.End()
	if len(f.Decls) > 0 {
		at = f.Decls[len(f.Decls)-1].End()
	}
	offset := fset.Position(at).Offset
	// An explicit semicolon can end the last import; the new imports go after it.
	var sc scanner.Scanner
	rest := token.NewFileSet()
	sc.Init(rest.AddFile("", -1, len(src)-offset), src[offset:], nil, 0)
	if pos, tok, lit := sc.Scan(); tok == token.SEMICOLON && lit == ";" {
		offset += rest.Position(pos).Offset + 1
	}
	var code bytes.Buffer
	code.Write(src[:offset])
	code.WriteString("\n\nimport androidbattos \"os\"\n")
	if execTrace {
		code.WriteString("import androidbatttrace \"runtime/trace\"\nimport androidbatttime \"time\"\n")
	}
	code.Write(src[offset:])
	if level != "" {
		fmt.Fprintf(&code, "\nfunc init() { androidbattos.Setenv(\"RADIANCE_LOG_LEVEL\", %q) }\n", level)
	}
	if execTrace {
		code.WriteString(execTraceCode)
	}
	copyPath := filepath.Join(work, "mobile.go")
	if err := os.WriteFile(copyPath, code.Bytes(), 0o644); err != nil {
		return "", err
	}
	overlay, err := json.Marshal(map[string]map[string]string{"Replace": {target: copyPath}})
	if err != nil {
		return "", err
	}
	path := filepath.Join(work, "overlay.json")
	if strings.ContainsAny(path, " \t\n") {
		return "", fmt.Errorf("the build directory %s has a space in its path, which GOFLAGS can't carry; set TMPDIR to another directory", work)
	}
	if err := os.WriteFile(path, overlay, 0o644); err != nil {
		return "", err
	}
	return "GOFLAGS=" + strings.TrimSpace(goflags+" -overlay="+path), nil
}

// Files in the app's external files directory, phoneTraceDir, that drive the
// tracer execTraceCode adds. The app traces while execTraceStart exists,
// writing execTraceOut, and when it stops writes execTraceDone, empty unless
// writing the trace failed. Deleting execTraceStart is the only stop signal,
// so any path that ends a run can stop the trace.
const (
	execTraceStart = "exectrace.start"
	execTraceOut   = "exectrace.out"
	execTraceDone  = "exectrace.done"
)

// execTracePoll is how often the tracer looks for execTraceStart; each look
// is a wakeup in the measurement.
const execTracePoll = 5 * time.Second

// execTraceCode runs Go's execution tracer while execTraceStart exists. It
// names the directory from the process name, which is the package's.
// runtime/trace drops write errors, so the writer keeps the first one for
// execTraceDone, which appears only with its full contents.
var execTraceCode = strings.NewReplacer(
	"POLL", strconv.FormatInt(int64(execTracePoll), 10),
	"START", strconv.Quote(execTraceStart),
	"OUT", strconv.Quote(execTraceOut),
	"DONE", strconv.Quote(execTraceDone),
).Replace(`
func init() { go androidbattExecTrace() }

type androidbattTraceFile struct {
	f   *androidbattos.File
	err error
}

func (w *androidbattTraceFile) Write(p []byte) (int, error) {
	n, err := w.f.Write(p)
	if err != nil && w.err == nil {
		w.err = err
	}
	return n, err
}

func androidbattTraceDone(dir string, err error) {
	var msg []byte
	if err != nil {
		msg = []byte(err.Error())
	}
	if androidbattos.WriteFile(dir+DONE+".tmp", msg, 0o644) == nil {
		androidbattos.Rename(dir+DONE+".tmp", dir+DONE)
	}
}

func androidbattExecTrace() {
	name, _ := androidbattos.ReadFile("/proc/self/cmdline")
	for i, c := range name {
		if c == 0 || c == ':' {
			name = name[:i]
			break
		}
	}
	dir := "/storage/emulated/0/Android/data/" + string(name) + "/files/"
	var out *androidbattTraceFile
	failed := false
	for range androidbatttime.Tick(POLL) {
		_, err := androidbattos.Stat(dir + START)
		armed := err == nil
		switch {
		case out == nil && armed && !failed:
			androidbattos.Remove(dir + DONE)
			f, err := androidbattos.Create(dir + OUT)
			if err != nil {
				failed = true
				continue
			}
			out = &androidbattTraceFile{f: f}
			if err := androidbatttrace.Start(out); err != nil {
				f.Close()
				androidbattTraceDone(dir, err)
				out, failed = nil, true
			}
		case out != nil && !armed:
			androidbatttrace.Stop()
			if err := out.f.Close(); err != nil && out.err == nil {
				out.err = err
			}
			androidbattTraceDone(dir, out.err)
			out = nil
		case !armed:
			failed = false
		}
	}
}
`)
