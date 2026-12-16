package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

const defaultAnalyzePackage = "org.getlantern.lantern"

const (
	screenOnLimit             = 5 * time.Second
	batterystatsWindowMarginS = 120
	nonLTETimeLimit           = 30 * time.Second
	netdevGapLimit            = 10 * time.Second
)

type analyzeOptions struct {
	pkg     string
	uid     int
	iface   string
	network string
}

type analysisMeta struct {
	Package        string              `json:"package"`
	UID            int                 `json:"uid"`
	CellInterface  string              `json:"cell_iface"`
	Network        string              `json:"network"`
	Valid          *bool               `json:"valid"`
	InvalidReasons []string            `json:"invalid_reasons"`
	LogcatStream   *logcatStreamStatus `json:"logcat_stream"`
	Build          *struct {
		LogLevel string `json:"log_level"`
	} `json:"build"`
}

type analysisWindow struct {
	Start     time.Time `json:"start_time"`
	End       time.Time `json:"end_time"`
	DurationS float64   `json:"duration_s"`
	Package   string    `json:"package"`
	UID       int       `json:"uid"`
	CellIface string    `json:"cell_iface"`
	Network   string    `json:"network"`
}

// link names the measured network in messages.
func (w analysisWindow) link() string {
	if w.Network == networkWifi {
		return "Wi-Fi"
	}
	return "cellular"
}

type connectionCount struct {
	Network  string `json:"network"`
	Protocol string `json:"protocol"`
	Count    int    `json:"count"`
}

type analysisMetrics struct {
	MobileBytes            *int64   `json:"lantern_mobile_bytes"`
	MobileMBPerHour        *float64 `json:"lantern_mobile_mb_per_hour"`
	WiFiBytes              *int64   `json:"lantern_wifi_bytes"`
	WiFiMBPerHour          *float64 `json:"lantern_wifi_mb_per_hour"`
	APIProbeDials          int      `json:"api_iantem_io_probe_dials"`
	APIProbeDialsPerHour   float64  `json:"api_iantem_io_probe_dials_per_hour"`
	ProbeDials             int      `json:"probe_dials"`
	ProbeDialsPerHour      float64  `json:"probe_dials_per_hour"`
	ProbeCycleCount        int      `json:"probe_cycle_count"`
	ConfigFetchCount       int      `json:"config_fetch_count"`
	UserMessageFetchCount  int      `json:"user_message_fetch_count"`
	DatacapEventCount      int      `json:"datacap_event_count"`
	ControlConnectionCount int      `json:"control_connection_count"`
	// AppConnectionOpenS is, per protocol, the window seconds with at least one
	// app connection open. It is nil without TRACE lines in the window: below
	// trace, sing-box logs no close that ends in a closed or canceled error.
	AppConnectionOpenS map[string]float64 `json:"app_connection_open_s"`
	// ProbeUDPSocketCount and the four fields after it cover Lantern's UDP
	// sockets that existed in the window, split by whether they opened during
	// a probe cycle. They are nil when no sample in the window listed sockets,
	// as in runs from before the sampler listed them. A socket's span, for open
	// seconds and the longest, runs from its first to its last sighting,
	// clipped to the window.
	ProbeUDPSocketCount           *int     `json:"probe_udp_socket_count"`
	ProbeUDPSocketOpenS           *float64 `json:"probe_udp_socket_open_s"`
	LongestProbeUDPSocketS        *float64 `json:"longest_probe_udp_socket_s"`
	OtherUDPSocketCount           *int     `json:"other_udp_socket_count"`
	OtherUDPSocketOpenS           *float64 `json:"other_udp_socket_open_s"`
	ContextSwitches               *int64   `json:"context_switches"`
	VoluntaryContextSwitches      *int64   `json:"voluntary_context_switches"`
	ContextSwitchesPerS           *float64 `json:"context_switches_per_s"`
	VoluntaryContextSwitchesPerS  *float64 `json:"voluntary_context_switches_per_s"`
	CPURuntimeNS                  *int64   `json:"cpu_runtime_ns"`
	CPUSecondsPerHour             *float64 `json:"cpu_s_per_hour"`
	BatterystatsCPUUserS          *float64 `json:"batterystats_cpu_user_s"`
	BatterystatsCPUSystemS        *float64 `json:"batterystats_cpu_system_s"`
	BatterystatsCPUSecondsPerHour *float64 `json:"batterystats_cpu_s_per_hour"`
	RadioOnS                      *float64 `json:"cellular_kernel_active_s"`
	RadioOnPercent                *float64 `json:"cellular_kernel_active_percent"`
	LongestRadioOnS               *float64 `json:"longest_radio_on_s"`
	LongestSilenceS               *float64 `json:"longest_cellular_silence_s"`
	EstimatedDrainMAh             *float64 `json:"estimated_drain_mah"`
	EstimatedDrainMAhPerHour      *float64 `json:"estimated_drain_mah_per_hour"`
	// AppConnectionCounts spans the window start to the end of the log capture,
	// as the summary shows; WindowAppConnectionCounts stops at the window end.
	AppConnectionCounts       []connectionCount `json:"app_connection_counts"`
	WindowAppConnectionCounts []connectionCount `json:"window_app_connection_counts"`
}

