package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// buildRecord describes how an APK was built; build writes it to
// <apk>.build.json.
type buildRecord struct {
	Mode    string    `json:"mode"`
	BuiltAt time.Time `json:"built_at"`
	// RadianceRef is the -ref that was built, empty for the checkout as is.
	RadianceRef      string        `json:"radiance_ref,omitempty"`
	Radiance         treeInfo      `json:"radiance"`
	RadianceChosenBy string        `json:"radiance_chosen_by"`
	Lantern          treeInfo      `json:"lantern"`
	LanternChosenBy  string        `json:"lantern_chosen_by"`
	Replaces         []replaceRule `json:"go_mod_replaces"`
	// OverriddenReplaces are lantern's own replaces that radiance's replaced.
	OverriddenReplaces []replaceRule `json:"overridden_lantern_replaces,omitempty"`
	GoModFile          string        `json:"go_mod_file"`
	Base               *baseAPK      `json:"base_apk,omitempty"`
	APKSHA256          string        `json:"apk_sha256"`
	SignerSHA256       string        `json:"signer_sha256"`
	VersionName        string        `json:"version_name,omitempty"`
	// LogLevel is the level the Go library sets on load, empty when the
	// build leaves the app's own level.
	LogLevel string `json:"log_level,omitempty"`
	// ExecTrace is set when the app runs Go's execution tracer for run.
	ExecTrace bool              `json:"exec_trace,omitempty"`
	Toolchain map[string]string `json:"toolchain"`
	Warnings  []string          `json:"warnings,omitempty"`
}

func cmdBuild(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("build", flag.ExitOnError)
	bf := addBuildFlags(fs, "")
	fs.Parse(args)
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected arguments: %s", strings.Join(fs.Args(), " "))
	}
	o, err := bf.options(ctx)
	if err != nil {
		return err
	}
	p := newProgress(os.Stderr, buildStages(o.swap))
	err = build(ctx, o, p)
	p.finish(err == nil)
	return err
}

// cmdMeasure builds, installs and runs in one process, so one Total bar
// covers it all.
func cmdMeasure(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("measure", flag.ExitOnError)
	bf := addBuildFlags(fs, "bin/androidbatt.apk")
	rf := addRunFlags(fs)
	fs.Parse(args)
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected arguments: %s", strings.Join(fs.Args(), " "))
	}
	o, err := bf.options(ctx)
	if err != nil {
		return err
	}
	r, err := rf.runner()
	if err != nil {
		return err
	}
	r.p = newProgress(os.Stderr, append(buildStages(o.swap), r.stages()...))
	defer r.p.finish(false)
	if err := build(ctx, o, r.p); err != nil {
		return err
	}
	return r.run(ctx, *rf.serial, o.out, *rf.out, *rf.label)
}

type buildFlags struct {
	radiance, ref, baseAPK, out, logLevel *string
	swap, execTrace                       *bool
}

func addBuildFlags(fs *flag.FlagSet, defaultOut string) *buildFlags {
	usage := "output APK path"
	if defaultOut == "" {
		usage += " (required)"
	}
	return &buildFlags{
		radiance:  fs.String("radiance", "", "radiance checkout to build into lantern, uncommitted changes included; empty builds the radiance lantern's go.mod names"),
		ref:       fs.String("ref", "", "build this branch, tag or commit of -radiance's repository instead of the checkout as is"),
		swap:      fs.Bool("swap", false, "swap the Go library into the public release APK of lantern's tag instead of building the app"),
		baseAPK:   fs.String("base-apk", "", "swap the Go library into this APK instead of building the app (implies -swap)"),
		out:       fs.String("o", defaultOut, usage),
		execTrace: fs.Bool("exec-trace", false, "make the app run Go's execution tracer through run's measurement window"),
		logLevel:  fs.String("log-level", "debug", "radiance log level the app switches to when it starts: trace, debug, info, warn or error; empty leaves the app's level"),
	}
}

