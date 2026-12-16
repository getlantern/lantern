package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDebugLogActivity(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{
		"logcat.txt": analyzeFixture(t, "debug.logcat"),
		"meta.json":  `{"build":{"log_level":"trace"}}`,
	})
	m := a.Metrics
	if m.UserMessageFetchCount != 2 || m.DatacapEventCount != 2 || m.ControlConnectionCount != 1 {
		t.Fatalf("wrong event counts: %+v", m)
	}
	if len(a.AppConnections) != 4 {
		t.Fatalf("control-plane connection counted as an app connection: %+v", a.AppConnections)
	}
	closed := a.AppConnections[0].Closed
	if want := time.Date(2026, 1, 1, 3, 30, 12, 0, time.UTC); closed == nil || !closed.Equal(want) {
		t.Fatalf("closed at %v, want the last direction's close %v", closed, want)
	}
	if h, s := m.AppConnectionOpenS["hysteria2"], m.AppConnectionOpenS["samizdat"]; len(m.AppConnectionOpenS) != 2 || h < 10.99 || h > 11 || s != 1 {
		t.Fatalf("wrong open time %v; a failed open must close its connection", m.AppConnectionOpenS)
	}
	if a.LogLevel != "trace" || a.GoLogDebugLines != 5 || a.GoLogTraceLines != 1 || len(a.Warnings) != 0 {
		t.Fatalf("log level %q, %d DEBUG, %d TRACE lines, warnings %q", a.LogLevel, a.GoLogDebugLines, a.GoLogTraceLines, a.Warnings)
	}
	summary := strings.Join(strings.Fields(a.summary()), " ")
	for _, want := range []string{
		"User-message polls 2 Datacap events 2 Control-plane connections 1 App connections open hysteria2 11 s (55%) · samizdat 1 s (5%)",
		"Log level trace (set by the build) · 5 DEBUG, 1 TRACE lines",
	} {
		if !strings.Contains(summary, want) {
			t.Errorf("summary lacks %q:\n%s", want, a.summary())
		}
	}
}

func TestDebugLevelWithoutDebugLinesWarns(t *testing.T) {
	logcat := analyzeFixture(t, "logcat.txt") +
		`01-01 00:00:02.500 42 54 I GoLog : time="2026-01-01 03:30:02.500 UTC" level=INFO msg="time=x level=DEBUG msg=\"Starting transport\" name=smart"` + "\n" +
		`01-01 00:00:03.500 42 54 I GoLog : time="2026-01-01 03:30:03.500 UTC" level=ERROR msg="connection download closed: reset" id=17` + "\n" +
		`01-01 00:00:03.600 77 77 I GoLog : time="2026-01-01 03:30:03.600 UTC" level=DEBUG msg="another process"` + "\n"
	a := analyzeReviewRun(t, map[string]string{"logcat.txt": logcat, "meta.json": `{"build":{"log_level":"debug"}}`})
	if len(a.Warnings) != 1 || !strings.Contains(a.Warnings[0], "no DEBUG lines") {
		t.Fatalf("warnings %q", a.Warnings)
	}
	if a.Metrics.AppConnectionOpenS != nil || !strings.Contains(a.summary(), "unknown (needs trace logging)") {
		t.Fatalf("open time without closes: %v", a.Metrics.AppConnectionOpenS)
	}
}

func TestAppConnectionOpenSecondsMergesOverlaps(t *testing.T) {
	at := func(s int) time.Time { return time.Unix(int64(s), 0).UTC() }
	closed := func(s int) *time.Time { c := at(s); return &c }
	open := appConnectionOpenSeconds([]appConnection{
		{Time: at(5), Protocol: "hysteria2", Closed: closed(20)},
		{Time: at(15), Protocol: "hysteria2", Closed: closed(30)},
		{Time: at(40), Protocol: "hysteria2"},
		{Time: at(0), Protocol: "samizdat", Closed: closed(12)},
		{Time: at(60), Protocol: "samizdat"},
	}, at(10), at(50))
	if open["hysteria2"] != 30 || open["samizdat"] != 2 || len(open) != 2 {
		t.Fatalf("got %v, want hysteria2 30 (10-30 and 40-50) and samizdat 2 (10-12)", open)
	}
}

func TestLogLevelOverlay(t *testing.T) {
	if _, err := exec.LookPath("go"); err != nil {
		t.Skip(err)
	}
	const mobile = "package mobile\n\nimport \"os\"\n\nfunc Level() string { return os.Getenv(\"RADIANCE_LOG_LEVEL\") }\n"
	for _, test := range []struct {
		name, level, mobile string
		execTrace           bool
	}{
		{"debug", "debug", mobile, false},
		{"debug with trace", "debug", mobile, true},
		{"trace only", "", mobile, true},
		{"import ending in a semicolon", "debug", strings.Replace(mobile, `"os"`, `"os";`, 1), true},
		{"comment before an import's semicolon", "debug", strings.Replace(mobile, `"os"`, `"os" /* keep */;`, 1), true},
	} {
		t.Run(test.name, func(t *testing.T) {
			testGoOverlay(t, test.level, test.mobile, test.execTrace)
		})
	}
}

