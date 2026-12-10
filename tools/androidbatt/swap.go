package main

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"debug/elf"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	aarLib = "jni/arm64-v8a/libgojni.so"
	apkLib = "lib/arm64-v8a/libgojni.so"
)

const releaseURL = "https://github.com/getlantern/lantern/releases/download/"

// baseAPK is the APK whose Go library swap mode replaces.
type baseAPK struct {
	// Source is "release <tag>" or "file".
	Source      string `json:"source"`
	Path        string `json:"path"`
	SHA256      string `json:"sha256"`
	VersionName string `json:"version_name,omitempty"`
}

// releaseAssetNames returns the arm64 sideload APK names to try for tag, its
// own channel's first.
func releaseAssetNames(tag string) []string {
	if strings.Contains(tag, "-beta") {
		return []string{"lantern-installer-beta.apk", "lantern-installer.apk"}
	}
	return []string{"lantern-installer.apk", "lantern-installer-beta.apk"}
}

// fetchReleaseAPK downloads tag's public release APK into cache, checked
// against the sha256 in its published update.json.
func fetchReleaseAPK(ctx context.Context, tag, cache string, p *progress) (string, error) {
	var lastErr error
	for _, name := range releaseAssetNames(tag) {
		var meta struct {
			SHA256 string `json:"sha256"`
			Arch   string `json:"arch"`
		}
		b, err := httpGet(ctx, releaseURL+tag+"/"+name+".update.json")
		if err != nil {
			lastErr = err
			continue
		}
		if err := json.Unmarshal(b, &meta); err != nil || meta.SHA256 == "" {
			return "", fmt.Errorf("%s.update.json for %s has no sha256", name, tag)
		}
		if meta.Arch != "" && meta.Arch != "arm64" {
			return "", fmt.Errorf("%s for %s is %s, not arm64", name, tag, meta.Arch)
		}
		dst := filepath.Join(cache, tag, name)
		if sum, err := fileSHA256(dst); err == nil && sum == meta.SHA256 {
			return dst, nil
		}
		p.printf("downloading %s %s", tag, name)
		apk, err := httpGet(ctx, releaseURL+tag+"/"+name)
		if err != nil {
			return "", err
		}
		if sum := sha256.Sum256(apk); hex.EncodeToString(sum[:]) != meta.SHA256 {
			return "", fmt.Errorf("%s for %s does not match its update.json sha256", name, tag)
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return "", err
		}
		return dst, os.WriteFile(dst, apk, 0o644)
	}
	return "", fmt.Errorf("no release APK for lantern %s: %w", tag, lastErr)
}

var downloadClient = &http.Client{
	Timeout:   30 * time.Minute,
	Transport: &http.Transport{Proxy: http.ProxyFromEnvironment, ResponseHeaderTimeout: time.Minute},
}

func httpGet(ctx context.Context, url string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := downloadClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET %s: %s", url, resp.Status)
	}
	return io.ReadAll(resp.Body)
}

func fileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func readZipEntry(path, name string) ([]byte, error) {
	r, err := zip.OpenReader(path)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	f, err := r.Open(name)
	if err != nil {
		return nil, fmt.Errorf("%s in %s: %w", name, path, err)
	}
	defer f.Close()
	return io.ReadAll(f)
}

// jniSymbols returns the Java_ entry points a shared library exports.
func jniSymbols(lib []byte) ([]string, error) {
	f, err := elf.NewFile(bytes.NewReader(lib))
	if err != nil {
		return nil, err
	}
	syms, err := f.DynamicSymbols()
	if err != nil {
		return nil, err
	}
	var names []string
	for _, s := range syms {
		if strings.HasPrefix(s.Name, "Java_") && s.Section != elf.SHN_UNDEF {
			names = append(names, s.Name)
		}
	}
	slices.Sort(names)
	return names, nil
}

// isSignatureFile reports whether name is part of a v1 (JAR) signature, which
// the swapped library would invalidate.
func isSignatureFile(name string) bool {
	if !strings.HasPrefix(name, "META-INF/") || strings.Count(name, "/") != 1 {
		return false
	}
	switch strings.ToUpper(filepath.Ext(name)) {
	case ".SF", ".RSA", ".DSA", ".EC", ".MF":
		return true
	}
	return false
}

