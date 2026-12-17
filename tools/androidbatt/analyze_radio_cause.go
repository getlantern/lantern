package main

import (
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"
)

const (
	radioTail      = 11500 * time.Millisecond
	probeCycleGap  = 30 * time.Second
	probeCycleTail = 15 * time.Second
)

const (
	radioTunneled = iota
	radioProbeCycle
	radioConfigFetch
	radioUserMessage
	radioDatacap
	radioControlConnection
	radioTransport
	radioAppConnection
	radioProbeUDPSocket
	radioUntunneledUnlogged
	radioUnexplained
	radioCauseCount
)

var radioCauses = [radioCauseCount]struct{ key, label string }{
	radioTunneled:           {"tunneled", "tunneled"},
	radioProbeCycle:         {"probe_cycle", "probe cycles"},
	radioConfigFetch:        {"config_fetch", "config fetches"},
	radioUserMessage:        {"user_message_fetch", "user-message polls"},
	radioDatacap:            {"datacap", "datacap stream"},
	radioControlConnection:  {"control_connection", "control-plane connections"},
	radioTransport:          {"transport", "transport events"},
	radioAppConnection:      {"app_connection", "app connections"},
	radioProbeUDPSocket:     {"probe_udp_socket", "probe-opened UDP sockets"},
	radioUntunneledUnlogged: {"untunneled_unlogged", "untunneled unlogged"},
	radioUnexplained:        {"unexplained", "unexplained"},
}

type radioCauseDurations [radioCauseCount]time.Duration

type radioCauseShare struct {
	Seconds float64 `json:"radio_on_s"`
	Percent float64 `json:"radio_on_percent"`
}

func (d radioCauseDurations) shares() map[string]radioCauseShare {
	var total time.Duration
	for _, duration := range d {
		total += duration
	}
	shares := make(map[string]radioCauseShare, radioCauseCount)
	for i, cause := range radioCauses {
		var percent float64
		if total > 0 {
			percent = 100 * float64(d[i]) / float64(total)
		}
		shares[cause.key] = radioCauseShare{Seconds: d[i].Seconds(), Percent: percent}
	}
	return shares
}

type classifiedRadioSample struct {
	netdevDelta
	cause int
}

type probeCycle struct {
	Start time.Time `json:"start"`
	End   time.Time `json:"end"`
	Dials int       `json:"dials"`
}

func groupProbeCycles(events []analysisEvent) []probeCycle {
	cycles := []probeCycle{}
	var lastDial time.Time
	for _, event := range events {
		if event.Kind != "probe_dial" {
			continue
		}
		if len(cycles) == 0 || event.Time.Sub(lastDial) > probeCycleGap {
			cycles = append(cycles, probeCycle{Start: event.Time.Add(-radioEventTolerance)})
		}
		cycle := &cycles[len(cycles)-1]
		cycle.End = event.Time.Add(probeCycleTail)
		cycle.Dials++
		lastDial = event.Time
	}
	return cycles
}

func classifyRadioSamples(deltas []netdevDelta, events []analysisEvent, cycles []probeCycle, sockets []udpSocket) []classifiedRadioSample {
	var samples []classifiedRadioSample
	for _, delta := range deltas {
		if delta.cellPackets == 0 {
			continue
		}
		for len(cycles) > 0 && cycles[0].End.Before(delta.at) {
			cycles = cycles[1:]
		}
		cause := radioUntunneledUnlogged
		switch {
		case !delta.tunKnown:
			cause = radioUnexplained
		case delta.tunPackets > 0:
			cause = radioTunneled
		case len(cycles) > 0 && !delta.at.Before(cycles[0].Start):
			cause = radioProbeCycle
		default:
			for _, event := range events[radioEventIndexAt(events, delta.at.Add(-radioEventTolerance)):] {
				if event.Time.After(delta.at.Add(radioEventTolerance)) {
					break
				}
				// A user-message poll is logged when it completes, after its packets.
				if event.Time.After(delta.at) && event.Kind != "user_message_fetch" {
					continue
				}
				switch event.Kind {
				case "config_fetch":
					cause = min(cause, radioConfigFetch)
				case "user_message_fetch":
					cause = min(cause, radioUserMessage)
				case "datacap":
					cause = min(cause, radioDatacap)
				case "control_connection":
					cause = min(cause, radioControlConnection)
				case "transport_created", "transport_closed":
					cause = min(cause, radioTransport)
				case "app_connection":
					cause = min(cause, radioAppConnection)
				}
			}
			if cause == radioUntunneledUnlogged && probeSocketOpen(sockets, delta.at) {
				cause = radioProbeUDPSocket
			}
		}
		samples = append(samples, classifiedRadioSample{delta, cause})
	}
	return samples
}

