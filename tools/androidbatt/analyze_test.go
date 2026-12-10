package main

import (
	"bytes"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

func analyzeFixture(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", "analyze", name))
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestBatteryThreads(t *testing.T) {
	start := parseBatteryThreads(analyzeFixture(t, "threads.start"))
	end := parseBatteryThreads(analyzeFixture(t, "threads.end"))
	for _, test := range []struct {
		name string
		tid  string
		want threadCounters
		top  []string
	}{
		{"all", "", threadCounters{19, 7, 600000000}, []string{"10", "14"}},
		{"absent from start counts from zero", "14", threadCounters{5, 1, 100000000}, []string{"14"}},
		{"partial start", "11", threadCounters{}, nil},
		{"partial end", "13", threadCounters{}, nil},
	} {
		t.Run(test.name, func(t *testing.T) {
			snapshot := end
			if test.tid != "" {
				snapshot = map[string]batteryThread{test.tid: end[test.tid]}
			}
			totals, top := compareBatteryThreads(start, snapshot, 2)
			var tids []string
			for _, thread := range top {
				tids = append(tids, thread.TID)
			}
			if totals != test.want || !slices.Equal(tids, test.top) {
				t.Fatalf("got %+v, top %v, want %+v, top %v", totals, tids, test.want, test.top)
			}
		})
	}
}

func TestBatteryCheckin(t *testing.T) {
	raw := analyzeFixture(t, "checkin.csv")
	for _, test := range []struct {
		name, pkg         string
		override, wantUID int
		wantMobile        int64
		wantWiFi          int64
		wantDrain         float64
	}{
		{"mapping after traffic", "com.example.lantern", 0, 12345, 13000000, 300, 4.2},
		{"explicit UID", "com.example.lantern", 12346, 12346, 100, 0, 0.5},
		{"no match", "com.example.missing", 0, 0, 0, 0, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			data := parseBatteryCheckin(raw, test.pkg, test.override)
			if data.uid != test.wantUID {
				t.Fatalf("got UID %d, want %d", data.uid, test.wantUID)
			}
			if test.wantUID == 0 {
				if data.mobileBytes != nil || data.drainMAh != nil {
					t.Fatalf("unexpected UID data %+v", data)
				}
				return
			}
			if data.mobileBytes == nil || *data.mobileBytes != test.wantMobile ||
				data.wifiBytes == nil || *data.wifiBytes != test.wantWiFi ||
				data.drainMAh == nil || *data.drainMAh != test.wantDrain {
				t.Fatalf("unexpected checkin stats %+v", data)
			}
			if data.cpuUserMS == nil || data.cpuSystemMS == nil {
				t.Fatal("missing user or system CPU")
			}
		})
	}
}

func TestBatteryHistory(t *testing.T) {
	raw := analyzeFixture(t, "history.txt")
	for _, test := range []struct {
		name string
		raw  string
		want []radioOffsetStretch
	}{
		{"active at reset and open at history end", raw, []radioOffsetStretch{
			{0, 4500 * time.Millisecond, false},
			{10 * time.Second, 20 * time.Second, false},
			{30 * time.Second, 44500 * time.Millisecond, true},
		}},
		{"history without reset ignored", strings.Replace(raw, "RESET:TIME:", "TIME:", 1), nil},
	} {
		t.Run(test.name, func(t *testing.T) {
			history := parseBatteryHistory(test.raw)
			if !slices.Equal(history.stretches, test.want) {
				t.Fatalf("got stretches %+v, want %+v", history.stretches, test.want)
			}
			if history.active == nil || *history.active != 62.3 || history.percent == nil || *history.percent != 12.5 {
				t.Fatalf("unexpected cellular kernel active time %+v", history)
			}
		})
	}
}

func TestNetdev(t *testing.T) {
	samples := parseNetdev(analyzeFixture(t, "netdev.txt"))
	if iface := inferCellInterface(samples); iface != "cell0" {
		t.Fatalf("inferred interface %q, want cell0", iface)
	}
	for _, test := range []struct {
		iface string
		end   int64
		want  *float64
	}{
		{"cell0", 1015, new(6.4)},
		{"cell1", 1015, new(4.3)},
		{"cell0", 1008, nil},
		{"missing", 1015, nil},
	} {
		t.Run(test.iface+"/"+time.Unix(test.end, 0).UTC().Format(time.TimeOnly), func(t *testing.T) {
			deltas := netdevDeltas(samples, test.iface)
			gap := longestCellSilence(deltas, time.Unix(1000, 0), time.Unix(test.end, 0))
			if (gap == nil) != (test.want == nil) || gap != nil && math.Abs(*gap-*test.want) > 1e-9 {
				t.Fatalf("got gap %v, want %v", gap, test.want)
			}
			if test.iface == "cell0" && (len(deltas) != 3 || deltas[0].tunPackets != 1 || deltas[2].cellBytes != 30) {
				t.Fatalf("unexpected deltas %+v", deltas)
			}
		})
	}
}

func TestGoLog(t *testing.T) {
	for _, test := range []struct {
		name      string
		transform func(string) string
		wantLines int
	}{
		{"deduplicated extraction", extractGoLog, 12},
		{"existing GoLog read as is", func(s string) string { return s }, 13},
	} {
		t.Run(test.name, func(t *testing.T) {
			raw := analyzeFixture(t, "logcat.txt")
			golog := test.transform(raw)
			logs := parseGoLog(golog)
			if len(logs) != test.wantLines || !strings.Contains(logs[0].message, "background probing started") {
				t.Fatalf("unexpected GoLog order or count, got %d lines", len(logs))
			}
			offset, ok := derivePhoneUTCOffset(logs)
			if !ok || offset != -3*time.Hour-30*time.Minute {
				t.Fatalf("got offset %s (known %t), want -3h30m", offset, ok)
			}
			start := time.Date(2026, 1, 1, 3, 30, 0, 0, time.UTC)
			connections, events, apiDials := parseGoLogActivity(logs, start, offset, ok, nil)
			if len(connections) != 2 || connections[0].Network != "tcp" || connections[1].Network != "udp" ||
				connections[0].Server != "edge.example" || connections[1].Destination != "192.0.2.21:53" {
				t.Fatalf("unexpected app connections %+v", connections)
			}
			carriers := groupCarriers(connections)
			if len(carriers) != 1 || carriers[0].TCP != 1 || carriers[0].UDP != 1 {
				t.Fatalf("unexpected carriers %+v", carriers)
			}
			a := analysis{Window: analysisWindow{Start: start, End: start.Add(3 * time.Second), DurationS: 3}}
			a.setActivityMetrics(connections, events, apiDials)
			probes := test.wantLines - 11
			if a.Metrics.ProbeDials != probes || a.Metrics.APIProbeDials != 0 || len(a.ConfigFetches) != 1 || len(a.Probing) != 2 {
				t.Fatalf("unexpected activity %+v, %+v", a.Metrics, events)
			}
			if len(a.Metrics.AppConnectionCounts) != 2 || len(a.Metrics.WindowAppConnectionCounts) != 1 {
				t.Fatalf("unexpected capture and window totals %+v", a.Metrics)
			}
			if events[1].Destination != "[probe.example]:443" || events[len(events)-1].Kind != "transport_closed" {
				t.Fatalf("unexpected events %+v", events)
			}
		})
	}
}

func TestLogcatHealth(t *testing.T) {
	start := time.Date(2026, 1, 1, 3, 30, 0, 0, time.UTC)
	end := start.Add(20 * time.Second)
	for _, test := range []struct {
		name, fixture string
		stream        *logcatStreamStatus
		wantCoverage  bool
		wantGaps      int
	}{
		{"full with initial headers and year rollover", "logcat.txt", nil, true, 0},
		{"short with suppression and buffer restart", "logcat-gaps.txt", nil, false, 5},
		{"collector failures with apparent coverage", "logcat.txt", &logcatStreamStatus{Restarts: 1, EndedEarly: true}, true, 2},
	} {
		t.Run(test.name, func(t *testing.T) {
			raw := analyzeFixture(t, test.fixture)
			logs := parseGoLog(extractGoLog(raw))
			offset, ok := derivePhoneUTCOffset(logs)
			health := checkLogcat(raw, len(logs), start, end, offset, ok, map[string]bool{"42": true}, test.stream)
			if health.CoversWindow != test.wantCoverage || len(health.Gaps) != test.wantGaps {
				t.Fatalf("unexpected logcat health %+v", health)
			}
			if test.fixture == "logcat-gaps.txt" && (health.ChattyMarkers != 1 || health.DroppedMarkers != 1 || health.BufferMarkers != 1) {
				t.Fatalf("unexpected logcat markers %+v", health)
			}
		})
	}
}

func TestRadioAttribution(t *testing.T) {
	reset := time.Unix(1000, 0).UTC()
	history := batteryHistory{reset: reset, stretches: []radioOffsetStretch{
		{0, 55 * time.Second, false},
		{64 * time.Second, 70 * time.Second, false},
		{80 * time.Second, 90 * time.Second, true},
	}}
	deltas := netdevDeltas(parseNetdev(analyzeFixture(t, "attribution.netdev")), "cell0")
	events := []analysisEvent{{Time: reset.Add(52 * time.Second), Kind: "config_fetch"}}
	conns := []appConnection{{Time: reset.Add(65 * time.Second), Network: "udp", Protocol: "hysteria2"}}
	for _, test := range []struct {
		name        string
		aligned     bool
		totals      [3]float64
		starters    []string
		period      *burstPeriod
		verdictPart string
	}{
		{"untunneled periodic, tunneled and unknown", true, [3]float64{55, 6, 10},
			[]string{"untunneled", "tunneled", "unknown"}, &burstPeriod{10, 4}, "consistent with a QUIC/Hysteria2 keepalive"},
		{"clock alignment unavailable", false, [3]float64{},
			nil, &burstPeriod{10, 4}, "No radio-on time was available for attribution"},
	} {
		t.Run(test.name, func(t *testing.T) {
			window := analysisWindow{Start: reset, End: reset.Add(90 * time.Second), DurationS: 90}
			a := attributeRadio(history, 0, test.aligned, deltas, events, conns, window, nil, nil)
			verdict := radioVerdict(a, new(75.0))
			if got := [3]float64{a.UntunneledStartedS, a.TunneledStartedS, a.UnknownStartedS}; got != test.totals {
				t.Fatalf("attributed durations %v, want %v", got, test.totals)
			}
			if !reflect.DeepEqual(a.DominantUntunneledPeriod, test.period) || !strings.Contains(verdict, test.verdictPart) {
				t.Fatalf("unexpected period %+v or verdict %q", a.DominantUntunneledPeriod, verdict)
			}
			if len(a.Stretches) != len(test.starters) {
				t.Fatalf("got %d stretches, want %d", len(a.Stretches), len(test.starters))
			}
			for i, span := range a.Stretches {
				if span.StartedBy != test.starters[i] {
					t.Fatalf("stretch %d started by %q, want %q", i, span.StartedBy, test.starters[i])
				}
			}
			var attributed float64
			for _, share := range a.ByCause {
				attributed += share.Seconds
			}
			if attributed != a.RadioOnS {
				t.Fatalf("attributed %.1f s, want %.1f s", attributed, a.RadioOnS)
			}
			if test.aligned {
				untunneled, tunneled := a.Stretches[0], a.Stretches[1]
				if untunneled.UntunneledSamples != 6 || untunneled.UnknownSamples != 0 || untunneled.CellBytes != 24 || len(untunneled.Events) != 1 ||
					tunneled.TunneledSamples != 1 || tunneled.TunPackets != 2 || len(tunneled.Events) != 1 ||
					tunneled.Events[0].Protocol != "hysteria2" || a.Stretches[2].UnknownSamples != 1 {
					t.Fatalf("unexpected stretch details %+v %+v", untunneled, tunneled)
				}
			}
		})
	}
}

func TestResultJSONPreservesMeta(t *testing.T) {
	raw := json.RawMessage(analyzeFixture(t, "meta.json"))
	encoded, err := (&analysis{Meta: raw}).resultJSON()
	if err != nil {
		t.Fatal(err)
	}
	if !json.Valid(encoded) || !bytes.Contains(encoded, raw) || bytes.Count(encoded, []byte(`"meta":`)) != 1 {
		t.Fatalf("did not embed metadata verbatim in valid result JSON:\n%s", encoded)
	}
}

func TestAppConnectionCountsStartAtWindow(t *testing.T) {
	start := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	conn := func(offset time.Duration, network string) appConnection {
		return appConnection{Time: start.Add(offset), Network: network, Protocol: "proto"}
	}
	a := analysis{Window: analysisWindow{Start: start, End: start.Add(time.Hour), DurationS: 3600}}
	a.setActivityMetrics([]appConnection{
		conn(-2*time.Minute, "tcp"),
		conn(time.Minute, "tcp"),
		conn(time.Minute, "udp"),
		conn(time.Hour+30*time.Second, "tcp"),
	}, nil, nil)
	want := []connectionCount{{"tcp", "proto", 2}, {"udp", "proto", 1}}
	if !slices.Equal(a.Metrics.AppConnectionCounts, want) {
		t.Errorf("from window start: got %+v, want %+v", a.Metrics.AppConnectionCounts, want)
	}
	wantWindow := []connectionCount{{"tcp", "proto", 1}, {"udp", "proto", 1}}
	if !slices.Equal(a.Metrics.WindowAppConnectionCounts, wantWindow) {
		t.Errorf("window: got %+v, want %+v", a.Metrics.WindowAppConnectionCounts, wantWindow)
	}
	if len(a.AppConnections) != 4 {
		t.Errorf("the connection list should keep all %d connections, has %d", 4, len(a.AppConnections))
	}
}

func TestRadioSecondsByCause(t *testing.T) {
	deltas := netdevDeltas(parseNetdev(analyzeFixture(t, "attribution.netdev")), "cell0")
	at := func(ms int64) time.Time { return time.UnixMilli(1000000 + ms).UTC() }
	event := func(ms int64, kind string) analysisEvent { return analysisEvent{Time: at(ms), Kind: kind} }

	for _, test := range []struct {
		name       string
		start, end int64
		events     []analysisEvent
		want       radioCauseDurations
	}{
		{
			"no lookahead and fractional final bin", 1000, 3500, nil,
			radioCauseDurations{radioUnexplained: time.Second, radioUntunneledUnlogged: 1500 * time.Millisecond},
		},
		{
			"inclusive tail and unexplained after expiry", 76500, 78500, nil,
			radioCauseDurations{radioTunneled: time.Second, radioUnexplained: time.Second},
		},
		{
			"tunneled takes precedence over events", 65000, 66000, []analysisEvent{event(65000, "probe_dial")},
			radioCauseDurations{radioTunneled: time.Second},
		},
		{
			"probe takes precedence at inclusive event tolerance", 2000, 3000,
			[]analysisEvent{event(-1000, "probe_dial"), event(0, "config_fetch"), event(1000, "transport_created"), event(2000, "app_connection")},
			radioCauseDurations{radioProbeCycle: time.Second},
		},
		{
			"config takes precedence beyond a future probe cycle start", 2000, 3000,
			[]analysisEvent{event(0, "config_fetch"), event(1000, "transport_created"), event(5001, "probe_dial")},
			radioCauseDurations{radioConfigFetch: time.Second},
		},
		{
			"config takes precedence over a user-message poll", 2000, 3000,
			[]analysisEvent{event(0, "user_message_fetch"), event(0, "config_fetch")},
			radioCauseDurations{radioConfigFetch: time.Second},
		},
		{
			"user-message poll takes precedence over datacap", 2000, 3000,
			[]analysisEvent{event(0, "datacap"), event(0, "user_message_fetch")},
			radioCauseDurations{radioUserMessage: time.Second},
		},
		{
			"datacap takes precedence over a control-plane connection", 2000, 3000,
			[]analysisEvent{event(0, "control_connection"), event(0, "datacap")},
			radioCauseDurations{radioDatacap: time.Second},
		},
		{
			"control-plane connection takes precedence over transport", 2000, 3000,
			[]analysisEvent{event(0, "transport_created"), event(0, "control_connection")},
			radioCauseDurations{radioControlConnection: time.Second},
		},
		{
			"a user-message poll is logged after its packets", 2000, 3000,
			[]analysisEvent{event(5000, "user_message_fetch")},
			radioCauseDurations{radioUserMessage: time.Second},
		},
		{
			"other events after the sample do not classify it", 2000, 3000,
			[]analysisEvent{event(2500, "config_fetch"), event(2500, "control_connection")},
			radioCauseDurations{radioUntunneledUnlogged: time.Second},
		},
		{
			"transport close takes precedence over app connection", 2000, 3000,
			[]analysisEvent{event(1000, "transport_closed"), event(2000, "app_connection")},
			radioCauseDurations{radioTransport: time.Second},
		},
		{
			"app connection at sample time", 2000, 3000, []analysisEvent{event(2000, "app_connection")},
			radioCauseDurations{radioAppConnection: time.Second},
		},
		{
			"expired event does not classify sample", 2000, 3000, []analysisEvent{event(-1001, "config_fetch")},
			radioCauseDurations{radioUntunneledUnlogged: time.Second},
		},
		{
			"probe cycle begins one event tolerance before its first dial", 2000, 3000,
			[]analysisEvent{event(5000, "probe_dial")},
			radioCauseDurations{radioProbeCycle: time.Second},
		},
		{
			"probe cycle includes its tail endpoint", 22000, 23000,
			[]analysisEvent{event(7000, "probe_dial")},
			radioCauseDurations{radioProbeCycle: time.Second},
		},
		{
			"probe cycle no longer applies after its tail", 22000, 23000,
			[]analysisEvent{event(6999, "probe_dial")},
			radioCauseDurations{radioUntunneledUnlogged: time.Second},
		},
		{
			"latest active sample replaces earlier cause", 11000, 13000,
			[]analysisEvent{event(-5000, "probe_dial"), event(12000, "config_fetch")},
			radioCauseDurations{radioProbeCycle: time.Second, radioConfigFetch: time.Second},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			got := radioSecondsByCause(classifyRadioSamples(deltas, test.events, groupProbeCycles(test.events), nil), at(test.start), at(test.end))
			if got != test.want {
				t.Fatalf("got %v, want %v", got.shares(), test.want.shares())
			}
			var percent float64
			for _, share := range got.shares() {
				percent += share.Percent
			}
			if math.Abs(percent-100) > 1e-9 {
				t.Fatalf("shares total %g%%, want 100%%", percent)
			}
		})
	}
}

