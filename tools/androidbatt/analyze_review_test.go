package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func analyzeReviewRun(t *testing.T, overrides map[string]string) *analysis {
	t.Helper()
	dir := t.TempDir()
	files := map[string]string{
		"t.start": "1767238200", "t.end": "1767238220", "pid.start": "42", "pid.end": "42",
	}
	for name, fixture := range map[string]string{
		"bs.txt": "history.txt", "bs.checkin": "checkin.csv", "logcat.txt": "logcat.txt",
		"netdev.txt":    "review.netdev",
		"threads.start": "threads.start", "threads.end": "threads.end",
	} {
		files[name] = analyzeFixture(t, fixture)
	}
	for name, raw := range overrides {
		files[name] = raw
	}
	for name, raw := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(raw), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	a, err := analyzeRun(dir, analyzeOptions{pkg: "com.example.lantern"})
	if err != nil {
		t.Fatal(err)
	}
	return a
}

func TestScreenOnInvalidatesWindow(t *testing.T) {
	raw := strings.Split(analyzeFixture(t, "review-battery.txt"), "  Cellular Statistics:")[0]
	for _, test := range []struct {
		duration string
		valid    bool
	}{
		{"5s 1ms", false},
		{"5s", true},
	} {
		t.Run(test.duration, func(t *testing.T) {
			a := analyzeReviewRun(t, map[string]string{"bs.txt": strings.Replace(raw, "5s 1ms", test.duration, 1)})
			if a.Valid != test.valid || (!test.valid && !strings.Contains(strings.Join(a.InvalidReasons, " "), "5.001 s of screen-on time")) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
			if a.Rules.ScreenOnLimitS != 5 {
				t.Fatalf("published screen-on limit = %g s", a.Rules.ScreenOnLimitS)
			}
		})
	}
}

func TestTunnelGapInvalidatesAndLeavesAttributionUnknown(t *testing.T) {
	raw := analyzeFixture(t, "review.netdev")
	blocks := strings.Split(raw, "\nT ")
	for i, block := range blocks {
		if strings.HasPrefix(block, "1767238204.") || strings.HasPrefix(block, "1767238206.") {
			blocks[i], _, _ = strings.Cut(block, "\n tun0:")
		}
	}
	raw = strings.Join(blocks, "\nT ")
	a := analyzeReviewRun(t, map[string]string{"netdev.txt": raw})
	want := []string{"tun0 missing from netdev samples from 2026-01-01T03:30:04Z through 2026-01-01T03:30:06Z"}
	if a.Valid || !slices.Equal(a.InvalidReasons, want) {
		t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
	}
	deltas := netdevDeltas(parseNetdev(raw), "cell0")
	events := []analysisEvent{{Time: a.Window.Start.Add(6 * time.Second), Kind: "probe_dial"}}
	samples := classifyRadioSamples(deltas, events, groupProbeCycles(events), nil)
	for _, second := range []int{4, 6, 8} {
		idx := netdevIndexAt(deltas, a.Window.Start.Add(time.Duration(second)*time.Second))
		if deltas[idx].tunKnown || radioSampleClass(deltas[idx]) != "unknown" || samples[idx].cause != radioUnexplained {
			t.Fatalf("sample at +%ds should be unknown even during a probe cycle: %+v", second, samples[idx])
		}
	}
}

func TestMissingCollectorsInvalidateAndLeaveMetricsNull(t *testing.T) {
	raw := analyzeFixture(t, "review.netdev")
	beforeWindow := strings.NewReplacer("1767238198", "1767238098", "17672382", "17672381").Replace(raw)
	for _, test := range []struct {
		file, raw, reason string
		keys              []string
	}{
		{"netdev.txt", "", "no usable cellular netdev deltas in window", []string{"longest_cellular_silence_s"}},
		{"netdev.txt", beforeWindow, "no usable cellular netdev deltas in window", []string{"longest_cellular_silence_s"}},
		{"threads.start", "10|partial|1||\n", "threads.start has no complete thread rows", []string{
			"context_switches", "voluntary_context_switches", "context_switches_per_s", "voluntary_context_switches_per_s", "cpu_runtime_ns", "cpu_s_per_hour",
		}},
		{"threads.end", "10|partial|1||\n", "threads.end has no complete thread rows", []string{
			"context_switches", "voluntary_context_switches", "context_switches_per_s", "voluntary_context_switches_per_s", "cpu_runtime_ns", "cpu_s_per_hour",
		}},
	} {
		t.Run(test.file+"/"+test.raw[:min(len(test.raw), 4)], func(t *testing.T) {
			a := analyzeReviewRun(t, map[string]string{test.file: test.raw})
			if a.Valid || !slices.Equal(a.InvalidReasons, []string{test.reason}) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
			output, err := a.resultJSON()
			if err != nil {
				t.Fatal(err)
			}
			var report struct {
				Metrics map[string]json.RawMessage `json:"metrics"`
			}
			if err := json.Unmarshal(output, &report); err != nil {
				t.Fatal(err)
			}
			for _, key := range test.keys {
				if got := string(report.Metrics[key]); got != "null" {
					t.Errorf("%s = %q, want null", key, got)
				}
			}
		})
	}
}