type analysisRules struct {
	ScreenOnLimitS            float64 `json:"screen_on_limit_s"`
	BatterystatsWindowMarginS int     `json:"batterystats_window_margin_s"`
	NonLTETimeLimitS          float64 `json:"non_lte_time_limit_s"`
	NetdevGapLimitS           float64 `json:"netdev_gap_limit_s"`
	ThreadAccounting          string  `json:"thread_accounting"`
}

type analysis struct {
	Meta                  json.RawMessage  `json:"-"`
	Valid                 bool             `json:"valid"`
	InvalidReasons        []string         `json:"invalid_reasons"`
	Window                analysisWindow   `json:"window"`
	BatterystatsWindowS   *float64         `json:"batterystats_window_s"`
	BatterystatsStartUnix *float64         `json:"batterystats_start_unix"`
	NetdevLargestGapS     *float64         `json:"netdev_largest_gap_s"`
	Metrics               analysisMetrics  `json:"metrics"`
	Rules                 analysisRules    `json:"rules"`
	AppConnections        []appConnection  `json:"app_connections"`
	Carriers              []carrierSegment `json:"carriers"`
	Probing               []analysisEvent  `json:"probing"`
	ConfigFetches         []analysisEvent  `json:"config_fetches"`
	ProbeCycles           []probeCycle     `json:"probe_cycles"`
	ProbeCycleCount       int              `json:"probe_cycle_count"`
	// UDPSockets lists Lantern's UDP sockets through the whole capture. It is
	// nil when netdev.txt has no socket lists, and empty when its lists hold
	// none of Lantern's. RadioSource says where radio-on time comes from:
	// batterystats on cellular, a model over the traffic samples on Wi-Fi.
	UDPSockets  []udpSocket      `json:"udp_sockets"`
	Attribution radioAttribution `json:"attribution"`
	RadioSource string           `json:"radio_source"`
	Logcat      logcatHealth     `json:"logcat"`
	// LogLevel is the level the build set, empty when the build left the app's
	// level or meta.json has no build record.
	LogLevel        string         `json:"log_level"`
	GoLogDebugLines int            `json:"golog_debug_lines"`
	GoLogTraceLines int            `json:"golog_trace_lines"`
	TopThreads      []threadMetric `json:"top_threads"`
	Warnings        []string       `json:"warnings"`
}

