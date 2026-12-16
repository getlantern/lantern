package main

import (
	"math"
	"slices"
	"time"
)

const (
	radioSampleTolerance = 3 * time.Second
	radioEventTolerance  = 3 * time.Second
	radioBurstJoinGap    = 3 * time.Second
	minPeriodOccurrences = 3
)

type radioStretch struct {
	StartOffsetS      float64                    `json:"start_offset_s"`
	EndOffsetS        float64                    `json:"end_offset_s"`
	Start             *time.Time                 `json:"start_time"`
	End               *time.Time                 `json:"end_time"`
	DurationS         float64                    `json:"duration_s"`
	OpenAtHistoryEnd  bool                       `json:"open_at_history_end"`
	StartedBy         string                     `json:"started_by"`
	CellPackets       uint64                     `json:"cellular_packets"`
	CellBytes         uint64                     `json:"cellular_bytes"`
	TunPackets        uint64                     `json:"tun0_packets"`
	UntunneledSamples int                        `json:"untunneled_active_samples"`
	TunneledSamples   int                        `json:"tunneled_active_samples"`
	UnknownSamples    int                        `json:"unknown_active_samples"`
	ByCause           map[string]radioCauseShare `json:"by_cause"`
	Events            []analysisEvent            `json:"events"`
}

type burstPeriod struct {
	Seconds     int `json:"period_s"`
	Occurrences int `json:"occurrences"`
}

type radioAttribution struct {
	ByCause                     map[string]radioCauseShare `json:"by_cause"`
	RadioActiveByUID            []uidRadioActivity         `json:"radio_active_by_uid"`
	LanternRadioActiveS         *float64                   `json:"lantern_radio_active_s"`
	LanternRadioActivePercent   *float64                   `json:"lantern_radio_active_percent"`
	Rules                       attributionRules           `json:"rules"`
	HistoryReset                *time.Time                 `json:"history_reset_time"`
	PhoneUTCOffsetS             *int                       `json:"phone_utc_offset_s"`
	Stretches                   []radioStretch             `json:"stretches"`
	RadioOnS                    float64                    `json:"radio_on_s"`
	UntunneledStartedS          float64                    `json:"untunneled_started_radio_on_s"`
	TunneledStartedS            float64                    `json:"tunneled_started_radio_on_s"`
	UnknownStartedS             float64                    `json:"unknown_started_radio_on_s"`
	UntunneledActiveSamples     int                        `json:"untunneled_active_samples"`
	TunneledActiveSamples       int                        `json:"tunneled_active_samples"`
	UnknownActiveSamples        int                        `json:"unknown_active_samples"`
	UnloggedUntunneledBursts    int                        `json:"untunneled_unlogged_bursts"`
	UntunneledInterBurstGaps    int                        `json:"untunneled_unlogged_inter_burst_gaps"`
	UntunneledInterBurstPeriods []burstPeriod              `json:"untunneled_unlogged_inter_burst_periods"`
	DominantUntunneledPeriod    *burstPeriod               `json:"dominant_untunneled_unlogged_period"`
	Verdict                     string                     `json:"verdict"`
}

type attributionRules struct {
	StartSampleToleranceS float64 `json:"start_sample_tolerance_s"`
	RadioTailS            float64 `json:"radio_tail_s"`
	ProbeCycleGapS        float64 `json:"probe_cycle_gap_s"`
	ProbeCycleTailS       float64 `json:"probe_cycle_tail_s"`
	ProbeCycleRule        string  `json:"probe_cycle_coverage"`
	CauseRule             string  `json:"per_second_attribution"`
	UIDRule               string  `json:"android_uid_accounting"`
	EventToleranceS       float64 `json:"event_tolerance_s"`
	BurstJoinGapS         float64 `json:"burst_join_gap_s"`
	MinPeriodOccurrences  int     `json:"min_period_occurrences"`
	SampleRule            string  `json:"sample_classification"`
	StretchRule           string  `json:"stretch_start_classification"`
	PeriodRule            string  `json:"period_estimation"`
}

