package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"
)

// androidSDK returns the Android SDK directory: ANDROID_HOME, then
// ANDROID_SDK_ROOT, then the platform's default location.
func androidSDK() (string, error) {
	for _, env := range []string{"ANDROID_HOME", "ANDROID_SDK_ROOT"} {
		if dir := os.Getenv(env); dir != "" {
			if !isDir(dir) {
				return "", fmt.Errorf("%s is %s, which is not a directory", env, dir)
			}
			return dir, nil
		}
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	dir := defaultSDK(home, runtime.GOOS)
	if !isDir(dir) {
		return "", fmt.Errorf("no Android SDK: ANDROID_HOME and ANDROID_SDK_ROOT are unset and %s does not exist", dir)
	}
	return dir, nil
}

// defaultSDK returns where Android Studio installs the SDK, which is also
// where gomobile looks when ANDROID_HOME is unset.
func defaultSDK(home, goos string) string {
	if goos == "darwin" {
		return filepath.Join(home, "Library", "Android", "sdk")
	}
	return filepath.Join(home, "Android", "Sdk")
}

// androidNDK returns ANDROID_NDK_HOME, else the newest NDK under sdk/ndk,
// else sdk/ndk-bundle. That is gomobile's default, except that gomobile
// skips an NDK that can't build for lantern's API level or arm64, and a
// build given that NDK fails.
func androidNDK(sdk string) (string, error) {
	if dir := os.Getenv("ANDROID_NDK_HOME"); dir != "" {
		if !isDir(dir) {
			return "", fmt.Errorf("ANDROID_NDK_HOME is %s, which is not a directory", dir)
		}
		return dir, nil
	}
	if v, err := newestSubdir(filepath.Join(sdk, "ndk")); err == nil {
		return filepath.Join(sdk, "ndk", v), nil
	}
	if dir := filepath.Join(sdk, "ndk-bundle"); isDir(dir) {
		return dir, nil
	}
	return "", fmt.Errorf("no NDK in %s; install one with sdkmanager or set ANDROID_NDK_HOME", sdk)
}

// sdkTool returns the path of an Android SDK tool. For build-tools it picks
// the newest installed version.
func sdkTool(sub, name string) (string, error) {
	sdk, err := androidSDK()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(sdk, sub)
	if sub == "build-tools" {
		v, err := newestSubdir(dir)
		if err != nil {
			return "", fmt.Errorf("no build-tools in %s: %w", sdk, err)
		}
		dir = filepath.Join(dir, v)
	}
	p := filepath.Join(dir, name)
	if _, err := os.Stat(p); err != nil {
		return "", fmt.Errorf("%s not found in the Android SDK: %w", name, err)
	}
	return p, nil
}

// newestSubdir returns the name of dir's subdirectory with the highest
// version, counting only installed SDK packages (those with a
// source.properties).
func newestSubdir(dir string) (string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return "", err
	}
	var names []string
	for _, e := range entries {
		if isFile(filepath.Join(dir, e.Name(), "source.properties")) {
			names = append(names, e.Name())
		}
	}
	if len(names) == 0 {
		return "", fmt.Errorf("no SDK packages in %s", dir)
	}
	sort.Slice(names, func(i, j int) bool { return versionLess(names[i], names[j]) })
	return names[len(names)-1], nil
}

func isFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

func isDir(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.IsDir()
}

// versionLess orders dotted numeric versions such as 35.0.0 and 34.0.0-rc1,
// a prerelease before its release.
func versionLess(a, b string) bool {
	pa, pb := strings.FieldsFunc(a, isVersionSep), strings.FieldsFunc(b, isVersionSep)
	for i := 0; i < len(pa) && i < len(pb); i++ {
		var na, nb int
		_, ea := fmt.Sscan(pa[i], &na)
		_, eb := fmt.Sscan(pb[i], &nb)
		if ea != nil || eb != nil {
			if pa[i] != pb[i] {
				return pa[i] < pb[i]
			}
			continue
		}
		if na != nb {
			return na < nb
		}
	}
	if len(pa) == len(pb) {
		return false
	}
	longer, aLonger := pb, false
	if len(pa) > len(pb) {
		longer, aLonger = pa, true
	}
	var n int
	_, err := fmt.Sscan(longer[min(len(pa), len(pb))], &n)
	// A numeric extra field is a later patch version; anything else is a
	// prerelease suffix.
	newer := err == nil
	return aLonger != newer
}