func TestCheckinWindowUsesBatteryRealtimeAndIgnoresHistory(t *testing.T) {
	raw := analyzeFixture(t, "review-current.checkin")
	for _, test := range []struct {
		name, milliseconds string
		seconds            float64
		valid              bool
	}{
		{"current", "20000", 20, true},
		{"exact margin", "140000", 140, true},
		{"outside margin", "140001", 140.001, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			checkin := strings.Replace(raw, ",20000,17000,", ","+test.milliseconds+",17000,", 1)
			a := analyzeReviewRun(t, map[string]string{"bs.checkin": checkin})
			if a.Valid != test.valid || (!test.valid && !strings.Contains(strings.Join(a.InvalidReasons, " "), "120.001 s (limit 120 s)")) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
			if a.BatterystatsWindowS == nil || *a.BatterystatsWindowS != test.seconds || a.Rules.BatterystatsWindowMarginS != 120 {
				t.Fatalf("wrong checkin window or margin: %v, %+v", a.BatterystatsWindowS, a.Rules)
			}
			if a.Window.UID != 12345 || a.Metrics.MobileMBPerHour == nil || *a.Metrics.MobileMBPerHour != 2700 {
				t.Fatalf("wrong UID or rate over the measurement window: %+v, %+v", a.Window, a.Metrics)
			}
		})
	}
}

func TestCheckinStartClockRejectsStaleWindow(t *testing.T) {
	raw := analyzeFixture(t, "review-current.checkin")
	for _, tc := range []struct {
		clock, unix string
		valid       bool
	}{
		{"1767238200000", "1767238200", true},
		{"1767238080000", "1767238080", true},
		{"1767238079999", "1767238079.999", false},
		{"1767238320001", "1767238320.001", false},
		{"0", "null", true},
	} {
		t.Run(tc.clock, func(t *testing.T) {
			checkin := strings.Replace(raw, ",1767238200000,", ","+tc.clock+",", 1)
			a := analyzeReviewRun(t, map[string]string{"bs.checkin": checkin})
			if a.Valid != tc.valid || (!tc.valid && !strings.Contains(strings.Join(a.InvalidReasons, " "), "bs.checkin start clock")) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
			assertAnalysisJSONField(t, a, "batterystats_start_unix", tc.unix)
		})
	}
}

func TestMissingBatteryStatisticsInvalidate(t *testing.T) {
	checkin := analyzeFixture(t, "review-current.checkin")
	btRow := "9,0,l,bt,0,20000,17000,221000,18000,1767238200000,12000,11000\n"
	for _, tc := range []struct{ name, file, raw, reason string }{
		{"missing UID stats despite mapping", "bs.checkin", btRow + "9,0,i,uid,12345,com.example.lantern\n", "no statistics for Lantern's UID"},
		{"unparseable UID data", "bs.checkin", btRow + "9,12345,l,nt,invalid\n", "no statistics for Lantern's UID"},
		{"missing battery row", "bs.checkin", strings.Replace(checkin, btRow, "", 1), "no usable battery (bt) row"},
		{"unparseable battery row", "bs.checkin", strings.Replace(checkin, "20000,17000", "invalid,17000", 1), "no usable battery (bt) row"},
		{"empty text", "bs.txt", "", "no usable since-reset statistics"},
		{"unparseable text", "bs.txt", "Statistics since last charge:\n  Screen on: unknown\n  Cellular kernel active time: unknown\n", "no usable since-reset statistics"},
		{"history only", "bs.txt", strings.Split(analyzeFixture(t, "history.txt"), "Statistics since")[0], "no usable since-reset statistics"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := analyzeReviewRun(t, map[string]string{tc.file: tc.raw})
			if a.Valid || !strings.Contains(strings.Join(a.InvalidReasons, " "), tc.reason) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
		})
	}
}

