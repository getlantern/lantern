package main

import (
	"cmp"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"time"
)

// summaryWidth is the width the verdict is wrapped to.
const summaryWidth = 78

// summary is the plain-text summary written to summary.txt.
func (a *analysis) summary() string { return a.summaryText(false) }

// summaryText lays out the analysis in sections of aligned rows, with
// terminal colours if color is set.
func (a *analysis) summaryText(color bool) string {
	m, at := a.Metrics, a.Attribution
	st := func(code, s string) string {
		if !color {
			return s
		}
		return "\x1b[" + code + "m" + s + "\x1b[0m"
	}
	var b strings.Builder

	validity := st("1;32", "valid run")
	if !a.Valid {
		validity = st("1;31", "INVALID run")
	}
	fmt.Fprintf(&b, "%s %s\n", st("1", ":: Results:"), validity)
	fmt.Fprintf(&b, "   %s · UID %d · %s (%s) · %s window\n", a.Window.Package, a.Window.UID, a.Window.CellIface, a.Window.link(), clockSeconds(a.Window.DurationS))
	for _, r := range a.InvalidReasons {
		fmt.Fprintf(&b, "   - %s\n", r)
	}

	radioOn := "Radio on"
	if a.Window.Network == networkWifi {
		radioOn = "Radio on (modelled LTE)"
	}
	sections := []struct {
		title string
		rows  [][2]string
	}{
		{"Battery", [][2]string{
			{"Estimated drain", summaryNumber(m.EstimatedDrainMAh, 1) + " mAh  (" + summaryNumber(m.EstimatedDrainMAhPerHour, 1) + " mAh/h)"},
			{radioOn, summaryNumber(m.RadioOnPercent, 1) + "%  (" + summaryNumber(m.RadioOnS, 1) + " s)"},
			{"Longest radio-on stretch", summaryNumber(m.LongestRadioOnS, 0) + " s"},
			{"Longest " + a.Window.link() + " silence", summaryNumber(m.LongestSilenceS, 0) + " s"},
		}},
		{"Lantern", [][2]string{
			{"Mobile data", summaryNumber(m.MobileMBPerHour, 1) + " MB/h  (" + thousands(m.MobileBytes) + " bytes)"},
			{"Wi-Fi data", summaryNumber(m.WiFiMBPerHour, 1) + " MB/h  (" + thousands(m.WiFiBytes) + " bytes)"},
			{"App connections from window start", appConnections(m.AppConnectionCounts)},
			{"api.iantem.io:80 probe dials", fmt.Sprintf("%d  (%.1f/h)", m.APIProbeDials, m.APIProbeDialsPerHour)},
			{"All probe dials", fmt.Sprintf("%d  (%.1f/h)", m.ProbeDials, m.ProbeDialsPerHour)},
			{"Probe cycles", strconv.Itoa(m.ProbeCycleCount)},
			{"Config fetches", strconv.Itoa(m.ConfigFetchCount)},
			{"User-message polls", strconv.Itoa(m.UserMessageFetchCount)},
			{"Datacap events", strconv.Itoa(m.DatacapEventCount)},
			{"Control-plane connections", strconv.Itoa(m.ControlConnectionCount)},
			{"App connections open", openConnections(m.AppConnectionOpenS, a.Window.DurationS)},
			{"Probe-opened UDP sockets", udpSocketRow(m.ProbeUDPSocketCount, m.ProbeUDPSocketOpenS, m.LongestProbeUDPSocketS)},
			{"Other UDP sockets", udpSocketRow(m.OtherUDPSocketCount, m.OtherUDPSocketOpenS, nil)},
			{"Context switches", summaryNumber(m.ContextSwitchesPerS, 1) + "/s  (" + summaryNumber(m.VoluntaryContextSwitchesPerS, 1) + " voluntary)"},
			{"CPU", summaryNumber(m.CPUSecondsPerHour, 1) + " s/h  (batterystats " + summaryNumber(m.BatterystatsCPUSecondsPerHour, 1) + " s/h)"},
		}},
		{"", [][2]string{
			{"Radio on, started by", fmt.Sprintf("untunneled %.1f s · tunneled %.1f s · unknown %.1f s", at.UntunneledStartedS, at.TunneledStartedS, at.UnknownStartedS)},
			{"Active " + a.Window.link() + " samples", fmt.Sprintf("untunneled %d · tunneled %d · unknown %d", at.UntunneledActiveSamples, at.TunneledActiveSamples, at.UnknownActiveSamples)},
		}},
		{"Logcat", [][2]string{
			{"GoLog lines", strconv.Itoa(a.Logcat.GoLogLines)},
			{"Log level", logLevel(a)},
			{"Gaps", strconv.Itoa(len(a.Logcat.Gaps))},
			{"Analysis warnings", strconv.Itoa(len(a.Warnings))},
		}},
	}
	if p := at.DominantUntunneledPeriod; p != nil {
		sections[2].rows = append(sections[2].rows, [2]string{"Untunneled bursts", fmt.Sprintf("every %d s in %d of %d intervals", p.Seconds, p.Occurrences, at.UntunneledInterBurstGaps)})
	}
	labelW := 0
	for _, s := range sections {
		for _, r := range s.rows {
			labelW = max(labelW, len(r[0]))
		}
	}
	rows := func(title string, rows [][2]string) {
		fmt.Fprintf(&b, "\n%s\n", st("1", title))
		for _, r := range rows {
			fmt.Fprintf(&b, "  %-*s  %s\n", labelW, r[0], r[1])
		}
	}
	rows(sections[0].title, sections[0].rows)

	fmt.Fprintf(&b, "\n%s\n", st("1", "What held the radio on"))
	for _, line := range wrap(at.Verdict, summaryWidth-2) {
		fmt.Fprintf(&b, "  %s\n", line)
	}
	b.WriteString(causeTable(at))
	b.WriteByte('\n')
	for _, r := range sections[2].rows {
		fmt.Fprintf(&b, "  %-*s  %s\n", labelW, r[0], r[1])
	}
	b.WriteString(uidTable(a))

	rows(sections[1].title, sections[1].rows)
	rows(sections[3].title, sections[3].rows)
	return b.String()
}