// swapLibrary writes base with its arm64 libgojni.so replaced by lib's, stored
// uncompressed so zipalign can page-align it. The result is unsigned.
func swapLibrary(base string, lib []byte, out string) error {
	r, err := zip.OpenReader(base)
	if err != nil {
		return err
	}
	defer r.Close()
	f, err := os.Create(out)
	if err != nil {
		return err
	}
	w := zip.NewWriter(f)
	for _, e := range r.File {
		// Other ABIs' libraries would hold the base's Go code, which a 32-bit
		// phone would run instead; the result is arm64-only, as full builds are.
		if e.Name == apkLib || isSignatureFile(e.Name) || isOtherABILib(e.Name) {
			continue
		}
		raw, err := e.OpenRaw()
		if err != nil {
			f.Close()
			return err
		}
		hdr := e.FileHeader
		dst, err := w.CreateRaw(&hdr)
		if err == nil {
			_, err = io.Copy(dst, raw)
		}
		if err != nil {
			f.Close()
			return err
		}
	}
	dst, err := w.CreateHeader(&zip.FileHeader{Name: apkLib, Method: zip.Store})
	if err == nil {
		_, err = dst.Write(lib)
	}
	if err == nil {
		err = w.Close()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

func isOtherABILib(name string) bool {
	return strings.HasPrefix(name, "lib/") && !strings.HasPrefix(name, "lib/arm64-v8a/")
}

// swapAPK builds out from base with aar's arm64 Go library, refusing when the
// two libraries' JNI entry points differ, then aligns and debug-signs it.
func swapAPK(ctx context.Context, aar, base, out, work string) error {
	newLib, err := readZipEntry(aar, aarLib)
	if err != nil {
		return err
	}
	oldLib, err := readZipEntry(base, apkLib)
	if err != nil {
		return err
	}
	newSyms, err := jniSymbols(newLib)
	if err != nil {
		return fmt.Errorf("reading the AAR's %s: %w", aarLib, err)
	}
	oldSyms, err := jniSymbols(oldLib)
	if err != nil {
		return fmt.Errorf("reading the base APK's %s: %w", apkLib, err)
	}
	if !slices.Equal(newSyms, oldSyms) {
		return fmt.Errorf("the built library's JNI entry points differ from %s's (%s); the base APK's Java/Kotlin doesn't match this lantern checkout, so use a full build", base, symDiff(oldSyms, newSyms))
	}
	unaligned := filepath.Join(work, "swapped-unaligned.apk")
	if err := swapLibrary(base, newLib, unaligned); err != nil {
		return err
	}
	aligned := filepath.Join(work, "swapped-aligned.apk")
	zipalign, err := sdkTool("build-tools", "zipalign")
	if err != nil {
		return err
	}
	if err := runTool(ctx, zipalign, "-f", "-P", "16", "4", unaligned, aligned); err != nil {
		return err
	}
	return debugSign(ctx, aligned, out)
}

func symDiff(a, b []string) string {
	var only []string
	for _, s := range a {
		if !slices.Contains(b, s) {
			only = append(only, "-"+s)
		}
	}
	for _, s := range b {
		if !slices.Contains(a, s) {
			only = append(only, "+"+s)
		}
	}
	if len(only) > 4 {
		only = append(only[:4], fmt.Sprintf("and %d more", len(only)-4))
	}
	return strings.Join(only, ", ")
}

// debugSign signs the APK at in with the user's debug keystore, the key a full build
// signs with when lantern has no release keystore, so either kind of build
// installs over the other without losing the app's data.
func debugSign(ctx context.Context, in, out string) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	ks := filepath.Join(home, ".android", "debug.keystore")
	if _, err := os.Stat(ks); err != nil {
		return fmt.Errorf("no debug keystore at %s; a full build or any Android Studio debug build creates it: %w", ks, err)
	}
	apksigner, err := sdkTool("build-tools", "apksigner")
	if err != nil {
		return err
	}
	return runTool(ctx, apksigner, "sign", "--ks", ks, "--ks-pass", "pass:android",
		"--ks-key-alias", "androiddebugkey", "--key-pass", "pass:android",
		"--v4-signing-enabled", "false", "--out", out, in)
}

func runTool(ctx context.Context, name string, args ...string) error {
	var stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdout, cmd.Stderr = &stderr, &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s: %w: %s", filepath.Base(name), err, strings.TrimSpace(stderr.String()))
	}
	return nil
}

var (
	signerDigest = regexp.MustCompile(`(?m)^Signer #1 certificate SHA-256 digest: ([0-9a-f]+)`)
	badgingName  = regexp.MustCompile(`versionName='([^']*)'`)
)

// apkSigner returns the SHA-256 of apk's first signing certificate.
func apkSigner(ctx context.Context, apk string) (string, error) {
	apksigner, err := sdkTool("build-tools", "apksigner")
	if err != nil {
		return "", err
	}
	out, err := exec.CommandContext(ctx, apksigner, "verify", "--print-certs", apk).Output()
	if err != nil {
		return "", fmt.Errorf("apksigner verify %s: %w", apk, err)
	}
	m := signerDigest.FindSubmatch(out)
	if m == nil {
		return "", errors.New("apksigner printed no signer digest")
	}
	return string(m[1]), nil
}

// apkVersionName returns apk's versionName, or "" when aapt2 can't tell.
func apkVersionName(ctx context.Context, apk string) string {
	aapt2, err := sdkTool("build-tools", "aapt2")
	if err != nil {
		return ""
	}
	out, err := exec.CommandContext(ctx, aapt2, "dump", "badging", apk).Output()
	if err != nil {
		return ""
	}
	if m := badgingName.FindSubmatch(out); m != nil {
		return string(m[1])
	}
	return ""
}