func cmdAnalyze(args []string) error {
	flags := flag.NewFlagSet("analyze", flag.ContinueOnError)
	dir := flags.String("run", "", "run directory")
	pkg := flags.String("package", "", "Lantern package override")
	uid := flags.Int("uid", 0, "Lantern UID override")
	iface := flags.String("iface", "", "measured interface override")
	network := flags.String("network", "", "network override: cellular or wifi")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *dir == "" || flags.NArg() != 0 || *uid < 0 || (*network != "" && *network != networkCellular && *network != networkWifi) {
		return fmt.Errorf("usage: androidbatt analyze -run DIR [-package P] [-uid N] [-iface NAME] [-network cellular|wifi]")
	}
	result, err := analyzeRun(*dir, analyzeOptions{pkg: *pkg, uid: *uid, iface: *iface, network: *network})
	if err != nil {
		return err
	}
	_, err = fmt.Print(result.summaryText(isTerminal(os.Stdout) && os.Getenv("NO_COLOR") == ""))
	return err
}

func analyzeRun(dir string, opts analyzeOptions) (*analysis, error) {
	start, err := readAnalysisTime(dir, "t.start")
	if err != nil {
		return nil, err
	}
	end, err := readAnalysisTime(dir, "t.end")
	if err != nil {
		return nil, err
	}
	if !end.After(start) {
		return nil, fmt.Errorf("t.end must be after t.start")
	}
	result := &analysis{
		Window: analysisWindow{Start: start, End: end, DurationS: end.Sub(start).Seconds()},
		Rules: analysisRules{
			ScreenOnLimitS: screenOnLimit.Seconds(), BatterystatsWindowMarginS: batterystatsWindowMarginS,
			NonLTETimeLimitS: nonLTETimeLimit.Seconds(), NetdevGapLimitS: netdevGapLimit.Seconds(),
			ThreadAccounting: "Only threads present in the end snapshot contribute. Match thread start ticks when available in both snapshots. Otherwise, a changed name or decreased counter indicates reuse.",
		},
		Probing: []analysisEvent{}, ConfigFetches: []analysisEvent{}, TopThreads: []threadMetric{},
		Warnings: []string{}, InvalidReasons: []string{}, AppConnections: []appConnection{},
	}
	files := make(map[string]string)
	for _, name := range []string{
		"meta.json", "bs.checkin", "bs.txt", "threads.start", "threads.end",
		"netdev.txt", "logcat.txt", "golog.txt", "pid.start", "pid.end",
	} {
		raw, err := os.ReadFile(filepath.Join(dir, name))
		if errors.Is(err, os.ErrNotExist) {
			switch name {
			case "meta.json", "golog.txt":
			default:
				result.Warnings = append(result.Warnings, name+" is missing")
			}
			continue
		}
		if err != nil {
			return nil, err
		}
		files[name] = string(raw)
	}

	var meta analysisMeta
	if raw, ok := files["meta.json"]; ok {
		result.Meta = json.RawMessage(raw)
		if err := json.Unmarshal(result.Meta, &meta); err != nil {
			return nil, fmt.Errorf("meta.json: %w", err)
		}
	}
	result.Window.Package = firstAnalysisValue(opts.pkg, meta.Package, defaultAnalyzePackage)
	result.Window.Network = firstAnalysisValue(opts.network, meta.Network, networkCellular)
	wifi := result.Window.Network == networkWifi
	uid := opts.uid
	if uid == 0 {
		uid = max(meta.UID, 0)
	}
	stats := parseBatteryCheckin(files["bs.checkin"], result.Window.Package, uid)
	result.Window.UID = stats.uid
	// Batterystats tracks the cellular radio; a Wi-Fi run models it below.
	var history batteryHistory
	result.RadioSource = "batterystats"
	if !wifi {
		history = parseBatteryHistory(files["bs.txt"])
	}
	result.setBatteryMetrics(stats, history)
	result.checkBatteryWindow(stats, files["bs.txt"])
	result.setThreadMetrics(files["threads.start"], files["threads.end"])

	startPID := strings.TrimSpace(files["pid.start"])
	endPID := strings.TrimSpace(files["pid.end"])
	if startPID != "" && endPID != "" && startPID != endPID {
		result.InvalidReasons = append(result.InvalidReasons, fmt.Sprintf("Lantern's pid changed from %q to %q", startPID, endPID))
	}

	snapshots := parseNetdev(files["netdev.txt"])
	result.Window.CellIface = firstAnalysisValue(opts.iface, meta.CellInterface)
	if result.Window.CellIface == "" && wifi {
		result.Window.CellIface = "wlan0"
	}
	if result.Window.CellIface == "" {
		result.Window.CellIface = inferCellInterface(snapshots)
	}
	deltas := netdevDeltas(snapshots, result.Window.CellIface)
	result.setNetdevMetrics(snapshots, deltas)
	if !wifi && wifiPacketsIncreased(snapshots, start, end) {
		result.InvalidReasons = append(result.InvalidReasons, "wlan0 carried traffic during the window")
	}

	logcat := files["logcat.txt"]
	golog, existingGoLog := files["golog.txt"]
	if !existingGoLog {
		golog = extractGoLog(logcat)
	}
	logs := parseGoLog(golog)
	offset, offsetKnown := derivePhoneUTCOffset(logs)
	if !offsetKnown && existingGoLog {
		offset, offsetKnown = derivePhoneUTCOffset(parseGoLog(extractGoLog(logcat)))
	}
	pids := make(map[string]bool)
	for _, snapshot := range []string{startPID, endPID} {
		for _, pid := range strings.Fields(snapshot) {
			if value, err := strconv.Atoi(pid); err == nil && value > 0 {
				pids[pid] = true
			}
		}
	}
	result.Logcat = checkLogcat(logcat, len(logs), start, end, offset, offsetKnown, pids, meta.LogcatStream)
	result.Valid = (meta.Valid == nil || *meta.Valid) && len(result.Logcat.Gaps) == 0 && len(result.InvalidReasons) == 0
	for _, reason := range meta.InvalidReasons {
		if !slices.Contains(result.InvalidReasons, reason) {
			result.InvalidReasons = append(result.InvalidReasons, reason)
		}
	}
	if meta.Valid != nil && !*meta.Valid && len(meta.InvalidReasons) == 0 {
		result.InvalidReasons = append(result.InvalidReasons, "meta.json marks the run invalid")
	}
	result.InvalidReasons = append(result.InvalidReasons, result.Logcat.Gaps...)
	if len(logs) == 0 {
		result.Warnings = append(result.Warnings, "no GoLog lines available")
	}

	if meta.Build != nil {
		result.LogLevel = meta.Build.LogLevel
	}
	result.countGoLogLevels(logs, pids, start, end)
	connections, events, apiDials := parseGoLogActivity(logs, start, offset, offsetKnown, pids)
	result.setActivityMetrics(connections, events, apiDials)
	result.ProbeCycles = groupProbeCycles(events)
	result.ProbeCycleCount = result.Metrics.ProbeCycleCount
	result.UDPSockets = udpSockets(snapshots, result.Window.UID, result.ProbeCycles)
	result.setUDPSocketMetrics(udpListedInWindow(snapshots, start, end))
	if wifi {
		history = modelRadioHistory(deltas, start, end, offset)
		result.RadioSource = fmt.Sprintf("modelled: the LTE radio is taken as on for %s after each Wi-Fi sample with packets", radioTail)
		result.setRadioMetrics(history)
	}
	result.Attribution = attributeRadio(history, offset, offsetKnown || wifi, deltas, events, connections, result.Window, result.ProbeCycles, result.UDPSockets)
	result.Attribution.setUIDRadioActivity(stats, result.Metrics.RadioOnS)
	result.Attribution.Verdict = radioVerdict(result.Attribution, result.Metrics.RadioOnPercent)
	if !offsetKnown {
		result.Attribution.PhoneUTCOffsetS = nil
	}
	if result.Attribution.HistoryReset == nil {
		result.Warnings = append(result.Warnings, "could not align batterystats history to UTC")
	}
	if !existingGoLog {
		if _, ok := files["logcat.txt"]; ok {
			if err := writeAnalysisFile(dir, "golog.txt", []byte(golog)); err != nil {
				return nil, err
			}
		}
	}
	if err := result.writeOutputs(dir, events); err != nil {
		return nil, err
	}
	return result, nil
}