func TestNetdevCoverage(t *testing.T) {
	raw := analyzeFixture(t, "review.netdev")
	late := raw[strings.Index(raw, "T 1767238208"):]
	late = strings.NewReplacer("1767238208.000", "1767238210.001", "1767238210.000", "1767238218.000").Replace(late)
	for _, tc := range []struct{ name, data, gap, reason string }{
		{"exact limit", raw, "10", ""},
		{"interior gap", strings.Replace(raw, "1767238210.000", "1767238209.999", 1), "10.001", "netdev sample gap"},
		{"tunnel-only block", strings.Replace(raw, " cell0: 24 6 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n", "", 1), "12", "netdev sample gap"},
		{"late first sample", late, "7.999", "first netdev sample"},
		{"early last sample", raw[:strings.Index(raw, "T 1767238210")], "2", "last netdev sample"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := analyzeReviewRun(t, map[string]string{"netdev.txt": tc.data})
			if a.Valid != (tc.reason == "") || !strings.Contains(strings.Join(a.InvalidReasons, " "), tc.reason) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
			assertAnalysisJSONField(t, a, "netdev_largest_gap_s", tc.gap)
		})
	}
}

func TestAnalysisChecksPIDAndWiFi(t *testing.T) {
	wifi := analyzeFixture(t, "review-wifi.netdev")
	const pidReason = `Lantern's pid changed from "42" to "43"`
	const wifiReason = "wlan0 carried traffic during the window"
	for _, test := range []struct {
		name      string
		overrides map[string]string
		want      []string
	}{
		{"changed PID without metadata", map[string]string{"pid.end": "43\n"}, []string{pidReason}},
		{"missing PID", map[string]string{"pid.end": "\n"}, nil},
		{"Wi-Fi traffic through window end without metadata", map[string]string{"netdev.txt": wifi}, []string{wifiReason}},
		{"Wi-Fi traffic outside window only", map[string]string{"netdev.txt": strings.Replace(wifi, "wlan0: 12 2 0 0 0 0 0 0 9 3", "wlan0: 12 2 0 0 0 0 0 0 8 2", 1)}, nil},
		{"reasons already in metadata", map[string]string{
			"pid.end": "43", "netdev.txt": wifi,
			"meta.json": `{"valid":false,"invalid_reasons":["Lantern's pid changed from \"42\" to \"43\"","wlan0 carried traffic during the window"]}`,
		}, []string{pidReason, wifiReason}},
	} {
		t.Run(test.name, func(t *testing.T) {
			a := analyzeReviewRun(t, test.overrides)
			if a.Valid != (len(test.want) == 0) || !slices.Equal(a.InvalidReasons, test.want) {
				t.Fatalf("valid = %t, reasons %v, want reasons %v", a.Valid, a.InvalidReasons, test.want)
			}
		})
	}
}

func assertAnalysisJSONField(t *testing.T, a *analysis, key, want string) {
	t.Helper()
	output, err := a.resultJSON()
	if err != nil {
		t.Fatal(err)
	}
	var report map[string]json.RawMessage
	if err := json.Unmarshal(output, &report); err != nil {
		t.Fatal(err)
	}
	if got := string(report[key]); got != want {
		t.Fatalf("%s = %q, want %q", key, got, want)
	}
}

func TestLogcatOnlyRepeatedBufferHeadersAreGaps(t *testing.T) {
	raw := analyzeFixture(t, "logcat.txt")
	for _, tc := range []struct {
		name, headers string
		markers       int
	}{
		{"first crash header", "--------- beginning of crash\n", 0},
		{"repeated crash header", "--------- beginning of crash\n--------- beginning of crash\n", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			line := "01-01 00:00:07.000"
			logcat := strings.Replace(raw, line, tc.headers+line, 1)
			a := analyzeReviewRun(t, map[string]string{"logcat.txt": logcat})
			if a.Logcat.BufferMarkers != tc.markers || a.Valid != (tc.markers == 0) {
				t.Fatalf("valid = %t, logcat = %+v", a.Valid, a.Logcat)
			}
		})
	}
}