func isVersionSep(r rune) bool { return r == '.' || r == '-' }

type device struct {
	adb    string
	serial string
}

// openDevice selects the phone by serial, then ANDROID_SERIAL, then the only
// attached device.
func openDevice(ctx context.Context, serial string) (*device, error) {
	adb, err := sdkTool("platform-tools", "adb")
	if err != nil {
		return nil, err
	}
	if serial == "" {
		serial = os.Getenv("ANDROID_SERIAL")
	}
	dctx, cancel := context.WithTimeout(ctx, adbTimeout)
	defer cancel()
	out, err := exec.CommandContext(dctx, adb, "devices").Output()
	if err != nil {
		return nil, fmt.Errorf("adb devices: %w", err)
	}
	var ready []string
	for _, l := range strings.Split(string(out), "\n")[1:] {
		f := strings.Fields(l)
		if len(f) >= 2 && f[1] == "device" {
			ready = append(ready, f[0])
		} else if len(f) >= 2 && f[0] == serial {
			return nil, fmt.Errorf("device %s is %s; authorize USB debugging on the phone", serial, f[1])
		}
	}
	switch {
	case serial != "":
		for _, s := range ready {
			if s == serial {
				return &device{adb: adb, serial: serial}, nil
			}
		}
		return nil, fmt.Errorf("device %s is not attached", serial)
	case len(ready) == 1:
		return &device{adb: adb, serial: ready[0]}, nil
	case len(ready) == 0:
		return nil, errors.New("no device attached; connect the phone over USB with USB debugging on")
	default:
		return nil, fmt.Errorf("%d devices attached; pick one with -serial", len(ready))
	}
}

func (d *device) command(ctx context.Context, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, d.adb, append([]string{"-s", d.serial}, args...)...)
}

// adbTimeout bounds an adb call that doesn't wait on purpose, so a stalled
// adb connection fails the run instead of hanging it.
const adbTimeout = 2 * time.Minute

// shell runs script on the phone and returns its stdout. It fails after
// adbTimeout.
func (d *device) shell(ctx context.Context, script string) (string, error) {
	return d.shellWait(ctx, 0, script)
}

// shellWait runs script, which waits on the phone for up to wait, and fails
// after wait plus adbTimeout.
func (d *device) shellWait(ctx context.Context, wait time.Duration, script string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, wait+adbTimeout)
	defer cancel()
	var stdout, stderr bytes.Buffer
	cmd := d.command(ctx, "shell", script)
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return stdout.String(), fmt.Errorf("adb shell %q: %w: %s", abbrev(script), err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), nil
}

// pull copies remote on the phone to local. It fails after adbTimeout.
func (d *device) pull(ctx context.Context, remote, local string) error {
	ctx, cancel := context.WithTimeout(ctx, adbTimeout)
	defer cancel()
	if out, err := d.command(ctx, "pull", remote, local).CombinedOutput(); err != nil {
		return fmt.Errorf("adb pull %s: %w: %s", remote, err, strings.TrimSpace(string(out)))
	}
	return nil
}

// shellToFile runs script on the phone and writes its stdout to path, even
// when the script fails.
func (d *device) shellToFile(ctx context.Context, script, path string) error {
	out, err := d.shell(ctx, script)
	if werr := os.WriteFile(path, []byte(out), 0o644); werr != nil && err == nil {
		err = werr
	}
	return err
}

func abbrev(s string) string {
	if len(s) > 60 {
		return s[:60] + "…"
	}
	return s
}