func firstAnalysisValue(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}

func readAnalysisTime(dir, name string) (time.Time, error) {
	path := filepath.Join(dir, name)
	raw, err := os.ReadFile(path)
	if err != nil {
		return time.Time{}, err
	}
	unix, err := strconv.ParseInt(strings.TrimSpace(string(raw)), 10, 64)
	if err != nil {
		return time.Time{}, fmt.Errorf("%s: %w", path, err)
	}
	return time.Unix(unix, 0).UTC(), nil
}

func inAnalysisWindow(at, start, end time.Time) bool {
	return !at.Before(start) && at.Before(end)
}

func (a *analysis) setThreadMetrics(start, end string) {
	first, last := parseBatteryThreads(start), parseBatteryThreads(end)
	startComplete, endComplete := hasCompleteBatteryThread(first), hasCompleteBatteryThread(last)
	if !startComplete {
		a.InvalidReasons = append(a.InvalidReasons, "threads.start has no complete thread rows")
	}
	if !endComplete {
		a.InvalidReasons = append(a.InvalidReasons, "threads.end has no complete thread rows")
	}
	if !startComplete || !endComplete {
		return
	}
	totals, top := compareBatteryThreads(first, last, a.Window.DurationS)
	a.TopThreads = top
	m := &a.Metrics
	m.ContextSwitches = new(totals.voluntary + totals.involuntary)
	m.VoluntaryContextSwitches = &totals.voluntary
	m.ContextSwitchesPerS = new(float64(*m.ContextSwitches) / a.Window.DurationS)
	m.VoluntaryContextSwitchesPerS = new(float64(totals.voluntary) / a.Window.DurationS)
	m.CPURuntimeNS = &totals.runtimeNS
	m.CPUSecondsPerHour = new(float64(totals.runtimeNS) / 1e9 * 3600 / a.Window.DurationS)
}

