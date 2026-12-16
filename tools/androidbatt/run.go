package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const defaultPackage = "org.getlantern.lantern"

// runMeta is a run's meta.json: everything about the run that isn't in the
// phone's own dumps. Network is cellular or wifi; CellIface is the measured
// network's interface either way.
type runMeta struct {
	Package     string `json:"package"`
	UID         int    `json:"uid"`
	CellIface   string `json:"cell_iface"`
	Network     string `json:"network"`
	Label       string `json:"label"`
	Minutes     int    `json:"minutes"`
	SettleS     int    `json:"settle_s"`
	WindowStart int64  `json:"window_start"`
	WindowEnd   int64  `json:"window_end"`
	// Valid is false when the run aborted or any end-of-run check failed;
	// InvalidReasons says which.
	Valid          bool           `json:"valid"`
	InvalidReasons []string       `json:"invalid_reasons"`
	APK            apkInfo        `json:"apk"`
	Build          *buildRecord   `json:"build,omitempty"`
	PhoneStart     phoneInfo      `json:"phone_start"`
	PhoneEnd       phoneInfo      `json:"phone_end"`
	NetworkStart   netState       `json:"network_start"`
	NetworkEnd     netState       `json:"network_end"`
	UI             uiState        `json:"ui"`
	PIDStart       string         `json:"pid_start"`
	PIDEnd         string         `json:"pid_end"`
	DozeDeep       string         `json:"doze_deep"`
	DozeLight      string         `json:"doze_light"`
	LogcatStream   streamStats    `json:"logcat_stream"`
	NetdevSampler  streamStats    `json:"netdev_sampler"`
	ExecTrace      *execTraceInfo `json:"exec_trace,omitempty"`
	StartedAt      time.Time      `json:"started_at"`
	FinishedAt     time.Time      `json:"finished_at"`
}

// execTraceInfo describes the Go execution trace of a build with -exec-trace.
type execTraceInfo struct {
	// File is the trace in the run directory, empty when none was pulled.
	File string `json:"file"`
	// Complete is false when the app didn't confirm stopping the trace, or
	// reported Error, so the file may be cut short.
	Complete bool   `json:"complete"`
	Error    string `json:"error,omitempty"`
	Bytes    int64  `json:"bytes"`
}

type apkInfo struct {
	// Installed is false when the run measured the app already on the phone.
	Installed   bool   `json:"installed"`
	Path        string `json:"path,omitempty"`
	SHA256      string `json:"sha256"`
	VersionName string `json:"version_name"`
}

// streamStats describes a host-side stream from the phone.
type streamStats struct {
	Restarts   int  `json:"restarts"`
	EndedEarly bool `json:"ended_early"`
	// MissingFromStream counts GoLog lines in the phone's buffer at the end
	// that the stream lacks; CheckedAgainstBuffer counts those compared.
	MissingFromStream    int    `json:"missing_from_stream,omitempty"`
	CheckedAgainstBuffer int    `json:"checked_against_buffer,omitempty"`
	LastError            string `json:"last_error,omitempty"`
}

func cmdRun(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	apk := fs.String("apk", "", "APK to install first; without it the installed app is measured")
	rf := addRunFlags(fs)
	fs.Parse(args)
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected arguments: %s", strings.Join(fs.Args(), " "))
	}
	r, err := rf.runner()
	if err != nil {
		return err
	}
	r.p = newProgress(os.Stderr, r.stages())
	defer r.p.finish(false)
	return r.run(ctx, *rf.serial, *apk, *rf.out, *rf.label)
}

type runFlags struct {
	serial, out, label, pkg *string
	network                 *string
	minutes                 *int
	settle                  *time.Duration
}

func addRunFlags(fs *flag.FlagSet) *runFlags {
	return &runFlags{
		serial:  fs.String("serial", "", "adb serial of the phone (default $ANDROID_SERIAL, or the only attached device)"),
		minutes: fs.Int("minutes", 60, "length of the measured window"),
		settle:  fs.Duration("settle", 180*time.Second, "wait after connecting, before the window"),
		out:     fs.String("out", "bin/androidbatt-runs", "directory that run directories are created in"),
		label:   fs.String("label", "run", "run directory name prefix"),
		pkg:     fs.String("package", defaultPackage, "Lantern's Android package"),
		network: fs.String("network", networkCellular, "network to measure on: cellular (LTE, Wi-Fi off) or wifi"),
	}
}

