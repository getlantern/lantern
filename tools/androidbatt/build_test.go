package main

import (
	"archive/zip"
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

func TestIsSignatureFile(t *testing.T) {
	for name, want := range map[string]bool{
		"META-INF/CERT.SF":          true,
		"META-INF/CERT.RSA":         true,
		"META-INF/MANIFEST.MF":      true,
		"META-INF/services/foo.MF":  false,
		"META-INF/version-control":  false,
		"lib/arm64-v8a/libgojni.so": false,
	} {
		if got := isSignatureFile(name); got != want {
			t.Errorf("%s: got %v", name, got)
		}
	}
}

func TestVersionLess(t *testing.T) {
	vers := []string{"35.0.0", "35.0.1", "9.0.0", "34.0.0", "34.0.0-rc1"}
	slices.SortFunc(vers, func(a, b string) int {
		if versionLess(a, b) {
			return -1
		}
		if versionLess(b, a) {
			return 1
		}
		return 0
	})
	want := []string{"9.0.0", "34.0.0-rc1", "34.0.0", "35.0.0", "35.0.1"}
	if !slices.Equal(vers, want) {
		t.Errorf("got %v, want %v", vers, want)
	}
}

func TestReleaseAssetNames(t *testing.T) {
	if n := releaseAssetNames("v11.0.1-beta.4"); n[0] != "lantern-installer-beta.apk" {
		t.Errorf("beta: %v", n)
	}
	if n := releaseAssetNames("v11.0.0"); n[0] != "lantern-installer.apk" {
		t.Errorf("stable: %v", n)
	}
}

func TestSwapLibrary(t *testing.T) {
	dir := t.TempDir()
	base := filepath.Join(dir, "base.apk")
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	for name, body := range map[string]string{
		"AndroidManifest.xml":         "manifest",
		"META-INF/CERT.SF":            "sig",
		"META-INF/CERT.RSA":           "sig",
		apkLib:                        "old library",
		"lib/arm64-v8a/libother.so":   "other arm64 library",
		"lib/armeabi-v7a/libgojni.so": "old 32-bit library",
		"classes.dex":                 "dex",
	} {
		f, err := w.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Deflate})
		if err != nil {
			t.Fatal(err)
		}
		io.WriteString(f, body)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(base, buf.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(dir, "out.apk")
	if err := swapLibrary(base, []byte("new library"), out); err != nil {
		t.Fatal(err)
	}
	r, err := zip.OpenReader(out)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	got := map[string]string{}
	for _, f := range r.File {
		rc, err := f.Open()
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(rc)
		rc.Close()
		got[f.Name] = string(b)
		if f.Name == apkLib && f.Method != zip.Store {
			t.Errorf("%s is compressed", apkLib)
		}
	}
	want := map[string]string{"AndroidManifest.xml": "manifest", "classes.dex": "dex", apkLib: "new library", "lib/arm64-v8a/libother.so": "other arm64 library"}
	if len(got) != len(want) {
		t.Errorf("entries %v", got)
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
}

func gitRepo(t *testing.T) string {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"init", "-q"},
		{"-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init"},
	} {
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	return dir
}

func TestReadTree(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	info, diff, err := readTree(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	if info.Dirty || len(diff) != 0 || len(info.Commit) != 40 {
		t.Errorf("clean tree: %+v, diff %q", info, diff)
	}
	if err := os.WriteFile(filepath.Join(dir, "new.go"), []byte("package x\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	info, diff, err = readTree(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	if !info.Dirty || !slices.Equal(info.Untracked, []string{"new.go"}) || !strings.Contains(string(diff), "+++ b/new.go") || !strings.Contains(string(diff), "+package x") {
		t.Errorf("untracked file missing from diff: %+v\n%s", info, diff)
	}
}

func TestGoModReplaces(t *testing.T) {
	dir := t.TempDir()
	gomod := "module example.com/m\n\ngo 1.24\n\nreplace example.com/a => ../a\n\nreplace example.com/b v1.0.0 => example.com/c v1.2.0\n"
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte(gomod), 0o644); err != nil {
		t.Fatal(err)
	}
	got, err := goModReplaces(context.Background(), dir)
	if err != nil {
		t.Fatal(err)
	}
	want := []replaceRule{
		{Old: "example.com/a", New: filepath.Join(filepath.Dir(dir), "a")},
		{Old: "example.com/b@v1.0.0", New: "example.com/c@v1.2.0"},
	}
	if !slices.Equal(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

func TestLanternRestore(t *testing.T) {
	dir := t.TempDir()
	l := &lanternTree{dir: dir, backup: filepath.Join(t.TempDir(), "backup"), saved: map[string]bool{}}
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte("original"), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, rel := range []string{"go.mod", "libs/x.aar"} {
		if err := l.save(rel); err != nil {
			t.Fatal(err)
		}
	}
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte("edited"), 0o644)
	os.MkdirAll(filepath.Join(dir, "libs"), 0o755)
	os.WriteFile(filepath.Join(dir, "libs/x.aar"), []byte("built"), 0o644)
	if err := l.save("go.mod"); err != nil {
		t.Fatal(err)
	}
	if err := l.restore(); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "go.mod")); string(b) != "original" {
		t.Errorf("go.mod = %q", b)
	}
	if _, err := os.Stat(filepath.Join(dir, "libs/x.aar")); !os.IsNotExist(err) {
		t.Errorf("a file that didn't exist before was kept: %v", err)
	}
}

func TestLanternRestoreKeepsFailedBackup(t *testing.T) {
	dir := t.TempDir()
	l := &lanternTree{dir: dir, backup: filepath.Join(t.TempDir(), "backup"), saved: map[string]bool{}}
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte("original"), 0o644)
	if err := l.save("go.mod"); err != nil {
		t.Fatal(err)
	}
	os.Chmod(l.backup, 0)
	defer os.Chmod(l.backup, 0o755)
	if err := l.restore("go.mod"); err == nil {
		t.Skip("the backup stayed readable; running as root?")
	}
	if !l.saved["go.mod"] {
		t.Error("a file whose restore failed was dropped from the backup list")
	}
	os.Chmod(l.backup, 0o755)
	if err := l.restore(); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "go.mod")); string(b) != "original" {
		t.Errorf("go.mod = %q", b)
	}
}

func TestLockFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lock")
	f, err := lockFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if g, err := lockFile(path); err == nil {
		g.Close()
		t.Fatal("a second lock succeeded while the first was held")
	}
	f.Close()
	g, err := lockFile(path)
	if err != nil {
		t.Fatalf("lock after release: %v", err)
	}
	g.Close()
}

func TestOpenLanternRefusesUnrestoredEdit(t *testing.T) {
	dir := t.TempDir()
	gomod := "module github.com/getlantern/lantern\n\nrequire " + radianceModule + " v0.0.0\n\n" + editMarker + "/tmp/backup\n"
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte(gomod), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := git(context.Background(), dir, "init", "-q"); err != nil {
		t.Fatal(err)
	}
	_, err := openLantern(context.Background(), dir, t.TempDir())
	if err == nil || !strings.Contains(err.Error(), "interrupted") {
		t.Errorf("got %v", err)
	}
}

func TestRestoreRegenerated(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	write := func(name, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("gen.g.dart", "generated\n")
	write("mine.dart", "committed\n")
	for _, args := range [][]string{{"add", "."}, {"-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "files"}} {
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	write("mine.dart", "developer's edit\n")
	l := &lanternTree{dir: dir}
	before, err := l.changedTracked(ctx)
	if err != nil {
		t.Fatal(err)
	}
	write("gen.g.dart", "regenerated\n")
	write("mine.dart", "developer's edit, then the build's\n")
	restored, err := l.restoreRegenerated(ctx, before)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(restored, []string{"gen.g.dart"}) {
		t.Errorf("restored %v", restored)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "gen.g.dart")); string(b) != "generated\n" {
		t.Errorf("gen.g.dart = %q", b)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "mine.dart")); string(b) != "developer's edit, then the build's\n" {
		t.Errorf("a file changed before the build was touched: %q", b)
	}
}

func TestChangedTrackedSeesStagedAndUnusualNames(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	write := func(name, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	gitDo := func(args ...string) {
		t.Helper()
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	write("staged.g.dart", "committed\n")
	write("café.dart", "committed\n")
	gitDo("add", ".")
	gitDo("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "files")
	write("staged.g.dart", "staged edit\n")
	gitDo("add", "staged.g.dart")
	write("staged.g.dart", "committed\n")
	write("café.dart", "edited\n")

	l := &lanternTree{dir: dir}
	before, err := l.changedTracked(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !before["staged.g.dart"] || !before["café.dart"] {
		t.Fatalf("changed before the build: %v", before)
	}
	write("staged.g.dart", "regenerated\n")
	if _, err := l.restoreRegenerated(ctx, before); err != nil {
		t.Fatal(err)
	}
	staged, err := git(ctx, dir, "show", ":staged.g.dart")
	if err != nil || staged != "staged edit" {
		t.Errorf("staged copy = %q, %v", staged, err)
	}
}

func TestReadTreeDiffApplies(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	path := filepath.Join(dir, "f.txt")
	// The hunk's last context line is a lone space, which trimming would drop.
	os.WriteFile(path, []byte("a\nb\nc\nd\n\n"), 0o644)
	for _, args := range [][]string{{"add", "."}, {"-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "f"}} {
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	os.WriteFile(path, []byte("a\nb\nc\nD\n\n"), 0o644)
	_, diff, err := readTree(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := git(ctx, dir, "checkout", "--", "."); err != nil {
		t.Fatal(err)
	}
	patch := filepath.Join(t.TempDir(), "p.diff")
	os.WriteFile(patch, diff, 0o644)
	if _, err := git(ctx, dir, "apply", "--check", patch); err != nil {
		t.Errorf("recorded diff does not apply: %v\n%q", err, diff)
	}
}

func TestRemoveOutputs(t *testing.T) {
	out := filepath.Join(t.TempDir(), "x.apk")
	other := filepath.Join(filepath.Dir(out), "y.apk")
	for _, f := range append([]string{out, other}, out+".build.json", out+".build.log", out+".radiance.diff") {
		os.WriteFile(f, nil, 0o644)
	}
	if err := removeOutputs(out); err != nil {
		t.Fatal(err)
	}
	entries, _ := os.ReadDir(filepath.Dir(out))
	if len(entries) != 1 || entries[0].Name() != "y.apk" {
		t.Errorf("left %v", entries)
	}
}

func TestReadBuildRecord(t *testing.T) {
	apk := filepath.Join(t.TempDir(), "x.apk")
	if rec, err := readBuildRecord(apk, "aa"); rec != nil || err != nil {
		t.Errorf("no record: %v %v", rec, err)
	}
	if err := writeJSON(apk+".build.json", buildRecord{APKSHA256: "aa"}); err != nil {
		t.Fatal(err)
	}
	if rec, err := readBuildRecord(apk, "aa"); err != nil || rec == nil {
		t.Errorf("matching record: %v %v", rec, err)
	}
	if _, err := readBuildRecord(apk, "bb"); err == nil {
		t.Error("a record for another APK was accepted")
	}
}

func TestLanternRestoreKeepsSymlinkAndMode(t *testing.T) {
	dir := t.TempDir()
	l := &lanternTree{dir: dir, backup: filepath.Join(t.TempDir(), "backup"), saved: map[string]bool{}}
	os.MkdirAll(filepath.Join(dir, "libs"), 0o755)
	if err := os.Symlink("/elsewhere/x.aar", filepath.Join(dir, "libs/x.aar")); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(dir, "run.sh"), []byte("#!/bin/sh\n"), 0o755)
	for _, rel := range []string{"libs/x.aar", "run.sh"} {
		if err := l.save(rel); err != nil {
			t.Fatal(err)
		}
	}
	os.Remove(filepath.Join(dir, "libs/x.aar"))
	os.WriteFile(filepath.Join(dir, "libs/x.aar"), []byte("built"), 0o644)
	os.WriteFile(filepath.Join(dir, "run.sh"), []byte("regenerated\n"), 0o644)
	os.Chmod(filepath.Join(dir, "run.sh"), 0o644)
	if err := l.restore(); err != nil {
		t.Fatal(err)
	}
	if target, err := os.Readlink(filepath.Join(dir, "libs/x.aar")); err != nil || target != "/elsewhere/x.aar" {
		t.Errorf("symlink restored as %q, %v", target, err)
	}
	if fi, err := os.Stat(filepath.Join(dir, "run.sh")); err != nil || fi.Mode().Perm() != 0o755 {
		t.Errorf("run.sh mode %v, %v", fi.Mode(), err)
	}
}

func TestFinishKeepsMarkerUntilRestored(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte("module m\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "x.aar"), []byte("original"), 0o644)
	for _, args := range [][]string{{"add", "."}, {"-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "f"}} {
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	l := &lanternTree{dir: dir, backup: filepath.Join(t.TempDir(), "backup"), saved: map[string]bool{}}
	for _, rel := range []string{"go.mod", "x.aar"} {
		if err := l.save(rel); err != nil {
			t.Fatal(err)
		}
	}
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte("module m\n"+editMarker+l.backup+"\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "x.aar"), []byte("built"), 0o644)
	os.Remove(filepath.Join(l.backup, "x.aar"))
	if _, err := l.finish(ctx, map[string]bool{}); err == nil || !l.keepBackup {
		t.Fatalf("finish without the AAR's backup: err %v, keepBackup %v", err, l.keepBackup)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "go.mod")); !strings.Contains(string(b), editMarker) {
		t.Errorf("go.mod lost its marker while the AAR was unrestored: %q", b)
	}
	os.WriteFile(filepath.Join(l.backup, "x.aar"), []byte("original"), 0o644)
	if _, err := l.finish(ctx, map[string]bool{}); err != nil || l.keepBackup {
		t.Fatalf("finish: err %v, keepBackup %v", err, l.keepBackup)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "go.mod")); string(b) != "module m\n" {
		t.Errorf("go.mod = %q", b)
	}
}

func TestToolDirIsThisPackage(t *testing.T) {
	wd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(filepath.ToSlash(wd), "/"+toolDir) {
		t.Errorf("toolDir %q does not name this package's directory %s", toolDir, wd)
	}
}

func TestReadTreeExcludes(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	os.MkdirAll(filepath.Join(dir, "tool"), 0o755)
	os.WriteFile(filepath.Join(dir, "tool", "x.go"), []byte("package x\n"), 0o644)
	info, diff, err := readTree(ctx, dir, "tool")
	if err != nil {
		t.Fatal(err)
	}
	if info.Dirty || len(diff) != 0 || len(info.Untracked) != 0 || strings.HasSuffix(info.Describe, "-dirty") {
		t.Errorf("excluded change counted: %+v, %q", info, diff)
	}
	os.WriteFile(filepath.Join(dir, "other.go"), []byte("package x\n"), 0o644)
	if info, _, err = readTree(ctx, dir, "tool"); err != nil {
		t.Fatal(err)
	}
	if !info.Dirty || !slices.Equal(info.Untracked, []string{"other.go"}) || !strings.HasSuffix(info.Describe, "-dirty") {
		t.Errorf("got %+v", info)
	}
}

func TestPinnedRadiance(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	write := func(gomod string) {
		if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte(gomod), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	const head = "module github.com/getlantern/lantern\n\ngo 1.22\n\nrequire github.com/getlantern/radiance v0.0.0-20261207101943-d9f0bc91a378\n"
	write(head)
	info, diff, by, err := pinnedRadiance(ctx, dir)
	if err != nil || info.Describe != radianceModule+"@v0.0.0-20261207101943-d9f0bc91a378" || diff != nil || by != "lantern's go.mod require" {
		t.Errorf("require: %+v %q %v", info, by, err)
	}
	write(head + "\nreplace github.com/getlantern/radiance => github.com/fork/radiance v1.2.3\n")
	if info, _, by, err = pinnedRadiance(ctx, dir); err != nil || info.Describe != "github.com/fork/radiance@v1.2.3" || by != "lantern's go.mod replace" {
		t.Errorf("module replace: %+v %q %v", info, by, err)
	}
	rad := gitRepo(t)
	write(head + "\nreplace github.com/getlantern/radiance => " + rad + "\n")
	if info, _, by, err = pinnedRadiance(ctx, dir); err != nil || info.Dir != rad || info.Commit == "" || !strings.Contains(by, rad) {
		t.Errorf("local replace: %+v %q %v", info, by, err)
	}
}

func TestRedactor(t *testing.T) {
	t.Setenv("SOAR_ZONE", "zone.example")
	var out bytes.Buffer
	r := newRedactor(&out, []string{"SOAR_ZONE", "UNSET_VAR"})
	for _, p := range []string{"ldflags=-X soar.Zone=zone.ex", "ample -X b\nnext zone.example", " tail"} {
		r.Write([]byte(p))
	}
	if err := r.Flush(); err != nil {
		t.Fatal(err)
	}
	if want := "ldflags=-X soar.Zone=[SOAR_ZONE] -X b\nnext [SOAR_ZONE] tail"; out.String() != want {
		t.Errorf("got %q, want %q", out.String(), want)
	}
}

func TestPinnedRadiancePrecedence(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	rad := gitRepo(t)
	const v = "v0.0.0-20261207101943-d9f0bc91a378"
	gomod := "module github.com/getlantern/lantern\n\ngo 1.22\n\nrequire github.com/getlantern/radiance " + v + "\n\n" +
		"replace github.com/getlantern/radiance => github.com/fork/radiance v1.2.3\n\n" +
		"replace github.com/getlantern/radiance " + v + " => " + rad + "\n"
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte(gomod), 0o644)
	info, _, by, err := pinnedRadiance(ctx, dir)
	if err != nil || info.Dir != rad || !strings.Contains(by, rad) {
		t.Errorf("versioned replace should win: %+v %q %v", info, by, err)
	}
	plain := t.TempDir()
	gomod = "module github.com/getlantern/lantern\n\ngo 1.22\n\nrequire github.com/getlantern/radiance " + v + "\n\nreplace github.com/getlantern/radiance => " + plain + "\n"
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte(gomod), 0o644)
	info, _, by, err = pinnedRadiance(ctx, dir)
	if err != nil || info.Dir != plain || info.Commit != "" || !strings.Contains(by, "not the root of a git checkout") {
		t.Errorf("non-git replace: %+v %q %v", info, by, err)
	}
}

func TestCheckOutputsIgnored(t *testing.T) {
	ctx := context.Background()
	dir := gitRepo(t)
	os.WriteFile(filepath.Join(dir, ".gitignore"), []byte("bin/\n*.apk\n"), 0o644)
	l := &lanternTree{dir: dir}
	if err := l.checkOutputsIgnored(ctx, filepath.Join(dir, "bin", "x.apk")); err != nil {
		t.Errorf("bin/: %v", err)
	}
	if err := l.checkOutputsIgnored(ctx, filepath.Join(t.TempDir(), "x.apk")); err != nil {
		t.Errorf("outside: %v", err)
	}
	// x.apk is ignored but its sidecars are not.
	if err := l.checkOutputsIgnored(ctx, filepath.Join(dir, "x.apk")); err == nil {
		t.Error("root output with unignored sidecars accepted")
	}
}

func TestOpenLanternRefusesSymlinkedGoMod(t *testing.T) {
	dir := gitRepo(t)
	target := filepath.Join(t.TempDir(), "go.mod")
	os.WriteFile(target, []byte("module m\n"), 0o644)
	for _, f := range []string{"go.sum", "go.mod"} {
		if err := os.Symlink(target, filepath.Join(dir, f)); err != nil {
			t.Skip(err)
		}
		if _, err := openLantern(context.Background(), dir, t.TempDir()); err == nil || !strings.Contains(err.Error(), f+" is a symlink") {
			t.Errorf("%s: got %v", f, err)
		}
		os.Remove(filepath.Join(dir, f))
	}
}

func TestPointAtRadianceDropsVersionedReplace(t *testing.T) {
	ctx := context.Background()
	mod := func(dir, body string) {
		if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	old, rad, lan := t.TempDir(), t.TempDir(), t.TempDir()
	mod(old, "module github.com/getlantern/radiance\n\ngo 1.22\n")
	mod(rad, "module github.com/getlantern/radiance\n\ngo 1.22\n")
	mod(lan, "module github.com/getlantern/lantern\n\ngo 1.22\n\nrequire github.com/getlantern/radiance v1.0.0\n\nreplace github.com/getlantern/radiance v1.0.0 => "+old+"\n")
	l := &lanternTree{dir: lan}
	if _, _, err := l.pointAtRadiance(ctx, rad, io.Discard); err != nil {
		t.Fatal(err)
	}
	got, err := goModReplaces(ctx, lan)
	if err != nil {
		t.Fatal(err)
	}
	if want := []replaceRule{{Old: radianceModule, New: rad}}; !slices.Equal(got, want) {
		t.Errorf("replaces %v, want %v", got, want)
	}
}

func TestCloseKeepsBackupOnlyAfterFailedFinish(t *testing.T) {
	for _, keep := range []bool{false, true} {
		dir := t.TempDir()
		lock, err := lockFile(filepath.Join(dir, "lock"))
		if err != nil {
			t.Fatal(err)
		}
		backup := filepath.Join(dir, "backup")
		os.Mkdir(backup, 0o755)
		l := &lanternTree{backup: backup, lock: lock, keepBackup: keep}
		l.close()
		if _, err := os.Stat(backup); (err == nil) != keep {
			t.Errorf("keepBackup=%v: backup exists=%v", keep, err == nil)
		}
	}
}

func TestCheckOutputsIgnoredLiteralColon(t *testing.T) {
	dir := gitRepo(t)
	os.WriteFile(filepath.Join(dir, ".gitignore"), []byte("bin/\n"), 0o644)
	os.Mkdir(filepath.Join(dir, ":bin"), 0o755)
	l := &lanternTree{dir: dir}
	if err := l.checkOutputsIgnored(context.Background(), filepath.Join(dir, ":bin", "x.apk")); err == nil {
		t.Error(":bin/ output accepted as ignored")
	}
}

func TestCheckBaseNotOutput(t *testing.T) {
	dir := t.TempDir()
	out := filepath.Join(dir, "app.apk")
	os.WriteFile(out, []byte("apk"), 0o644)
	os.WriteFile(out+".build.log", []byte("log"), 0o644)
	alias := filepath.Join(t.TempDir(), "alias")
	if err := os.Symlink(dir, alias); err != nil {
		t.Skip(err)
	}
	for _, base := range []string{filepath.Join(alias, "app.apk"), out + ".build.log"} {
		if err := checkBaseNotOutput(base, out); err == nil {
			t.Errorf("%s accepted", base)
		}
	}
	other := filepath.Join(dir, "base.apk")
	os.WriteFile(other, []byte("base"), 0o644)
	if err := checkBaseNotOutput(other, out); err != nil {
		t.Error(err)
	}
}

func TestPinnedRadianceNestedNonGit(t *testing.T) {
	lan := gitRepo(t)
	os.MkdirAll(filepath.Join(lan, "bin", "radiance"), 0o755)
	gomod := "module github.com/getlantern/lantern\n\ngo 1.22\n\nrequire github.com/getlantern/radiance v1.0.0\n\nreplace github.com/getlantern/radiance => ./bin/radiance\n"
	os.WriteFile(filepath.Join(lan, "go.mod"), []byte(gomod), 0o644)
	info, _, by, err := pinnedRadiance(context.Background(), lan)
	if err != nil || info.Commit != "" || !strings.Contains(by, "not the root of a git checkout") {
		t.Errorf("got %+v %q %v", info, by, err)
	}
}

type failWriter struct{ n int }

func (f *failWriter) Write(p []byte) (int, error) {
	f.n += len(p)
	return len(p), errors.New("disk full")
}

func TestRedactorDropsFailedLines(t *testing.T) {
	w := &failWriter{}
	r := newRedactor(w, nil)
	if _, err := r.Write([]byte("line\npartial")); err == nil {
		t.Fatal("write error lost")
	}
	r.Flush()
	if w.n != len("line\npartial") {
		t.Errorf("wrote %d bytes, want each byte once", w.n)
	}
}

func TestMakeCmdEnv(t *testing.T) {
	t.Setenv("GNUMAKEFLAGS", "GOWORK=/x/go.work")
	t.Setenv("MAKEFLAGS", "out=x")
	l := &lanternTree{dir: t.TempDir(), makefile: "m.mk"}
	env := l.makeCmd(context.Background(), "x").Env
	for _, kv := range env {
		if strings.HasPrefix(kv, "GNUMAKEFLAGS=") || strings.HasPrefix(kv, "MAKEFLAGS=") {
			t.Errorf("%s passed to make", kv)
		}
	}
	if !slices.Contains(env, "GOWORK=off") {
		t.Error("GOWORK=off missing")
	}
}

func TestMakeCmdAndroidEnv(t *testing.T) {
	t.Setenv("ANDROID_HOME", "/other")
	l := &lanternTree{dir: t.TempDir(), makefile: "m.mk", makeEnv: []string{"ANDROID_HOME=/sdk"}}
	var last string
	for _, kv := range l.makeCmd(context.Background(), "x").Env {
		if v, ok := strings.CutPrefix(kv, "ANDROID_HOME="); ok {
			last = v
		}
	}
	// exec uses the last value of a repeated variable.
	if last != "/sdk" {
		t.Errorf("make gets ANDROID_HOME=%s, want /sdk", last)
	}
}

func TestCheckAssets(t *testing.T) {
	dir := t.TempDir()
	l := &lanternTree{dir: dir}
	write := func(name, data string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("pubspec.yaml", "flutter:\n  assets:\n    - assets/\n    # - app.env\n")
	if err := l.checkAssets(); err != nil {
		t.Errorf("pubspec without app.env: %v", err)
	}
	for _, entry := range []string{"- app.env", `- "app.env" # keys`} {
		write("pubspec.yaml", "flutter:\n  assets:\n    - assets/\n    "+entry+"\n")
		if err := l.checkAssets(); err == nil || !strings.Contains(err.Error(), "app.env") {
			t.Errorf("%s: missing app.env reported as %v", entry, err)
		}
	}
	write("app.env", "")
	if err := l.checkAssets(); err != nil {
		t.Errorf("app.env present: %v", err)
	}
}

func TestDefaultSDK(t *testing.T) {
	if got, want := defaultSDK("/h", "darwin"), filepath.Join("/h", "Library", "Android", "sdk"); got != want {
		t.Errorf("darwin: %s, want %s", got, want)
	}
	if got, want := defaultSDK("/h", "linux"), filepath.Join("/h", "Android", "Sdk"); got != want {
		t.Errorf("linux: %s, want %s", got, want)
	}
}

func TestAndroidSDK(t *testing.T) {
	home := t.TempDir()
	def := defaultSDK(home, runtime.GOOS)
	root := t.TempDir()
	android := t.TempDir()
	t.Setenv("HOME", home)
	for _, tc := range []struct {
		name, home, root string
		mkDefault        bool
		want             string // "" means an error
	}{
		{name: "none", want: ""},
		{name: "default", mkDefault: true, want: def},
		{name: "sdk root", root: root, mkDefault: true, want: root},
		{name: "android home first", home: android, root: root, want: android},
		{name: "missing android home", home: filepath.Join(home, "nope"), root: root, want: ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("ANDROID_HOME", tc.home)
			t.Setenv("ANDROID_SDK_ROOT", tc.root)
			os.RemoveAll(def)
			if tc.mkDefault {
				os.MkdirAll(def, 0o755)
			}
			got, err := androidSDK()
			if tc.want == "" {
				if err == nil {
					t.Errorf("got %s, want an error", got)
				}
				return
			}
			if err != nil || got != tc.want {
				t.Errorf("got %q, %v; want %s", got, err, tc.want)
			}
		})
	}
}

func TestAndroidNDK(t *testing.T) {
	t.Setenv("ANDROID_NDK_HOME", "")
	sdk := t.TempDir()
	if ndk, err := androidNDK(sdk); err == nil {
		t.Errorf("no NDK: got %s", ndk)
	}
	bundle := filepath.Join(sdk, "ndk-bundle")
	os.MkdirAll(bundle, 0o755)
	// A directory without source.properties is not an installed NDK.
	os.MkdirAll(filepath.Join(sdk, "ndk", ".temp"), 0o755)
	if ndk, err := androidNDK(sdk); err != nil || ndk != bundle {
		t.Errorf("ndk-bundle only: got %q, %v", ndk, err)
	}
	for _, v := range []string{"9.0.1", "28.2.13676358", "27.1.12297006"} {
		os.MkdirAll(filepath.Join(sdk, "ndk", v), 0o755)
		os.WriteFile(filepath.Join(sdk, "ndk", v, "source.properties"), []byte("Pkg.Revision = "+v+"\n"), 0o644)
	}
	if ndk, err := androidNDK(sdk); err != nil || ndk != filepath.Join(sdk, "ndk", "28.2.13676358") {
		t.Errorf("side by side: got %q, %v", ndk, err)
	}
	set := t.TempDir()
	t.Setenv("ANDROID_NDK_HOME", set)
	if ndk, err := androidNDK(sdk); err != nil || ndk != set {
		t.Errorf("ANDROID_NDK_HOME: got %q, %v", ndk, err)
	}
	t.Setenv("ANDROID_NDK_HOME", filepath.Join(set, "nope"))
	if ndk, err := androidNDK(sdk); err == nil {
		t.Errorf("missing ANDROID_NDK_HOME: got %s", ndk)
	}
}

func TestCommandLineIgnoresWorkspace(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "go.mod"), []byte("module m\n\ngo 1.22\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "go.work"), []byte("go 9.99\n\nuse .\n"), 0o644)
	// Under a workspace, go would try to switch to go9.99 and, offline, fail.
	t.Setenv("GOTOOLCHAIN", "auto")
	t.Setenv("GOPROXY", "off")
	t.Setenv("GOWORK", "")
	if got := commandLine(context.Background(), dir, "go", "version"); strings.HasPrefix(got, "error:") {
		t.Errorf("go version used the workspace: %s", got)
	}
}