func TestRadioAttributionClipsToWindow(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{"bs.txt": analyzeFixture(t, "review-radio-window.txt")})
	radio := a.Attribution
	if radio.RadioOnS != 11.5 || len(radio.Stretches) != 2 {
		t.Fatalf("got %.3f s across %d stretches, want 11.5 s across two", radio.RadioOnS, len(radio.Stretches))
	}
	for i, want := range [][3]float64{{5, 8.5, 3.5}, {17, 25, 8}} {
		span := radio.Stretches[i]
		if got := [3]float64{span.StartOffsetS, span.EndOffsetS, span.DurationS}; got != want {
			t.Fatalf("stretch %d offsets and duration = %v, want %v", i, got, want)
		}
	}
	if !radio.Stretches[0].Start.Equal(a.Window.Start) || !radio.Stretches[1].End.Equal(a.Window.End) {
		t.Fatalf("unexpected clipped UTC boundaries: %v, %v", radio.Stretches[0].Start, radio.Stretches[1].End)
	}
	var byCause float64
	for _, share := range radio.ByCause {
		byCause += share.Seconds
	}
	if byCause != 11.5 || radio.TunneledStartedS+radio.UntunneledStartedS+radio.UnknownStartedS != 11.5 {
		t.Fatalf("attribution shares exceed window: %+v", radio)
	}
	if *a.Metrics.RadioOnPercent != 12.5 || *a.Metrics.LongestRadioOnS != 16 {
		t.Fatalf("published radio metrics changed: %+v", a.Metrics)
	}
}

func TestThreadStartTimeDistinguishesReuseFromRename(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{
		"threads.start": analyzeFixture(t, "review-starttime.start"), "threads.end": analyzeFixture(t, "review-starttime.end"),
	})
	want := []threadMetric{
		{"11", "worker", 22, 13, 140, 35.0 / 20},
		{"12", "after", 22, 13, 140, 35.0 / 20},
		{"10", "after", 2, 3, 40, 5.0 / 20},
		{"13", "worker", 2, 3, 40, 5.0 / 20},
	}
	if !a.Valid || !slices.Equal(a.TopThreads, want) || *a.Metrics.ContextSwitches != 80 {
		t.Fatalf("wrong thread accounting: valid = %t, threads = %+v", a.Valid, a.TopThreads)
	}
}

func TestProbeAndConfigCountsUseWindow(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{
		"logcat.txt": analyzeFixture(t, "review-activity.logcat"), "pid.end": "43",
	})
	if a.Metrics.ConfigFetchCount != 1 || len(a.ConfigFetches) != 3 || a.ProbeCycleCount != 1 ||
		a.Metrics.ProbeCycleCount != 1 || len(a.ProbeCycles) != 3 || a.ProbeCycles[1].Dials != 2 {
		t.Fatalf("wrong window counts or capture lists: %+v, %+v, %+v", a.Metrics, a.ConfigFetches, a.ProbeCycles)
	}
	if summary := strings.Join(strings.Fields(a.summary()), " "); !strings.Contains(summary, "Probe cycles 1 Config fetches 1") {
		t.Fatalf("summary omitted in-window counts:\n%s", a.summary())
	}
}

func TestActivityUsesOnlyKnownLanternPIDs(t *testing.T) {
	raw := analyzeFixture(t, "review-activity.logcat")
	for _, test := range []struct {
		name, startPID, endPID string
		api, probes, conns     int
	}{
		{"known", "42", "43", 0, 1, 0},
		{"unknown", "", "", 1, 2, 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			a := analyzeReviewRun(t, map[string]string{"logcat.txt": raw, "pid.start": test.startPID, "pid.end": test.endPID})
			if a.Metrics.APIProbeDials != test.api || a.Metrics.ProbeDials != test.probes || len(a.AppConnections) != test.conns {
				t.Fatalf("wrong PID filtering: %+v, %+v", a.Metrics, a.AppConnections)
			}
			if a.Logcat.GoLogLines != 13 {
				t.Fatalf("log health counted %d GoLog lines", a.Logcat.GoLogLines)
			}
		})
	}
}