func (f *runFlags) runner() (*runner, error) {
	if *f.minutes < 1 {
		return nil, errors.New("-minutes must be at least 1")
	}
	if *f.network != networkCellular && *f.network != networkWifi {
		return nil, fmt.Errorf("-network must be %s or %s", networkCellular, networkWifi)
	}
	return &runner{pkg: *f.pkg, network: *f.network, minutes: *f.minutes, settle: int(f.settle.Seconds())}, nil
}

func (r *runner) stages() []stage {
	return runStages(time.Duration(r.settle)*time.Second, time.Duration(r.minutes)*time.Minute)
}

type runner struct {
	p       *progress
	d       *device
	pkg     string
	network string
	minutes int
	settle  int
	dir     string
	meta    runMeta
}

func (r *runner) path(name string) string { return filepath.Join(r.dir, name) }

func (r *runner) invalid(format string, args ...any) {
	reason := fmt.Sprintf(format, args...)
	r.p.printf("run invalid: %s", reason)
	r.meta.InvalidReasons = append(r.meta.InvalidReasons, reason)
}

func (r *runner) run(ctx context.Context, serial, apk, out, label string) (err error) {
	r.p.begin(stagePhone)
	if r.d, err = openDevice(ctx, serial); err != nil {
		return err
	}
	d := r.d
	r.meta = runMeta{Package: r.pkg, Network: r.network, Label: label, Minutes: r.minutes, SettleS: r.settle, StartedAt: time.Now().UTC(), InvalidReasons: []string{}}
	if apk != "" {
		if err := r.install(ctx, apk); err != nil {
			return err
		}
	}
	want := r.meta.APK.SHA256
	if r.meta.APK.VersionName, r.meta.APK.SHA256, err = installedAPK(ctx, d, r.pkg); err != nil {
		return err
	}
	if want != "" && r.meta.APK.SHA256 != want {
		return fmt.Errorf("the installed APK's sha256 %s differs from %s's %s", r.meta.APK.SHA256, apk, want)
	}
	if r.meta.UID, err = packageUID(ctx, d, r.pkg); err != nil {
		return err
	}
	if r.meta.PhoneStart, err = readPhoneInfo(ctx, d); err != nil {
		return err
	}
	if r.meta.NetworkStart, err = readNetState(ctx, d); err != nil {
		return err
	}
	if p := r.meta.NetworkStart.problem(r.network); p != "" {
		if r.network == networkWifi {
			return fmt.Errorf("%s; a -network wifi run needs Wi-Fi as the default network", p)
		}
		return fmt.Errorf("%s; a run needs Wi-Fi off and cellular data as the default network, or -network wifi", p)
	}
	r.meta.CellIface = r.meta.NetworkStart.Iface

	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	dir := filepath.Join(out, label+"-"+time.Now().Format("20060102-150405"))
	// Mkdir, not MkdirAll: two runs must never share a directory.
	if err := os.Mkdir(dir, 0o755); err != nil {
		return err
	}
	r.dir = dir
	r.p.printf("run directory: %s", r.dir)
	if err := r.copyBuildFiles(apk); err != nil {
		return err
	}

	// Collectors and the battery state must be put back however the run ends.
	cleanup := context.WithoutCancel(ctx)
	unplugged := false
	var logcat, netdev *stream
	defer func() {
		if unplugged {
			if _, rerr := d.shell(cleanup, "dumpsys battery reset"); rerr != nil {
				r.p.printf("warning: the phone may still report itself unplugged; run `adb -s %s shell dumpsys battery reset`: %v", d.serial, rerr)
			}
		}
		if netdev != nil {
			r.meta.NetdevSampler = netdev.stop()
		}
		if logcat != nil {
			r.meta.LogcatStream = logcat.stop()
		}
		if r.dir != "" {
			if err != nil {
				r.invalid("the run was aborted: %v", err)
			}
			r.meta.FinishedAt = time.Now().UTC()
			r.meta.Valid = len(r.meta.InvalidReasons) == 0
			if werr := writeJSON(r.path("meta.json"), r.meta); werr != nil {
				err = errors.Join(err, werr)
			}
		}
	}()

	d.shell(ctx, "logcat -G 32M")
	if _, err := d.shell(ctx, "logcat -c"); err != nil {
		return err
	}
	logcat = startLogcat(ctx, d, r.path("logcat.txt"))

	// An APK the run didn't install has no build record, so it may have the
	// tracer; an app without one ignores the files.
	var traceDir string
	if r.meta.Build == nil || r.meta.Build.ExecTrace {
		dir := phoneTraceDir(r.pkg)
		// A trace an earlier run couldn't copy is moved aside, not deleted, after
		// the start file is gone so the app stops any trace still running.
		kept, err := d.shell(ctx, fmt.Sprintf(`mkdir -p %[1]s && rm -f %[1]s/%[4]s %[1]s/%[5]s %[1]s/%[5]s.tmp && if [ -e %[1]s/%[2]s ]; then k=%[1]s/%[3]s-$(date +%%s)-$$.out; [ ! -e $k ] && mv %[1]s/%[2]s $k && echo $k; fi`, dir, execTraceOut, retainedTracePrefix, execTraceStart, execTraceDone))
		if err != nil {
			r.p.printf("warning: can't prepare the execution trace's directory: %v", err)
		} else {
			traceDir = dir
		}
		if kept = strings.TrimSpace(kept); kept != "" {
			r.p.printf("warning: an earlier run's execution trace was left on the phone; it is now %s", kept)
		}
	}
	// traceArmed is set once the start file may exist, until the trace is
	// collected; a run that ends early still stops and collects it.
	var traceArmed bool
	defer func() {
		if traceArmed {
			r.pullExecTrace(cleanup, traceDir)
		}
	}()

	r.p.begin(stageConnect)
	if r.meta.UI, err = connect(ctx, d, r.pkg); err != nil {
		return err
	}
	r.p.printf("connected (account %s, %s); you can leave the phone now", r.meta.UI.AccountTier, r.meta.UI.Location)

	samples := (r.settle + 30 + r.minutes*60 + 300) / 2
	netdev = startNetdev(ctx, d, r.path("netdev.txt"), r.meta.CellIface, r.meta.UID, samples)

	r.p.begin(stageSettle)
	if _, err := d.shellWait(ctx, time.Duration(r.settle)*time.Second, fmt.Sprintf("sleep %d", r.settle)); err != nil {
		return err
	}
	if err := r.writeShell(ctx, "pid.start", "pidof "+r.pkg); err != nil {
		return err
	}
	unplugged = true
	if _, err := d.shell(ctx, "dumpsys battery unplug && input keyevent KEYCODE_SLEEP && sleep 5"); err != nil {
		return err
	}
	if err := r.writeShell(ctx, "threads.start", threadSnapshot(r.pkg)); err != nil {
		return err
	}
	// The window starts at the reset, so batterystats covers it alone. The
	// trace starts in the same script, so a host that suspends can't delay it.
	resetScript := "dumpsys batterystats --reset >/dev/null && date +%s"
	if traceDir != "" {
		resetScript += " && { touch " + traceDir + "/" + execTraceStart + " 2>/dev/null || echo unarmed; }"
	}
	traceArmed = traceDir != ""
	start, err := d.shell(ctx, resetScript)
	if err != nil {
		return err
	}
	start, unarmed := strings.CutSuffix(strings.TrimSpace(start), "\nunarmed")
	if unarmed {
		r.p.printf("warning: can't start the execution trace: creating %s/%s failed", traceDir, execTraceStart)
	}
	if err := os.WriteFile(r.path("t.start"), []byte(start+"\n"), 0o644); err != nil {
		return err
	}
	r.meta.WindowStart, _ = strconv.ParseInt(strings.TrimSpace(start), 10, 64)
	r.p.begin(stageWindow)
	defer d.shell(cleanup, "rm -rf "+phoneEndDir)
	// The phone sleeps until t.start plus the window, so a host that suspends
	// between adb calls can't lengthen it.
	end, err := d.shellWait(ctx, time.Duration(r.minutes)*time.Minute, endOfWindow(r.meta.WindowStart+int64(r.minutes)*60, r.pkg, traceDir))
	if err != nil {
		return err
	}
	r.p.begin(stageCollect)
	if err := os.WriteFile(r.path("t.end"), []byte(end), 0o644); err != nil {
		return err
	}
	r.meta.WindowEnd, _ = strconv.ParseInt(strings.TrimSpace(end), 10, 64)
	if err := r.collectEnd(ctx); err != nil {
		return err
	}
	if traceArmed {
		r.pullExecTrace(cleanup, traceDir)
		traceArmed = false
	}
	if _, err := d.shell(cleanup, "dumpsys battery reset"); err == nil {
		unplugged = false
	}
	r.meta.NetdevSampler = netdev.stop()
	netdev = nil
	r.meta.LogcatStream = logcat.stop()
	logcat = nil
	r.checkEnd(ctx)
	r.meta.FinishedAt = time.Now().UTC()
	r.meta.Valid = len(r.meta.InvalidReasons) == 0
	if err := writeJSON(r.path("meta.json"), r.meta); err != nil {
		return err
	}
	dir = r.dir
	r.dir = ""
	result, err := analyzeRun(dir, analyzeOptions{})
	if err != nil {
		return err
	}
	r.p.finish(true)
	_, err = fmt.Print(result.summaryText(isTerminal(os.Stdout) && os.Getenv("NO_COLOR") == ""))
	return err
}