func probeSocketOpen(sockets []udpSocket, at time.Time) bool {
	for _, s := range sockets {
		if s.ProbeCycle && s.openDuring(at) {
			return true
		}
	}
	return false
}

func radioSecondsByCause(samples []classifiedRadioSample, start, end time.Time) radioCauseDurations {
	var totals radioCauseDurations
	next := sort.Search(len(samples), func(i int) bool { return !samples[i].at.Before(start.Add(-radioTail)) })
	for at := start; at.Before(end); at = at.Add(time.Second) {
		for next < len(samples) && !samples[next].at.After(at) {
			next++
		}
		cause := radioUnexplained
		if next > 0 && at.Sub(samples[next-1].at) <= radioTail {
			cause = samples[next-1].cause
		}
		totals[cause] += min(time.Second, end.Sub(at))
	}
	return totals
}

func unloggedUntunneledBursts(samples []classifiedRadioSample, start, end time.Time) []time.Time {
	var bursts []time.Time
	var first, last time.Time
	var unlogged bool
	for _, sample := range samples {
		if !inAnalysisWindow(sample.at, start, end) {
			continue
		}
		isUnlogged := sample.tunKnown && sample.cause == radioUntunneledUnlogged
		if first.IsZero() || sample.at.Sub(last) > radioBurstJoinGap {
			if unlogged {
				bursts = append(bursts, first)
			}
			first, unlogged = sample.at, isUnlogged
		} else {
			unlogged = unlogged && isUnlogged
		}
		last = sample.at
	}
	if unlogged {
		bursts = append(bursts, first)
	}
	return bursts
}

func radioVerdict(a radioAttribution, percent *float64) string {
	var android string
	if a.LanternRadioActivePercent != nil {
		android = fmt.Sprintf(" Android charged %.0f%% of radio-active time to Lantern's UID.", *a.LanternRadioActivePercent)
	}
	if a.RadioOnS == 0 {
		return "No radio-on time was available for attribution." + android
	}
	order := make([]int, radioCauseCount)
	for i := range order {
		order[i] = i
	}
	slices.SortStableFunc(order, func(i, j int) int {
		x, y := a.ByCause[radioCauses[i].key], a.ByCause[radioCauses[j].key]
		switch {
		case x.Seconds > y.Seconds:
			return -1
		case x.Seconds < y.Seconds:
			return 1
		default:
			return 0
		}
	})
	var labels []string
	for _, i := range order {
		cause := radioCauses[i]
		share := a.ByCause[cause.key]
		if share.Seconds == 0 {
			continue
		}
		label := cause.label
		period := a.DominantUntunneledPeriod
		if i == radioUntunneledUnlogged && period != nil && period.Seconds >= 9 && period.Seconds <= 11 &&
			period.Occurrences*2 > a.UntunneledInterBurstGaps {
			label += " (keepalive-like, ~10 s period, consistent with a QUIC/Hysteria2 keepalive)"
		}
		labels = append(labels, fmt.Sprintf("%s %.1f%%", label, share.Percent))
	}
	radioOn := fmt.Sprintf("Radio on %.1f s", a.RadioOnS)
	if percent != nil {
		radioOn = fmt.Sprintf("Radio on %.1f%%", *percent)
	}
	return radioOn + ": " + strings.Join(labels, ", ") + "." + android
}