func TestGroupProbeCycles(t *testing.T) {
	logs := parseGoLog(analyzeFixture(t, "probe-cycles.logcat"))
	day := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	_, events, _ := parseGoLogActivity(logs, day, 0, true, nil)
	for _, test := range []struct {
		name   string
		events []analysisEvent
		want   []probeCycle
	}{
		{"inclusive gap and padded spans", events, []probeCycle{
			{day.Add(7 * time.Second), day.Add(80 * time.Second), 3},
			{day.Add(92001 * time.Millisecond), day.Add(110001 * time.Millisecond), 1},
		}},
		{"empty capture", nil, []probeCycle{}},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := groupProbeCycles(test.events); !slices.Equal(got, test.want) {
				t.Fatalf("got %+v, want %+v", got, test.want)
			}
		})
	}
}

func TestUIDRadioActivity(t *testing.T) {
	raw := analyzeFixture(t, "radio-uids.checkin")
	for _, test := range []struct {
		name           string
		pkg            string
		uid            int
		deviceSeconds  *float64
		lanternSeconds *float64
		lanternPercent *float64
	}{
		{"look up package", "com.example.lantern", 0, new(20.0), new(10.0), new(50.0)},
		{"UID outside top eight", "com.example.lantern", 20010, new(20.0), new(.25), new(1.25)},
		{"zero active time", "com.example.lantern", 20009, new(20.0), new(0.0), new(0.0)},
		{"missing denominator", "com.example.lantern", 0, nil, new(10.0), nil},
		{"missing Lantern UID", "com.example.missing", 0, new(20.0), nil, nil},
	} {
		t.Run(test.name, func(t *testing.T) {
			var a radioAttribution
			a.setUIDRadioActivity(parseBatteryCheckin(raw, test.pkg, test.uid), test.deviceSeconds)
			if !reflect.DeepEqual(a.LanternRadioActiveS, test.lanternSeconds) ||
				!reflect.DeepEqual(a.LanternRadioActivePercent, test.lanternPercent) {
				t.Fatalf("wrong Lantern activity for %s", test.name)
			}
			var ids []int
			for _, row := range a.RadioActiveByUID {
				ids = append(ids, row.UID)
			}
			if want := []int{12345, 20001, 20002, 20003, 20004, 20005, 20006, 20007}; !slices.Equal(ids, want) {
				t.Fatalf("got UID ranking %v, want %v", ids, want)
			}
			first, unmapped := a.RadioActiveByUID[0], a.RadioActiveByUID[2]
			packages := []string{"com.example.alpha", "com.example.gamma", "com.example.lantern"}
			if !slices.Equal(first.Packages, packages) || first.Count != 5 || first.Seconds != 10 ||
				unmapped.Packages == nil || len(unmapped.Packages) != 0 || unmapped.Seconds != 2.5005 {
				t.Fatalf("unexpected UID activity %+v %+v", first, unmapped)
			}
			if test.deviceSeconds != nil {
				if unmapped.Percent == nil || math.Abs(*unmapped.Percent-12.5025) > 1e-9 {
					t.Fatalf("unexpected activity percentage %+v", unmapped.Percent)
				}
			} else if unmapped.Percent != nil {
				t.Fatal("activity percentage available without device active time")
			}
			if test.name == "look up package" && !strings.Contains(radioVerdict(a, nil), "Android charged 50%") {
				t.Fatal("verdict omitted Android's Lantern charge")
			}
		})
	}
}