func (a *analysis) setNetdevMetrics(snapshots []netdevSnapshot, deltas []netdevDelta) {
	start, end := a.Window.Start, a.Window.End
	a.checkNetdevCoverage(snapshots)
	for _, gap := range missingTunnelSamples(snapshots, start, end) {
		a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("tun0 missing from netdev samples from %s through %s",
			gap.first.Format(time.RFC3339Nano), gap.last.Format(time.RFC3339Nano)))
	}
	first := netdevIndexAt(deltas, start)
	if first == len(deltas) || !deltas[first].at.Before(end) {
		a.InvalidReasons = append(a.InvalidReasons, "no usable "+a.Window.link()+" netdev deltas in window")
		return
	}
	a.Metrics.LongestSilenceS = longestCellSilence(deltas, start, end)
	if a.Metrics.LongestSilenceS == nil {
		a.Warnings = append(a.Warnings, "fewer than two active "+a.Window.link()+" samples in window")
	}
}

func (a *analysis) checkNetdevCoverage(snapshots []netdevSnapshot) {
	start, end := a.Window.Start, a.Window.End
	var first, last time.Time
	var largest time.Duration
	var count int
	for _, snapshot := range snapshots {
		if snapshot.at.After(end) {
			break
		}
		if _, ok := snapshot.interfaces[a.Window.CellIface]; !ok || snapshot.at.Before(start) {
			continue
		}
		if count == 0 {
			first = snapshot.at
		} else {
			largest = max(largest, snapshot.at.Sub(last))
		}
		last = snapshot.at
		count++
	}
	if count == 0 {
		return
	}
	if count > 1 {
		a.NetdevLargestGapS = new(largest.Seconds())
	}
	if largest > netdevGapLimit {
		a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("netdev sample gap of %s exceeds %s", largest, netdevGapLimit))
	}
	if delay := first.Sub(start); delay > netdevGapLimit {
		a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("first netdev sample is %s after t.start (limit %s)", delay, netdevGapLimit))
	}
	if delay := end.Sub(last); delay > netdevGapLimit {
		a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("last netdev sample is %s before t.end (limit %s)", delay, netdevGapLimit))
	}
}