func (r *runner) install(ctx context.Context, apk string) error {
	r.meta.APK = apkInfo{Installed: true, Path: apk}
	var err error
	if r.meta.APK.SHA256, err = fileSHA256(apk); err != nil {
		return err
	}
	if r.meta.Build, err = readBuildRecord(apk, r.meta.APK.SHA256); err != nil {
		return err
	}
	if r.meta.Build == nil {
		r.p.printf("warning: %s.build.json not found; the run will not record how the APK was built", apk)
	}
	r.p.printf("installing %s", apk)
	ictx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	out, err := r.d.command(ictx, "install", "-r", "--no-incremental", apk).CombinedOutput()
	if strings.Contains(string(out), "INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
		return fmt.Errorf("the installed %s is signed with a different key; uninstall it on the phone (this signs you out), install once, sign in, then rerun", r.pkg)
	}
	if err != nil {
		return fmt.Errorf("adb install: %w: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

// readBuildRecord returns the record build wrote beside apk, or nil if there
// is none. It fails if the record describes an APK other than the one with
// sha256 sum.
func readBuildRecord(apk, sum string) (*buildRecord, error) {
	b, err := os.ReadFile(apk + ".build.json")
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var rec buildRecord
	if err := json.Unmarshal(b, &rec); err != nil {
		return nil, fmt.Errorf("%s.build.json: %w", apk, err)
	}
	if rec.APKSHA256 != sum {
		return nil, fmt.Errorf("%s.build.json describes another APK (sha256 %s); rebuild, or remove the stale record", apk, rec.APKSHA256)
	}
	return &rec, nil
}

// copyBuildFiles copies build's sidecar files next to apk into the run's
// build/ directory.
func (r *runner) copyBuildFiles(apk string) error {
	if apk == "" {
		return nil
	}
	dir := r.path("build")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	for _, suffix := range buildSidecars {
		if _, err := os.Stat(apk + suffix); err != nil {
			continue
		}
		if err := copyFile(apk+suffix, filepath.Join(dir, strings.TrimPrefix(suffix, "."))); err != nil {
			return err
		}
	}
	return nil
}

func (r *runner) writeShell(ctx context.Context, name, script string) error {
	return r.d.shellToFile(ctx, script, r.path(name))
}

// phoneEndDir holds the dumps endOfWindow takes until collectEnd copies them.
const phoneEndDir = "/data/local/tmp/androidbatt-end"

// endOfWindow returns a script that waits on the phone until the Unix time
// end, prints the time it woke, and then snapshots pkg's threads and dumps batterystats
// into phoneEndDir. Running them in the same script keeps a host that
// suspends after the wait from adding time to their counters. With a
// traceDir, it also stops any execution trace.
func endOfWindow(end int64, pkg, traceDir string) string {
	var stop string
	if traceDir != "" {
		stop = fmt.Sprintf("rm -f %s/%s\n", traceDir, execTraceStart)
	}
	return fmt.Sprintf(`s=$((%d - $(date +%%s))); [ $s -gt 0 ] && sleep $s; date +%%s
%[4]srm -rf %[2]s; mkdir -p %[2]s
(%[3]s) > %[2]s/threads.end
`, end, phoneEndDir, threadSnapshot(pkg), stop) +
		// --checkin would return a saved earlier session if Android has one.
		fmt.Sprintf("dumpsys batterystats -c > %[1]s/bs.checkin; dumpsys batterystats > %[1]s/bs.txt", phoneEndDir)
}

// retainedTracePrefix names a trace an earlier run left on the phone, which
// setup moves aside, timestamped, instead of deleting.
const retainedTracePrefix = "androidbatt-retained-trace"

// phoneTraceDir is pkg's external files directory, which the app can write
// without a permission and adb can read.
func phoneTraceDir(pkg string) string { return "/sdcard/Android/data/" + pkg + "/files" }

// pullExecTrace waits for the app to finish any execution trace, whose start
// file must already be gone, copies it into the run directory and removes the
// trace files from the phone; a trace it couldn't copy stays there. A missing
// or partial trace doesn't invalidate the battery measurement, so it only
// warns.
func (r *runner) pullExecTrace(ctx context.Context, dir string) {
	if _, err := r.d.shell(ctx, fmt.Sprintf("rm -f %[1]s/%[2]s; [ ! -e %[1]s/%[2]s ]", dir, execTraceStart)); err != nil {
		r.p.printf("warning: the app may still be tracing; run `adb -s %s shell rm %s/%s`: %v", r.d.serial, dir, execTraceStart, err)
	}
	// The app finishes within one poll of the start file's removal. The first
	// line says whether the trace exists, the second whether the app finished
	// it, and the rest is the error it reported.
	wait := 3 * execTracePoll
	out, err := r.d.shellWait(ctx, wait, fmt.Sprintf(`if [ -e %[1]s/%[2]s ]; then echo out; i=0; while [ ! -e %[1]s/%[3]s ] && [ $i -lt %[4]d ]; do sleep 1; i=$((i+1)); done; if [ -e %[1]s/%[3]s ]; then c=$(cat %[1]s/%[3]s) && echo done && echo "$c"; fi; else echo none; fi; true`, dir, execTraceOut, execTraceDone, int(wait/time.Second)))
	if err != nil {
		r.p.printf("warning: can't check for an execution trace: %v", err)
		return
	}
	lines := strings.SplitN(out, "\n", 3)
	if strings.TrimSpace(lines[0]) != "out" {
		if r.meta.Build != nil && r.meta.Build.ExecTrace {
			r.p.printf("warning: the app wrote no execution trace")
		}
		return
	}
	info := &execTraceInfo{}
	r.meta.ExecTrace = info
	if len(lines) > 1 && strings.TrimSpace(lines[1]) == "done" {
		if len(lines) > 2 {
			info.Error = strings.TrimSpace(lines[2])
		}
		info.Complete = info.Error == ""
	}
	switch {
	case info.Error != "":
		r.p.printf("warning: writing the execution trace failed: %s", info.Error)
	case !info.Complete:
		r.p.printf("warning: the app didn't confirm stopping the execution trace; the copy may be cut short, and the phone keeps the original at %s/%s", dir, execTraceOut)
	}
	if err := r.d.pull(ctx, dir+"/"+execTraceOut, r.path(execTraceOut)); err != nil {
		r.p.printf("warning: can't copy the execution trace, left on the phone at %s/%s: %v", dir, execTraceOut, err)
		return
	}
	info.File = execTraceOut
	if fi, err := os.Stat(r.path(execTraceOut)); err == nil {
		info.Bytes = fi.Size()
	}
	// An unfinished trace stays on the phone, where the app may still finish
	// it; the next run moves it aside.
	if info.Complete || info.Error != "" {
		r.d.shell(ctx, "rm -f "+dir+"/exectrace.*")
	}
}

// collectEnd copies the end-of-window dumps from the phone and takes the
// rest.
func (r *runner) collectEnd(ctx context.Context) error {
	files := []struct{ name, script string }{
		{"threads.end", "cat " + phoneEndDir + "/threads.end"},
		{"bs.checkin", "cat " + phoneEndDir + "/bs.checkin"},
		{"bs.txt", "cat " + phoneEndDir + "/bs.txt"},
		{"pid.end", "pidof " + r.pkg + " || true"},
		{"deep.state", "dumpsys deviceidle get deep"},
		{"light.state", "dumpsys deviceidle get light"},
		{"deviceidle.txt", "dumpsys deviceidle"},
		{"alarm.txt", "dumpsys alarm"},
		{"connectivity.txt", "dumpsys connectivity"},
	}
	for _, f := range files {
		if err := r.writeShell(ctx, f.name, f.script); err != nil {
			return err
		}
	}
	read := func(name string) string {
		b, _ := os.ReadFile(r.path(name))
		return strings.TrimSpace(string(b))
	}
	r.meta.PIDStart, r.meta.PIDEnd = read("pid.start"), read("pid.end")
	r.meta.DozeDeep, r.meta.DozeLight = read("deep.state"), read("light.state")
	return nil
}

// checkEnd marks the run invalid if the window didn't stay on one
// network with Lantern connected and running and every collector intact.
func (r *runner) checkEnd(ctx context.Context) {
	var err error
	if r.meta.NetworkEnd, err = readNetState(ctx, r.d); err != nil {
		r.invalid("reading the network at the end: %v", err)
	} else {
		s, e := r.meta.NetworkStart, r.meta.NetworkEnd
		if p := e.problem(r.network); p != "" {
			r.invalid("at the end %s", p)
		} else if e.DefaultNetID != s.DefaultNetID || e.Iface != s.Iface {
			r.invalid("the default network changed from %s (%s) to %s (%s)", s.DefaultNetID, s.Iface, e.DefaultNetID, e.Iface)
		}
		if !e.TunUp {
			r.invalid("tun0 was down at the end")
		}
	}
	r.meta.PhoneEnd, _ = readPhoneInfo(ctx, r.d)
	if r.meta.PIDStart == "" || r.meta.PIDStart != r.meta.PIDEnd {
		r.invalid("Lantern's pid changed from %q to %q", r.meta.PIDStart, r.meta.PIDEnd)
	}
	if r.meta.LogcatStream.EndedEarly {
		r.invalid("the logcat stream ended early: %s", r.meta.LogcatStream.LastError)
	}
	if r.meta.NetdevSampler.EndedEarly || r.meta.NetdevSampler.Restarts > 0 {
		r.invalid("the netdev sampler stopped during the run: %s", r.meta.NetdevSampler.LastError)
	}
	if n := r.meta.LogcatStream.MissingFromStream; n > 0 {
		r.invalid("%d GoLog lines in the phone's buffer are missing from the stream", n)
	}
}

// netdevSampler returns startNetdev's loop. Each argument is a literal or a
// shell variable; iface is a regular expression.
func netdevSampler(samples, iface, uid string) string {
	return fmt.Sprintf(`i=0; while [ $i -lt %s ]; do u=$(cat /proc/net/udp /proc/net/udp6) || u=-; t=$(date +%%s.%%N); l=$(grep -E "^ *(%s|wlan0|tun0):" /proc/net/dev) && echo "T $t" && echo "$l" && if [ "$u" != - ]; then echo U; echo "$u" | grep " %s " | sed 's/^/U /'; fi; sleep 2; i=$((i+1)); done`, samples, iface, uid)
}

// stream copies a long-running adb command's output to a file.
type stream struct {
	cancel context.CancelFunc
	done   chan struct{}
	mu     sync.Mutex
	stats  streamStats
	check  func(*streamStats)
}

func (s *stream) stop() streamStats {
	s.cancel()
	<-s.done
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.check != nil {
		s.check(&s.stats)
	}
	return s.stats
}

var logcatTime = regexp.MustCompile(`^(\d\d-\d\d \d\d:\d\d:\d\d\.\d{3})\s`)

// startLogcat streams the phone's logcat to path for the whole run, because
// the phone's buffer can't hold an hour of Lantern's logs. If adb drops the
// stream it resumes from the last line's time; the overlap duplicates lines,
// which the analysis drops from golog.txt.
func startLogcat(ctx context.Context, d *device, path string) *stream {
	ctx, cancel := context.WithCancel(ctx)
	s := &stream{cancel: cancel, done: make(chan struct{})}
	seen := map[string]bool{}
	received := ""
	go func() {
		defer close(s.done)
		f, err := os.Create(path)
		if err != nil {
			s.fail(err)
			return
		}
		defer f.Close()
		w := bufio.NewWriter(f)
		defer w.Flush()
		last := ""
		for attempt := 0; ; attempt++ {
			args := []string{"logcat", "-v", "threadtime"}
			if last != "" {
				args = append(args, "-T", "'"+last+"'")
			}
			cmd := d.command(ctx, args...)
			out, err := cmd.StdoutPipe()
			if err == nil {
				err = cmd.Start()
			}
			if err == nil {
				sc := bufio.NewScanner(out)
				sc.Buffer(make([]byte, 1<<20), 1<<20)
				for sc.Scan() {
					line := sc.Text()
					m := logcatTime.FindStringSubmatch(line)
					s.mu.Lock()
					if m != nil {
						last = m[1]
						received = last
					}
					if strings.Contains(line, " GoLog ") {
						seen[line] = true
					}
					s.mu.Unlock()
					w.WriteString(line)
					w.WriteByte('\n')
				}
				err = cmd.Wait()
			}
			if ctx.Err() != nil {
				return
			}
			s.mu.Lock()
			s.stats.Restarts++
			s.stats.LastError = fmt.Sprint(err)
			s.mu.Unlock()
			if attempt >= 20 {
				s.fail(fmt.Errorf("gave up after %d restarts: %v", attempt, err))
				return
			}
			time.Sleep(time.Second)
		}
	}()
	s.check = func(st *streamStats) {
		out, err := d.shell(context.Background(), "logcat -d -v threadtime -s GoLog")
		if err != nil {
			st.LastError = err.Error()
			return
		}
		st.CheckedAgainstBuffer, st.MissingFromStream = missingFromStream(out, seen, received)
	}
	return s
}

// missingFromStream compares the phone's GoLog buffer with the lines the
// stream received. Only lines logged before the stream's last line are
// checked: later ones were still in transit when the stream stopped.
// Timestamps carry no year, so a stream that ends just after New Year checks
// fewer lines.
func missingFromStream(buffer string, seen map[string]bool, last string) (checked, missing int) {
	for _, l := range strings.Split(buffer, "\n") {
		m := logcatTime.FindStringSubmatch(l)
		if m == nil || m[1] >= last || !strings.Contains(l, " GoLog ") {
			continue
		}
		checked++
		if !seen[l] {
			missing++
		}
	}
	return checked, missing
}

func (s *stream) fail(err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.stats.EndedEarly = true
	s.stats.LastError = err.Error()
}

// startNetdev samples /proc/net/dev for the measured interface, wlan0 and
// tun0, and uid's rows of /proc/net/udp and /proc/net/udp6, every 2 s on the
// phone, so host scheduling can't skew the spacing. It reads the socket
// tables just before the counters, so every socket a sample lists existed
// before the sample's time, and a sample whose tables can't both be read
// lists no sockets rather than an empty list.
func startNetdev(ctx context.Context, d *device, path, iface string, uid, samples int) *stream {
	ctx, cancel := context.WithCancel(ctx)
	s := &stream{cancel: cancel, done: make(chan struct{})}
	script := netdevSampler(strconv.Itoa(samples), regexp.QuoteMeta(iface), strconv.Itoa(uid))
	go func() {
		defer close(s.done)
		f, err := os.Create(path)
		if err != nil {
			s.fail(err)
			return
		}
		defer f.Close()
		cmd := d.command(ctx, "shell", script)
		cmd.Stdout = f
		err = cmd.Run()
		if ctx.Err() == nil {
			s.fail(fmt.Errorf("sampler exited before the run ended: %v", err))
		}
	}()
	return s
}