func (f *buildFlags) options(ctx context.Context) (buildOptions, error) {
	switch {
	case *f.out == "":
		return buildOptions{}, errors.New("-o is required")
	case *f.ref != "" && *f.radiance == "":
		return buildOptions{}, errors.New("-ref needs -radiance")
	case !slices.Contains([]string{"", "trace", "debug", "info", "warn", "error"}, *f.logLevel):
		return buildOptions{}, fmt.Errorf("-log-level %q is not trace, debug, info, warn or error", *f.logLevel)
	}
	lantern, err := git(ctx, ".", "rev-parse", "--show-toplevel")
	if err != nil {
		return buildOptions{}, fmt.Errorf("androidbatt builds from a lantern checkout: %w", err)
	}
	return buildOptions{
		radiance: *f.radiance, ref: *f.ref, lantern: lantern,
		swap: *f.swap || *f.baseAPK != "", baseAPK: *f.baseAPK, out: *f.out, logLevel: *f.logLevel, execTrace: *f.execTrace,
	}, nil
}

type buildOptions struct {
	// radiance is empty to build the radiance lantern's go.mod names.
	radiance, ref, lantern string
	swap                   bool
	baseAPK                string
	out                    string
	// logLevel is empty to leave the app's log level.
	logLevel  string
	execTrace bool
}