func (a *analysis) checkBatteryWindow(stats batteryCheckin, raw string) {
	a.BatterystatsWindowS = stats.windowS
	if !stats.hasUIDStats {
		a.InvalidReasons = append(a.InvalidReasons, "bs.checkin has no statistics for Lantern's UID")
	}
	if stats.windowS == nil {
		a.InvalidReasons = append(a.InvalidReasons, "bs.checkin has no usable battery (bt) row")
	} else {
		if difference := math.Abs(*stats.windowS - a.Window.DurationS); difference > batterystatsWindowMarginS {
			a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("bs.checkin on-battery time %.3f s differs from the %.0f s window by %.3f s (limit %d s)",
				*stats.windowS, a.Window.DurationS, difference, batterystatsWindowMarginS))
		}
	}
	if stats.startClockMS != nil {
		a.BatterystatsStartUnix = new(float64(*stats.startClockMS) / 1000)
		if difference := time.UnixMilli(*stats.startClockMS).Sub(a.Window.Start).Abs(); difference > batterystatsWindowMarginS*time.Second {
			a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("bs.checkin start clock differs from t.start by %.3f s (limit %d s)",
				difference.Seconds(), batterystatsWindowMarginS))
		}
	}
	conditions := parseBatteryConditions(raw)
	if conditions.screenOn == nil && !conditions.hasCellularActive {
		a.InvalidReasons = append(a.InvalidReasons, "bs.txt has no usable since-reset statistics")
	}
	if conditions.screenOn != nil && *conditions.screenOn > screenOnLimit {
		a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("bs.txt reports %.3f s of screen-on time since reset (limit %.0f s)", conditions.screenOn.Seconds(), screenOnLimit.Seconds()))
	}
	var exceeded []string
	for _, network := range conditions.nonLTE {
		if network.duration > nonLTETimeLimit && a.Window.Network != networkWifi {
			exceeded = append(exceeded, fmt.Sprintf("%s %.3f s", network.name, network.duration.Seconds()))
		}
	}
	if len(exceeded) > 0 {
		a.InvalidReasons = append(a.InvalidReasons, fmt.Sprintf("bs.txt reports non-LTE data connection time above %.0f s since reset (%s)",
			nonLTETimeLimit.Seconds(), strings.Join(exceeded, ", ")))
	}
}

func (a *analysis) setRadioMetrics(history batteryHistory) {
	m := &a.Metrics
	m.RadioOnS, m.RadioOnPercent = history.active, history.percent
	if m.RadioOnPercent == nil && m.RadioOnS != nil {
		m.RadioOnPercent = new(*m.RadioOnS * 100 / a.Window.DurationS)
	}
	if !history.reset.IsZero() || len(history.stretches) > 0 {
		var longest time.Duration
		for _, span := range history.stretches {
			longest = max(longest, span.end-span.start)
		}
		m.LongestRadioOnS = new(longest.Seconds())
	}
}