func testGoOverlay(t *testing.T, level, mobile string, execTrace bool) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"go.mod":                        "module example.com/lantern\n\ngo 1.22\n",
		"lantern-core/mobile/mobile.go": mobile,
		"cmd/level/main.go":             "package main\n\nimport (\n\t\"fmt\"\n\n\t\"example.com/lantern/lantern-core/mobile\"\n)\n\nfunc main() { fmt.Print(mobile.Level()) }\n",
	}
	for name, body := range files {
		path := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("GOFLAGS", "-mod=mod")
	t.Setenv("GOWORK", "relative")
	goflags, err := (&lanternTree{dir: dir}).goOverlay(t.Context(), t.TempDir(), level, execTrace)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(goflags, "GOFLAGS=-mod=mod -overlay=") {
		t.Fatalf("existing GOFLAGS dropped: %s", goflags)
	}
	cmd := exec.Command("go", "run", "./cmd/level")
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GOWORK=off", "RADIANCE_LOG_LEVEL=", goflags)
	out, err := cmd.CombinedOutput()
	if err != nil || string(out) != level {
		t.Fatalf("go run printed %q (%v), want %q", out, err, level)
	}
	// The overlay must not change the package's file list.
	list := exec.Command("go", "list", "-f", "{{len .GoFiles}}", "./lantern-core/mobile")
	list.Dir = dir
	list.Env = cmd.Env
	if out, err := list.Output(); err != nil || strings.TrimSpace(string(out)) != "1" {
		t.Fatalf("go list saw %q files (%v), want the 1 on disk", out, err)
	}
	if got, _ := os.ReadFile(filepath.Join(dir, mobilePackage, "mobile.go")); string(got) != files["lantern-core/mobile/mobile.go"] {
		t.Fatal("the overlay changed lantern's tree")
	}
}

func TestBuildFlagsRejectUnknownLogLevel(t *testing.T) {
	out, level := "x.apk", "verbose"
	empty, no := "", false
	f := buildFlags{radiance: &empty, ref: &empty, baseAPK: &empty, out: &out, logLevel: &level, swap: &no, execTrace: &no}
	if _, err := f.options(t.Context()); err == nil || !strings.Contains(err.Error(), "-log-level") {
		t.Fatalf("got %v", err)
	}
}

func TestLogLevelMismatchWarns(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{
		"logcat.txt": analyzeFixture(t, "debug.logcat"),
		"meta.json":  `{"build":{"log_level":"info"}}`,
	})
	if len(a.Warnings) != 1 || !strings.Contains(a.Warnings[0], "has DEBUG and TRACE lines") {
		t.Fatalf("warnings %q", a.Warnings)
	}
}

func TestLogLevelOverlayRefusesExistingOverlay(t *testing.T) {
	dir := filepath.Join(t.TempDir(), mobilePackage)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "mobile.go"), []byte("package mobile\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GOFLAGS", "'-overlay=/elsewhere.json'")
	_, err := (&lanternTree{dir: filepath.Dir(filepath.Dir(dir))}).goOverlay(t.Context(), t.TempDir(), "debug", false)
	if err == nil || !strings.Contains(err.Error(), "-overlay=/elsewhere.json") {
		t.Fatalf("got %v", err)
	}
}

func TestDebugRunLeavesOpenTimeUnknown(t *testing.T) {
	var logcat strings.Builder
	logcat.WriteString(`12-31 23:59:59.000 42 54 I GoLog : time="2026-01-01 03:29:59.000 UTC" level=TRACE msg="before the window"` + "\n")
	for line := range strings.Lines(analyzeFixture(t, "debug.logcat")) {
		if !strings.Contains(line, "level=TRACE") {
			logcat.WriteString(line)
		}
	}
	a := analyzeReviewRun(t, map[string]string{"logcat.txt": logcat.String(), "meta.json": `{"build":{"log_level":"debug"}}`})
	if a.Metrics.AppConnectionOpenS != nil || len(a.Warnings) != 0 {
		t.Fatalf("open time %v, warnings %q; debug logging misses ordinary closes", a.Metrics.AppConnectionOpenS, a.Warnings)
	}
}

func TestEndOfWindowStopsExecTrace(t *testing.T) {
	plain := endOfWindow(100, "org.example", "")
	if strings.Contains(plain, "exectrace") {
		t.Fatalf("script without a trace dir touches the tracer:\n%s", plain)
	}
	traced := endOfWindow(100, "org.example", "/sdcard/Android/data/org.example/files")
	stop := strings.Index(traced, "rm -f /sdcard/Android/data/org.example/files/"+execTraceStart)
	dump := strings.Index(traced, "dumpsys batterystats -c")
	if stop < 0 || dump < 0 || stop > dump {
		t.Fatalf("want the trace's stop requested before the batterystats dump:\n%s", traced)
	}
}