func build(ctx context.Context, o buildOptions, p *progress) (err error) {
	p.begin(stagePrepare)
	sdk, err := androidSDK()
	if err != nil {
		return err
	}
	ndk, err := androidNDK(sdk)
	if err != nil {
		return err
	}
	out, err := filepath.Abs(o.out)
	if err != nil {
		return err
	}
	work, err := os.MkdirTemp("", "androidbatt-build")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	rec := buildRecord{Mode: "full", BuiltAt: time.Now().UTC(), RadianceRef: o.ref, LogLevel: o.logLevel, ExecTrace: o.execTrace, Toolchain: map[string]string{}}
	if o.swap {
		rec.Mode = "swap"
	}
	// src is the radiance tree lantern's go.mod is pointed at, empty to build
	// the radiance it names.
	var src string
	var radDiff, lanDiff []byte
	if o.radiance != "" {
		repo, err := filepath.Abs(o.radiance)
		if err != nil {
			return err
		}
		src = repo
		rec.RadianceChosenBy = "-radiance " + repo
		if o.ref != "" {
			wt := filepath.Join(work, "radiance")
			if _, err := git(ctx, repo, "worktree", "add", "--detach", wt, o.ref); err != nil {
				return err
			}
			defer git(context.WithoutCancel(ctx), repo, "worktree", "remove", "--force", wt)
			src = wt
			rec.RadianceChosenBy += " -ref " + o.ref
		}
		if rec.Radiance, radDiff, err = readTree(ctx, src); err != nil {
			return err
		}
		rec.Radiance.Dir = repo
	}
	lan, err := openLantern(ctx, o.lantern, work)
	if err != nil {
		return err
	}
	defer lan.close()
	lan.makeEnv = []string{"ANDROID_HOME=" + sdk, "ANDROID_SDK_ROOT=" + sdk, "ANDROID_NDK_HOME=" + ndk}
	if o.logLevel != "" || o.execTrace {
		goflags, err := lan.goOverlay(ctx, work, o.logLevel, o.execTrace)
		if err != nil {
			return err
		}
		lan.makeEnv = append(lan.makeEnv, goflags)
	}
	if !o.swap {
		if err := lan.checkAssets(); err != nil {
			return err
		}
	}
	if o.baseAPK != "" {
		if err := checkBaseNotOutput(o.baseAPK, out); err != nil {
			return err
		}
	}
	if err := lan.checkOutputsIgnored(ctx, out); err != nil {
		return err
	}
	if err := removeOutputs(out); err != nil {
		return err
	}
	logFile, err := os.Create(out + ".build.log")
	if err != nil {
		return err
	}
	defer logFile.Close()
	defer func() {
		if err != nil {
			err = fmt.Errorf("%w; the build log is %s", err, logFile.Name())
		}
	}()
	// On a terminal the build's output goes to the log alone, so it doesn't
	// scroll the stages away; notes go to both.
	logTo := io.Writer(logFile)
	if !p.tty {
		logTo = io.MultiWriter(os.Stderr, logFile)
	}
	logRedactor := newRedactor(logTo, secretEnv)
	defer logRedactor.Flush()
	log := io.Writer(logRedactor)
	note := func(format string, args ...any) {
		fmt.Fprintf(log, format+"\n", args...)
		if p.tty {
			p.printf(format, args...)
		}
	}
	if p.tty {
		p.printf("build log: %s", logFile.Name())
	}
	if rec.Lantern, lanDiff, err = readTree(ctx, lan.dir, toolDir); err != nil {
		return err
	}
	rec.LanternChosenBy = "the checkout androidbatt build ran in, " + lan.dir
	if w := lan.ignoredWorkspace(ctx); w != "" {
		rec.Warnings = append(rec.Warnings, "built with GOWORK=off, ignoring "+w)
	}
	if src == "" {
		if rec.Radiance, radDiff, rec.RadianceChosenBy, err = pinnedRadiance(ctx, lan.dir); err != nil {
			return err
		}
	}
	if err := writeDiff(out+".radiance.diff", radDiff, &rec.Radiance); err != nil {
		return err
	}
	if err := writeDiff(out+".lantern.diff", lanDiff, &rec.Lantern); err != nil {
		return err
	}

	if o.swap {
		base := &baseAPK{Source: "file", Path: o.baseAPK}
		if o.baseAPK == "" {
			tag, err := git(ctx, lan.dir, "describe", "--exact-match", "--tags", "HEAD")
			if err != nil {
				return fmt.Errorf("-swap without -base-apk needs lantern checked out at a release tag: %w", err)
			}
			cache, err := os.UserCacheDir()
			if err != nil {
				return err
			}
			if base.Path, err = fetchReleaseAPK(ctx, tag, filepath.Join(cache, "androidbatt", "apks"), p); err != nil {
				return err
			}
			base.Source = "release " + tag
		}
		if base.SHA256, err = fileSHA256(base.Path); err != nil {
			return err
		}
		base.VersionName = apkVersionName(ctx, base.Path)
		rec.Base = base
		if tag, err := git(ctx, lan.dir, "describe", "--exact-match", "--tags", "HEAD"); err == nil && base.VersionName != "" && "v"+base.VersionName != tag {
			rec.Warnings = append(rec.Warnings, fmt.Sprintf("base APK is version %s but lantern is checked out at %s", base.VersionName, tag))
		}
		if rec.Lantern.Dirty {
			rec.Warnings = append(rec.Warnings, "lantern has uncommitted changes; in swap mode only its Go changes are in the APK")
		}
	}

	changedBefore, err := lan.changedTracked(ctx)
	if err != nil {
		return err
	}
	// The build may regenerate files the developer has edited. Everything is
	// backed up before go.mod gets the edit marker, so after a kill the backup
	// is complete.
	for f := range changedBefore {
		if err := lan.save(f); err != nil {
			return err
		}
	}
	if err := lan.save(lan.vars["ANDROID_LIB_PATH"]); err != nil {
		return err
	}
	defer func() {
		regenerated, rerr := lan.finish(context.WithoutCancel(ctx), changedBefore)
		if len(regenerated) > 0 {
			note("restored files lantern's build changed: %s", strings.Join(regenerated, ", "))
		}
		if rerr != nil {
			err = errors.Join(err, fmt.Errorf("restoring lantern files from %s: %w", lan.backup, rerr))
		}
	}()
	for _, t := range []treeInfo{rec.Radiance, rec.Lantern} {
		if len(t.Untracked) > 0 {
			note("the %s diff includes untracked files in full: %s", t.Dir, strings.Join(t.Untracked, ", "))
		}
	}
	fmt.Fprintf(log, "building radiance %s (%s) into lantern %s (%s mode); lantern files it changes are backed up in %s\n", rec.Radiance.Describe, rec.RadianceChosenBy, rec.Lantern.Describe, rec.Mode, lan.backup)
	p.printf(":: androidbatt: radiance %s into lantern %s (%s)", rec.Radiance.Describe, rec.Lantern.Describe, rec.Mode)
	if p.tty {
		p.printf("lantern files the build changes are backed up in %s", lan.backup)
	}
	if err := lan.markEdit(); err != nil {
		return err
	}
	if src != "" {
		if rec.Replaces, rec.OverriddenReplaces, err = lan.pointAtRadiance(ctx, src, log); err != nil {
			return err
		}
	}
	for _, r := range rec.OverriddenReplaces {
		rec.Warnings = append(rec.Warnings, fmt.Sprintf("radiance's replace for %s overrode lantern's (%s)", r.Old, r.New))
	}
	rec.GoModFile = filepath.Base(out) + ".go.mod"
	if err := copyGoModWithoutMarker(filepath.Join(lan.dir, "go.mod"), out+".go.mod"); err != nil {
		return err
	}
	aarRel := lan.vars["ANDROID_LIB_PATH"]
	p.begin(stageGoLibrary)
	if err := lan.make(ctx, log, "build-android"); err != nil {
		return err
	}
	aar := filepath.Join(lan.dir, aarRel)

	if o.swap {
		p.begin(stageSwap)
		if err := swapAPK(ctx, aar, rec.Base.Path, out, work); err != nil {
			return err
		}
	} else {
		p.begin(stageFlutterDeps)
		if err := lan.make(ctx, log, "pubget", "gen"); err != nil {
			return err
		}
		built := filepath.Join(work, "app-arm64.apk")
		p.begin(stageFlutterAPK)
		if err := lan.make(ctx, log, "ANDROIDBATT_APK="+built, "androidbatt-apk"); err != nil {
			return err
		}
		if _, err := os.Stat(built); err != nil {
			return fmt.Errorf("lantern's android_apk_for_abi produced no APK; this lantern ref may predate it: %w", err)
		}
		if err := copyFile(built, out); err != nil {
			return err
		}
		rec.Toolchain["flutter"] = commandLine(ctx, lan.dir, "flutter", "--version")
	}
	rec.Toolchain["go"] = commandLine(ctx, lan.dir, "go", "version")
	rec.Toolchain["gotoolchain"] = lan.vars["GO_VERSION"]
	rec.Toolchain["gomobile"] = commandLine(ctx, lan.dir, "gomobile", "version")
	rec.Toolchain["sdk"] = sdk
	rec.Toolchain["ndk"] = ndk
	if rec.APKSHA256, err = fileSHA256(out); err != nil {
		return err
	}
	if rec.SignerSHA256, err = apkSigner(ctx, out); err != nil {
		return err
	}
	rec.VersionName = apkVersionName(ctx, out)
	for _, w := range rec.Warnings {
		note("warning: %s", w)
	}
	note("built %s (sha256 %s)", out, rec.APKSHA256)
	return writeJSON(out+".build.json", rec)
}