func (a *analysis) setBatteryMetrics(stats batteryCheckin, history batteryHistory) {
	m := &a.Metrics
	hourly := 3600 / a.Window.DurationS
	m.MobileBytes, m.WiFiBytes = stats.mobileBytes, stats.wifiBytes
	if stats.mobileBytes != nil {
		m.MobileMBPerHour = new(float64(*stats.mobileBytes) / 1e6 * hourly)
	}
	if stats.wifiBytes != nil {
		m.WiFiMBPerHour = new(float64(*stats.wifiBytes) / 1e6 * hourly)
	}
	if stats.cpuUserMS != nil {
		m.BatterystatsCPUUserS = new(float64(*stats.cpuUserMS) / 1000)
	}
	if stats.cpuSystemMS != nil {
		m.BatterystatsCPUSystemS = new(float64(*stats.cpuSystemMS) / 1000)
	}
	if m.BatterystatsCPUUserS != nil && m.BatterystatsCPUSystemS != nil {
		m.BatterystatsCPUSecondsPerHour = new((*m.BatterystatsCPUUserS + *m.BatterystatsCPUSystemS) * hourly)
	}
	m.EstimatedDrainMAh = stats.drainMAh
	if stats.drainMAh != nil {
		m.EstimatedDrainMAhPerHour = new(*stats.drainMAh * hourly)
	}
	a.setRadioMetrics(history)
	for _, missing := range []struct {
		unavailable bool
		warning     string
	}{
		{stats.uid == 0, "Lantern UID unavailable"},
		{stats.mobileBytes == nil || stats.wifiBytes == nil, "Lantern traffic missing from bs.checkin"},
		{m.BatterystatsCPUSecondsPerHour == nil, "Lantern CPU missing from bs.checkin"},
		{m.EstimatedDrainMAh == nil, "Lantern estimated drain missing from bs.checkin"},
		{m.RadioOnS == nil && a.Window.Network != networkWifi, "cellular kernel active duration missing from bs.txt"},
	} {
		if missing.unavailable {
			a.Warnings = append(a.Warnings, missing.warning)
		}
	}
}

func (a *analysis) setActivityMetrics(connections []appConnection, events []analysisEvent, apiDials []time.Time) {
	for _, at := range apiDials {
		if inAnalysisWindow(at, a.Window.Start, a.Window.End) {
			a.Metrics.APIProbeDials++
		}
	}
	var windowProbeDials []analysisEvent
	for _, event := range events {
		inWindow := inAnalysisWindow(event.Time, a.Window.Start, a.Window.End)
		switch event.Kind {
		case "probe_dial":
			if inWindow {
				windowProbeDials = append(windowProbeDials, event)
			}
		case "config_fetch":
			a.ConfigFetches = append(a.ConfigFetches, event)
			if inWindow {
				a.Metrics.ConfigFetchCount++
			}
		case "probing_started", "probing_stopped":
			a.Probing = append(a.Probing, event)
		case "user_message_fetch":
			if inWindow {
				a.Metrics.UserMessageFetchCount++
			}
		case "datacap":
			if inWindow {
				a.Metrics.DatacapEventCount++
			}
		case "control_connection":
			if inWindow {
				a.Metrics.ControlConnectionCount++
			}
		}
	}
	a.Metrics.ProbeDials = len(windowProbeDials)
	a.Metrics.ProbeCycleCount = len(groupProbeCycles(windowProbeDials))
	a.Metrics.APIProbeDialsPerHour = float64(a.Metrics.APIProbeDials) * 3600 / a.Window.DurationS
	a.Metrics.ProbeDialsPerHour = float64(a.Metrics.ProbeDials) * 3600 / a.Window.DurationS
	a.AppConnections = connections
	a.Carriers = groupCarriers(connections)
	var fromStart, inWindow []appConnection
	for _, conn := range connections {
		if conn.Time.Before(a.Window.Start) {
			continue
		}
		fromStart = append(fromStart, conn)
		if conn.Time.Before(a.Window.End) {
			inWindow = append(inWindow, conn)
		}
	}
	if a.GoLogTraceLines > 0 {
		a.Metrics.AppConnectionOpenS = appConnectionOpenSeconds(connections, a.Window.Start, a.Window.End)
	}
	a.Metrics.AppConnectionCounts = countAppConnections(fromStart)
	a.Metrics.WindowAppConnectionCounts = countAppConnections(inWindow)
}

