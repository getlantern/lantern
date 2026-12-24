package main

import (
	"slices"
	"strconv"
	"strings"
	"time"
)

type netdevCounter struct {
	packets, bytes uint64
}

type netdevSnapshot struct {
	at         time.Time
	interfaces map[string]netdevCounter
	// udpSampled reports whether the sample listed UDP sockets, in udp.
	udpSampled bool
	udp        []udpRow
}

type netdevDelta struct {
	at          time.Time
	cellPackets uint64
	cellBytes   uint64
	tunPackets  uint64
	tunKnown    bool
}

type netdevGap struct {
	first, last time.Time
}

func parseNetdev(raw string) []netdevSnapshot {
	var snapshots []netdevSnapshot
	var interfaces map[string]netdevCounter
	for line := range strings.Lines(raw) {
		line = strings.TrimSpace(line)
		if value, ok := strings.CutPrefix(line, "T "); ok {
			interfaces = nil
			at, err := parseNetdevTime(value)
			if err == nil {
				interfaces = make(map[string]netdevCounter)
				snapshots = append(snapshots, netdevSnapshot{at: at, interfaces: interfaces})
			}
			continue
		}
		if interfaces == nil {
			continue
		}
		// U alone starts the sample's socket list; each socket row follows as U ROW.
		if line == "U" {
			snapshots[len(snapshots)-1].udpSampled = true
			continue
		}
		if row, ok := strings.CutPrefix(line, "U "); ok {
			if udp, ok := parseUDPRow(row); ok {
				snapshots[len(snapshots)-1].udp = append(snapshots[len(snapshots)-1].udp, udp)
			}
			continue
		}
		name, row, ok := strings.Cut(line, ":")
		fields := strings.Fields(row)
		if !ok || len(fields) < 10 {
			continue
		}
		rxBytes, err1 := strconv.ParseUint(fields[0], 10, 64)
		rxPackets, err2 := strconv.ParseUint(fields[1], 10, 64)
		txBytes, err3 := strconv.ParseUint(fields[8], 10, 64)
		txPackets, err4 := strconv.ParseUint(fields[9], 10, 64)
		if err1 == nil && err2 == nil && err3 == nil && err4 == nil {
			interfaces[strings.TrimSpace(name)] = netdevCounter{rxPackets + txPackets, rxBytes + txBytes}
		}
	}
	slices.SortStableFunc(snapshots, func(a, b netdevSnapshot) int { return a.at.Compare(b.at) })
	return snapshots
}

func parseNetdevTime(value string) (time.Time, error) {
	seconds, fraction, _ := strings.Cut(strings.TrimSpace(value), ".")
	sec, err := strconv.ParseInt(seconds, 10, 64)
	if err != nil {
		return time.Time{}, err
	}
	fraction = (fraction + "000000000")[:9]
	ns, err := strconv.ParseInt(fraction, 10, 64)
	if err != nil {
		return time.Time{}, err
	}
	return time.Unix(sec, ns).UTC(), nil
}

func inferCellInterface(snapshots []netdevSnapshot) string {
	totals := make(map[string]uint64)
	for i, current := range snapshots {
		for name, counter := range current.interfaces {
			if name == "lo" || strings.HasPrefix(name, "tun") || strings.HasPrefix(name, "wlan") || strings.HasPrefix(name, "swlan") {
				continue
			}
			total := totals[name]
			if i > 0 {
				if previous, ok := snapshots[i-1].interfaces[name]; ok && counter.packets >= previous.packets {
					total += counter.packets - previous.packets
				}
			}
			totals[name] = total
		}
	}
	var selected string
	for name, packets := range totals {
		if selected == "" || packets > totals[selected] || (packets == totals[selected] && name < selected) {
			selected = name
		}
	}
	return selected
}

func netdevDeltas(snapshots []netdevSnapshot, iface string) []netdevDelta {
	var deltas []netdevDelta
	for i := 1; i < len(snapshots); i++ {
		a, b := snapshots[i-1], snapshots[i]
		cellA, okA := a.interfaces[iface]
		cellB, okB := b.interfaces[iface]
		if !okA || !okB || cellB.packets < cellA.packets || cellB.bytes < cellA.bytes || !b.at.After(a.at) {
			continue
		}
		delta := netdevDelta{at: b.at, cellPackets: cellB.packets - cellA.packets, cellBytes: cellB.bytes - cellA.bytes}
		tunA, okA := a.interfaces["tun0"]
		tunB, okB := b.interfaces["tun0"]
		if okA && okB && tunB.packets >= tunA.packets && tunB.bytes >= tunA.bytes {
			delta.tunKnown = true
			delta.tunPackets = tunB.packets - tunA.packets
		}
		deltas = append(deltas, delta)
	}
	return deltas
}

func wifiPacketsIncreased(snapshots []netdevSnapshot, start, end time.Time) bool {
	var first, last uint64
	var found bool
	for _, snapshot := range snapshots {
		if snapshot.at.After(end) {
			break
		}
		counter, ok := snapshot.interfaces["wlan0"]
		if !ok || snapshot.at.Before(start) {
			continue
		}
		if !found {
			first = counter.packets
			found = true
		}
		last = counter.packets
	}
	return last > first
}

func missingTunnelSamples(snapshots []netdevSnapshot, start, end time.Time) []netdevGap {
	var gaps []netdevGap
	var missing bool
	for _, snapshot := range snapshots {
		if !inAnalysisWindow(snapshot.at, start, end) {
			continue
		}
		if _, ok := snapshot.interfaces["tun0"]; ok {
			missing = false
			continue
		}
		if !missing {
			gaps = append(gaps, netdevGap{first: snapshot.at})
			missing = true
		}
		gaps[len(gaps)-1].last = snapshot.at
	}
	return gaps
}

func longestCellSilence(deltas []netdevDelta, start, end time.Time) *float64 {
	var previous time.Time
	var longest *float64
	for _, delta := range deltas {
		if delta.cellPackets == 0 || !inAnalysisWindow(delta.at, start, end) {
			continue
		}
		if !previous.IsZero() {
			gap := delta.at.Sub(previous).Seconds()
			if longest == nil || gap > *longest {
				longest = &gap
			}
		}
		previous = delta.at
	}
	return longest
}