func attributeRadio(history batteryHistory, offset time.Duration, offsetKnown bool, deltas []netdevDelta, events []analysisEvent, connections []appConnection, window analysisWindow, cycles []probeCycle, sockets []udpSocket) radioAttribution {
	a := radioAttribution{
		Rules: attributionRules{
			StartSampleToleranceS: radioSampleTolerance.Seconds(),
			EventToleranceS:       radioEventTolerance.Seconds(),
			RadioTailS:            radioTail.Seconds(),
			ProbeCycleGapS:        probeCycleGap.Seconds(),
			ProbeCycleTailS:       probeCycleTail.Seconds(),
			ProbeCycleRule:        "Consecutive probe dials at most the cycle gap apart form a cycle. Its inclusive coverage begins one event tolerance before the first dial and ends one cycle tail after the last dial. The 15 s tail is an analysis assumption because probe timeouts are set by server config.",
			CauseRule:             "At the start of each one-second bin anchored to the clipped stretch start, use the newest active cellular sample at or before that instant and within the LTE tail. A final partial bin contributes its remaining duration. With no eligible sample or known tun0 delta, use unexplained. A positive tun0 delta wins, followed by coverage by a probe cycle. Otherwise the first cause in this order with a Lantern event at or before the sample within the event tolerance wins: config_fetch, user_message_fetch, datacap, control_connection, transport created or closed, app_connection. A user_message_fetch event, logged when the poll completes, also matches samples up to the tolerance before it. With no match, use probe_udp_socket when one of Lantern's UDP sockets marked probe-opened existed at some point in the sample's interval, and untunneled_unlogged otherwise. A socket is marked probe-opened when the interval in which it opened, between the last sample without it and the first with it, lies within a probe cycle, or overlaps one and spans at most 5 s; it may then have opened up to 5 s after the cycle. Other UDP sockets are listed but claim no time: one long-lived socket would otherwise claim every untunneled sample.",
			UIDRule:               "Android 11 splits mobile radio-active time in each accounting interval among UIDs in proportion to their mobile packets in that interval. Other apps' tunneled traffic is charged to Lantern's UID because Lantern sends it. UID percentages use the device's cellular kernel active time as the denominator.",
			BurstJoinGapS:         radioBurstJoinGap.Seconds(),
			MinPeriodOccurrences:  minPeriodOccurrences,
			SampleRule:            "Deltas use the later sample timestamp. Active cellular samples are untunneled with zero tun0 packets, tunneled with positive tun0 packets, and unknown when the tun0 delta is unavailable. Untunneled traffic may come from Lantern, other apps, or the system.",
			StretchRule:           "Attribution clips aligned stretches to [t.start, t.end]. A stretch takes the class of the first active sample within the start tolerance of its original history start and no later than its clipped end. With no such sample, the start is unknown. Stretch attribution requires UTC alignment.",
			PeriodRule:            "Join nearby active samples into bursts during the measurement window. Use bursts whose samples all have a known zero tun0 delta and are classified as untunneled_unlogged. Histogram consecutive eligible burst starts by gap rounded to seconds.",
		},
		Stretches:                   []radioStretch{},
		UntunneledInterBurstPeriods: []burstPeriod{},
	}
	var alignedSpans []radioOffsetStretch
	if offsetKnown {
		seconds := int(offset.Seconds())
		a.PhoneUTCOffsetS = &seconds
		if !history.reset.IsZero() {
			reset := history.reset.Add(-offset)
			a.HistoryReset = &reset
			alignedSpans = history.stretches
		}
	}

	timeline := slices.Clone(events)
	for _, conn := range connections {
		timeline = append(timeline, analysisEvent{
			Time: conn.Time, Kind: "app_connection", Network: conn.Network, Protocol: conn.Protocol,
			OutboundTag: conn.OutboundTag, Destination: conn.Destination,
		})
	}
	slices.SortStableFunc(timeline, func(a, b analysisEvent) int { return a.Time.Compare(b.Time) })
	samples := classifyRadioSamples(deltas, timeline, cycles, sockets)
	var totalByCause radioCauseDurations
	for _, span := range alignedSpans {
		historyStart := a.HistoryReset.Add(span.start)
		start, end := historyStart, a.HistoryReset.Add(span.end)
		if start.Before(window.Start) {
			start = window.Start
		}
		if end.After(window.End) {
			end = window.End
		}
		if !end.After(start) {
			continue
		}
		stretch := radioStretch{
			StartOffsetS: start.Sub(*a.HistoryReset).Seconds(), EndOffsetS: end.Sub(*a.HistoryReset).Seconds(),
			Start: &start, End: &end, DurationS: end.Sub(start).Seconds(),
			OpenAtHistoryEnd: span.openAtEnd, StartedBy: "unknown", Events: []analysisEvent{},
		}
		populateRadioStretch(&stretch, historyStart, deltas, timeline)
		byCause := radioSecondsByCause(samples, start, end)
		stretch.ByCause = byCause.shares()
		for cause, duration := range byCause {
			totalByCause[cause] += duration
		}
		a.RadioOnS += stretch.DurationS
		a.UntunneledActiveSamples += stretch.UntunneledSamples
		a.TunneledActiveSamples += stretch.TunneledSamples
		a.UnknownActiveSamples += stretch.UnknownSamples
		switch stretch.StartedBy {
		case "untunneled":
			a.UntunneledStartedS += stretch.DurationS
		case "tunneled":
			a.TunneledStartedS += stretch.DurationS
		default:
			a.UnknownStartedS += stretch.DurationS
		}
		a.Stretches = append(a.Stretches, stretch)
	}
	a.ByCause = totalByCause.shares()
	bursts := unloggedUntunneledBursts(samples, window.Start, window.End)
	a.UnloggedUntunneledBursts = len(bursts)
	a.UntunneledInterBurstGaps = max(len(bursts)-1, 0)
	periods := make(map[int]int)
	for i := 1; i < len(bursts); i++ {
		seconds := int(math.Round(bursts[i].Sub(bursts[i-1]).Seconds()))
		periods[seconds]++
	}
	for seconds, count := range periods {
		a.UntunneledInterBurstPeriods = append(a.UntunneledInterBurstPeriods, burstPeriod{seconds, count})
	}
	slices.SortFunc(a.UntunneledInterBurstPeriods, func(a, b burstPeriod) int { return a.Seconds - b.Seconds })
	for _, period := range a.UntunneledInterBurstPeriods {
		if period.Occurrences >= minPeriodOccurrences && (a.DominantUntunneledPeriod == nil || period.Occurrences > a.DominantUntunneledPeriod.Occurrences) {
			a.DominantUntunneledPeriod = &period
		}
	}
	return a
}