func TestReusedThreadIDsCountFromZero(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{
		"threads.start": analyzeFixture(t, "review-reused.start"), "threads.end": analyzeFixture(t, "review-reused.end"),
	})
	want := []threadMetric{
		{"11", "after", 30, 16, 1000000000, 46.0 / 20},
		{"10", "worker", 7, 21, 1200000000, 28.0 / 20},
		{"13", "worker", 8, 15, 1500, 23.0 / 20},
		{"12", "worker", 8, 6, 105, 14.0 / 20},
	}
	if !slices.Equal(a.TopThreads, want) || a.Metrics.ContextSwitches == nil || *a.Metrics.ContextSwitches != 111 {
		t.Fatalf("wrong reused TID totals: %+v", a.TopThreads)
	}
	if !strings.Contains(a.Rules.ThreadAccounting, "end snapshot") {
		t.Fatalf("missing accounting limitation: %q", a.Rules.ThreadAccounting)
	}
}

func TestUIDRadioRuleDescribesPacketProportionalAccounting(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{"bs.checkin": analyzeFixture(t, "radio-uids.checkin")})
	rule := a.Attribution.Rules.UIDRule
	if !strings.Contains(rule, "in proportion to their mobile packets") ||
		!strings.Contains(rule, "Other apps' tunneled traffic is charged to Lantern's UID") ||
		strings.Contains(rule, "started it") {
		t.Fatalf("incorrect Android rule %q", rule)
	}
}

func TestUnknownAttributionJSONKeys(t *testing.T) {
	a := analyzeReviewRun(t, nil)
	raw, err := a.resultJSON()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "unknuntunneled") ||
		strings.Count(string(raw), `"unknown_active_samples"`) != len(a.Attribution.Stretches)+1 ||
		!strings.Contains(string(raw), `"unknown_started_radio_on_s"`) {
		t.Fatalf("wrong JSON keys for unknown attribution")
	}
}

func TestNonLTEDataConnectionTimeInvalidatesWindow(t *testing.T) {
	raw := strings.Replace(analyzeFixture(t, "review-battery.txt"), "5s 1ms", "0ms", 1)
	for _, heading := range []string{"Cellular Radio Access Technology:", "Phone data connection levels:"} {
		t.Run(heading, func(t *testing.T) {
			a := analyzeReviewRun(t, map[string]string{"bs.txt": strings.Replace(raw, "Cellular Radio Access Technology:", heading, 1)})
			want := []string{"bs.txt reports non-LTE data connection time above 30 s since reset (NR 31.250 s, hspa 40.000 s)"}
			if a.Valid || !slices.Equal(a.InvalidReasons, want) {
				t.Fatalf("valid = %t, reasons %v", a.Valid, a.InvalidReasons)
			}
		})
	}
}

func TestWiFiRunModelsRadioFromTraffic(t *testing.T) {
	a := analyzeReviewRun(t, map[string]string{
		"meta.json":  `{"network": "wifi"}`,
		"netdev.txt": analyzeFixture(t, "review-wifi.netdev"),
		// Non-LTE time must not invalidate a Wi-Fi run.
		"bs.txt": strings.Replace(analyzeFixture(t, "review-battery.txt"), "5s 1ms", "0ms", 1),
	})
	if !a.Valid || a.Window.CellIface != "wlan0" {
		t.Fatalf("valid = %t on %q, reasons %v", a.Valid, a.Window.CellIface, a.InvalidReasons)
	}
	// One sample with packets at t.start holds the modelled radio on for the tail.
	m := a.Metrics
	if m.RadioOnS == nil || *m.RadioOnS != radioTail.Seconds() || m.LongestRadioOnS == nil || *m.LongestRadioOnS != radioTail.Seconds() {
		t.Fatalf("radio on %v, longest %v, want %v", m.RadioOnS, m.LongestRadioOnS, radioTail.Seconds())
	}
	if a.Attribution.RadioOnS != radioTail.Seconds() || len(a.Attribution.Stretches) != 1 {
		t.Fatalf("attribution %v s in %d stretches", a.Attribution.RadioOnS, len(a.Attribution.Stretches))
	}
}