// causeTable lists the radio-on causes, largest first, with the empty ones
// on one line.
func causeTable(at radioAttribution) string {
	type cause struct {
		label string
		share radioCauseShare
	}
	var causes []cause
	var none []string
	for _, c := range radioCauses {
		share := at.ByCause[c.key]
		if share.Seconds == 0 {
			none = append(none, c.label)
			continue
		}
		causes = append(causes, cause{c.label, share})
	}
	slices.SortStableFunc(causes, func(x, y cause) int {
		switch {
		case x.share.Seconds > y.share.Seconds:
			return -1
		case x.share.Seconds < y.share.Seconds:
			return 1
		}
		return 0
	})
	labelW := 0
	for _, c := range causes {
		labelW = max(labelW, len(c.label))
	}
	var b strings.Builder
	b.WriteByte('\n')
	for _, c := range causes {
		fmt.Fprintf(&b, "  %-*s  %8.1f s  %5.1f%%  %s\n", labelW, c.label, c.share.Seconds, c.share.Percent, strings.Repeat("#", int(c.share.Percent/5+0.5)))
	}
	if len(none) > 0 {
		fmt.Fprintf(&b, "  none: %s\n", strings.Join(none, ", "))
	}
	return b.String()
}

// uidTable lists Android's radio-active time for Lantern and the three
// largest other UIDs.
func uidTable(a *analysis) string {
	at := a.Attribution
	type row struct{ name, share string }
	share := func(seconds float64, percent *float64) string {
		s := fmt.Sprintf("%8.1f s", seconds)
		if percent != nil {
			s += fmt.Sprintf("  %5.1f%%", *percent)
		}
		return s
	}
	lantern := "unavailable"
	if at.LanternRadioActiveS != nil {
		lantern = share(*at.LanternRadioActiveS, at.LanternRadioActivePercent)
	}
	rows := []row{{"Lantern", lantern}}
	for _, e := range at.RadioActiveByUID {
		if a.Window.UID > 0 && e.UID == a.Window.UID {
			continue
		}
		if len(rows) == 4 {
			break
		}
		name := fmt.Sprintf("UID %d", e.UID)
		if len(e.Packages) > 0 {
			name = strings.Join(e.Packages, ", ") + " (" + name + ")"
		}
		rows = append(rows, row{name, share(e.Seconds, e.Percent)})
	}
	nameW := 0
	for _, r := range rows {
		nameW = max(nameW, len([]rune(r.name)))
	}
	var b strings.Builder
	b.WriteString("\n  Android's radio-active time by app:\n")
	for _, r := range rows {
		fmt.Fprintf(&b, "    %s  %s\n", pad(r.name, nameW), r.share)
	}
	return b.String()
}

func appConnections(counts []connectionCount) string {
	if len(counts) == 0 {
		return "none matched"
	}
	parts := make([]string, len(counts))
	for i, c := range counts {
		parts[i] = fmt.Sprintf("%d %s/%s", c.Count, c.Network, c.Protocol)
	}
	return strings.Join(parts, " · ")
}

// thousands formats n with comma separators, or n/a.
func thousands(n *int64) string {
	if n == nil {
		return "n/a"
	}
	s := strconv.FormatInt(*n, 10)
	neg := strings.HasPrefix(s, "-")
	s = strings.TrimPrefix(s, "-")
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	if neg {
		s = "-" + s
	}
	return s
}

func clockSeconds(s float64) string { return clock(time.Duration(s * float64(time.Second))) }

// wrap reflows s's words into lines of at most w columns; a longer word
// gets a line of its own.
func wrap(s string, w int) []string {
	var lines []string
	line := ""
	for _, word := range strings.Fields(s) {
		if line != "" && len([]rune(line))+1+len([]rune(word)) > w {
			lines = append(lines, line)
			line = ""
		}
		if line != "" {
			line += " "
		}
		line += word
	}
	if line != "" {
		lines = append(lines, line)
	}
	return lines
}

func udpSocketRow(count *int, openS, longestS *float64) string {
	if count == nil {
		return "not sampled"
	}
	row := fmt.Sprintf("%d · open %.0f s", *count, *openS)
	if longestS != nil && *count > 0 {
		row += fmt.Sprintf(" · longest %.0f s", *longestS)
	}
	return row
}

// openConnections formats per-protocol open time, longest first.
func openConnections(open map[string]float64, windowS float64) string {
	if open == nil {
		return "unknown (needs trace logging)"
	}
	if len(open) == 0 {
		return "none"
	}
	protocols := slices.Collect(maps.Keys(open))
	slices.SortFunc(protocols, func(x, y string) int {
		return cmp.Or(cmp.Compare(open[y], open[x]), strings.Compare(x, y))
	})
	var parts []string
	for _, p := range protocols {
		part := fmt.Sprintf("%s %.0f s", p, open[p])
		if windowS > 0 {
			part += fmt.Sprintf(" (%.0f%%)", 100*open[p]/windowS)
		}
		parts = append(parts, part)
	}
	return strings.Join(parts, " · ")
}

func logLevel(a *analysis) string {
	level := "app's own"
	if a.LogLevel != "" {
		level = a.LogLevel + " (set by the build)"
	}
	return fmt.Sprintf("%s · %d DEBUG, %d TRACE lines", level, a.GoLogDebugLines, a.GoLogTraceLines)
}