// modelRadioHistory estimates the LTE radio-on stretches the window's traffic
// would cause: on from each sample with packets until radioTail after it.
// Stretches are offsets from start, clipped to the window; the reset time is
// start in phone-local time, as batterystats would give it.
func modelRadioHistory(deltas []netdevDelta, start, end time.Time, offset time.Duration) batteryHistory {
	history := batteryHistory{reset: start.Add(offset)}
	var total time.Duration
	for _, delta := range deltas {
		if delta.cellPackets == 0 || !inAnalysisWindow(delta.at, start, end) {
			continue
		}
		from := delta.at.Sub(start)
		to := min(from+radioTail, end.Sub(start))
		if n := len(history.stretches); n > 0 && from <= history.stretches[n-1].end {
			total += to - history.stretches[n-1].end
			history.stretches[n-1].end = to
			continue
		}
		total += to - from
		history.stretches = append(history.stretches, radioOffsetStretch{start: from, end: to})
	}
	history.active = new(total.Seconds())
	return history
}

func populateRadioStretch(stretch *radioStretch, historyStart time.Time, deltas []netdevDelta, events []analysisEvent) {
	start, end := *stretch.Start, *stretch.End
	first := netdevIndexAt(deltas, historyStart.Add(-radioSampleTolerance))
	latestStarter := historyStart.Add(radioSampleTolerance)
	var pickedStarter bool
	for _, delta := range deltas[first:] {
		if delta.at.After(end) {
			break
		}
		if delta.cellPackets > 0 && !pickedStarter && !delta.at.After(latestStarter) {
			stretch.StartedBy = radioSampleClass(delta)
			pickedStarter = true
		}
		if delta.at.Before(start) {
			continue
		}
		stretch.CellPackets += delta.cellPackets
		stretch.CellBytes += delta.cellBytes
		stretch.TunPackets += delta.tunPackets
		if delta.cellPackets == 0 {
			continue
		}
		switch radioSampleClass(delta) {
		case "untunneled":
			stretch.UntunneledSamples++
		case "tunneled":
			stretch.TunneledSamples++
		default:
			stretch.UnknownSamples++
		}
	}

	for _, event := range events[radioEventIndexAt(events, start):] {
		if event.Time.After(end) {
			break
		}
		stretch.Events = append(stretch.Events, event)
	}
}

func radioSampleClass(delta netdevDelta) string {
	switch {
	case !delta.tunKnown:
		return "unknown"
	case delta.tunPackets > 0:
		return "tunneled"
	default:
		return "untunneled"
	}
}

func netdevIndexAt(deltas []netdevDelta, at time.Time) int {
	i, _ := slices.BinarySearchFunc(deltas, at, func(d netdevDelta, t time.Time) int { return d.at.Compare(t) })
	return i
}

func radioEventIndexAt(events []analysisEvent, at time.Time) int {
	i, _ := slices.BinarySearchFunc(events, at, func(e analysisEvent, t time.Time) int { return e.Time.Compare(t) })
	return i
}