// setUDPSocketMetrics leaves the socket metrics nil unless listed, which
// reports whether a sample in the window listed sockets.
func (a *analysis) setUDPSocketMetrics(listed bool) {
	if a.UDPSockets == nil {
		return
	}
	if !listed {
		a.Warnings = append(a.Warnings, "no sample in the window could list UDP sockets")
		return
	}
	var probeCount, otherCount int
	var probe, other []timeSpan
	var longest time.Duration
	for _, s := range a.UDPSockets {
		if !s.FirstSeen.Before(a.Window.End) || s.LastSeen.Before(a.Window.Start) {
			continue
		}
		from, to := s.FirstSeen, s.LastSeen
		if from.Before(a.Window.Start) {
			from = a.Window.Start
		}
		if to.After(a.Window.End) {
			to = a.Window.End
		}
		if s.ProbeCycle {
			probeCount++
			probe = append(probe, timeSpan{from, to})
			longest = max(longest, to.Sub(from))
		} else {
			otherCount++
			other = append(other, timeSpan{from, to})
		}
	}
	probeS, otherS, longestS := unionSeconds(probe), unionSeconds(other), longest.Seconds()
	a.Metrics.ProbeUDPSocketCount, a.Metrics.OtherUDPSocketCount = &probeCount, &otherCount
	a.Metrics.ProbeUDPSocketOpenS, a.Metrics.OtherUDPSocketOpenS = &probeS, &otherS
	a.Metrics.LongestProbeUDPSocketS = &longestS
}

func udpListedInWindow(snapshots []netdevSnapshot, start, end time.Time) bool {
	for _, s := range snapshots {
		if s.udpSampled && inAnalysisWindow(s.at, start, end) {
			return true
		}
	}
	return false
}

// countGoLogLevels counts Lantern's DEBUG and TRACE lines in the window and
// warns when they don't match the level the build set. Without PIDs it counts
// every process's lines.
func (a *analysis) countGoLogLevels(logs []goLogLine, pids map[string]bool, start, end time.Time) {
	var lantern int
	for _, entry := range logs {
		if (len(pids) > 0 && !pids[entry.pid]) || !inAnalysisWindow(entry.at, start, end) {
			continue
		}
		lantern++
		switch goLogLevel(entry.message) {
		case "DEBUG":
			a.GoLogDebugLines++
		case "TRACE":
			a.GoLogTraceLines++
		}
	}
	if lantern == 0 || a.LogLevel == "" {
		return
	}
	var missing, unexpected []string
	if (a.LogLevel == "debug" || a.LogLevel == "trace") && a.GoLogDebugLines == 0 {
		missing = append(missing, "DEBUG")
	}
	if a.LogLevel == "trace" && a.GoLogTraceLines == 0 {
		missing = append(missing, "TRACE")
	}
	if a.LogLevel != "debug" && a.LogLevel != "trace" && a.GoLogDebugLines > 0 {
		unexpected = append(unexpected, "DEBUG")
	}
	if a.LogLevel != "trace" && a.GoLogTraceLines > 0 {
		unexpected = append(unexpected, "TRACE")
	}
	if len(missing) > 0 {
		a.Warnings = append(a.Warnings, "the build sets log level "+a.LogLevel+" but Lantern's GoLog has no "+strings.Join(missing, " or ")+" lines in the window, so events logged at that level are missing")
	}
	if len(unexpected) > 0 {
		a.Warnings = append(a.Warnings, "the build sets log level "+a.LogLevel+" but Lantern's GoLog has "+strings.Join(unexpected, " and ")+" lines in the window; the app ran at another level, which changes its CPU and log volume")
	}
}