// copyGoModWithoutMarker copies go.mod so it can be used to reproduce the
// build without being refused as an interrupted one.
func copyGoModWithoutMarker(src, dst string) error {
	b, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	var kept []string
	for _, line := range strings.SplitAfter(string(b), "\n") {
		if !strings.HasPrefix(line, editMarker) {
			kept = append(kept, line)
		}
	}
	return os.WriteFile(dst, []byte(strings.Join(kept, "")), 0o644)
}

// removeOutputs deletes out and its sidecars, so a failed build leaves no
// earlier APK beside this build's files.
func removeOutputs(out string) error {
	for _, f := range append([]string{""}, buildSidecars...) {
		if err := os.Remove(out + f); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	return nil
}

// checkBaseNotOutput refuses a base APK that is out or one of its sidecars,
// which the build deletes before reading the base.
func checkBaseNotOutput(base, out string) error {
	bi, err := os.Stat(base)
	if err != nil {
		return err
	}
	for _, suffix := range append([]string{""}, buildSidecars...) {
		if oi, err := os.Stat(out + suffix); err == nil && os.SameFile(bi, oi) {
			return fmt.Errorf("-base-apk %s is the build's output %s", base, out+suffix)
		}
	}
	return nil
}

// secretEnv names environment variables whose values lantern's Makefile can
// echo into the commands it runs; the build log shows their names instead.
var secretEnv = []string{"SOAR_ZONE"}

// buildSidecars are the files build writes next to OUT, by suffix.
var buildSidecars = []string{".build.json", ".radiance.diff", ".lantern.diff", ".go.mod", ".build.log"}

func writeDiff(path string, diff []byte, t *treeInfo) error {
	if len(diff) == 0 {
		os.Remove(path)
		return nil
	}
	t.DiffFile = filepath.Base(path)
	return os.WriteFile(path, diff, 0o644)
}

// commandLine returns the first line of a tool's output when run in dir, or
// the error.
func commandLine(ctx context.Context, dir, name string, args ...string) string {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), buildGoEnv...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "error: " + err.Error()
	}
	line, _, _ := strings.Cut(strings.TrimSpace(string(out)), "\n")
	return line
}

func copyFile(src, dst string) error {
	b, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	return os.WriteFile(dst, b, 0o644)
}

func writeJSON(path string, v any) error {
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(b, '\n'), 0o644)
}
