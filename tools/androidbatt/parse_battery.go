package main

import (
	"encoding/csv"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

type batteryCheckin struct {
	uid                    int
	windowS                *float64
	startClockMS           *int64
	hasUIDStats            bool
	mobileBytes, wifiBytes *int64
	cpuUserMS, cpuSystemMS *int64
	drainMAh               *float64
	packagesByUID          map[int][]string
	mobileRadioByUID       map[int]mobileRadioCharge
}

type mobileRadioCharge struct {
	microseconds int64
	count        int64
}

func parseBatteryCheckin(raw, pkg string, uid int) batteryCheckin {
	var rows [][]string
	packages := make(map[int][]string)
	for line := range strings.Lines(raw) {
		if strings.HasPrefix(line, "9,h,") || strings.HasPrefix(line, "9,hsp,") {
			continue
		}
		row, err := csv.NewReader(strings.NewReader(line)).Read()
		if err != nil || len(row) < 5 {
			continue
		}
		rows = append(rows, row)
		if row[1] == "0" && row[2] == "i" && row[3] == "uid" && len(row) >= 6 && row[5] != "" {
			if n, err := strconv.Atoi(row[4]); err == nil && n >= 0 {
				packages[n] = append(packages[n], row[5])
				if uid == 0 && n > 0 && row[5] == pkg {
					uid = n
				}
			}
		}
	}

	result := batteryCheckin{
		uid: uid, packagesByUID: packages, mobileRadioByUID: make(map[int]mobileRadioCharge),
	}
	uidText := strconv.Itoa(uid)
	for _, row := range rows {
		if row[1] == "0" && row[2] == "l" && row[3] == "bt" {
			if len(row) >= 6 {
				if batteryRealtimeMS := parseUnsignedCounter(row[5]); batteryRealtimeMS != nil {
					result.windowS = new(float64(*batteryRealtimeMS) / 1000)
				}
			}
			if len(row) >= 10 {
				if clockMS := parseUnsignedCounter(row[9]); clockMS != nil && *clockMS > 0 {
					result.startClockMS = clockMS
				}
			}
		}
		if row[2] == "l" && row[3] == "nt" && len(row) >= 14 {
			n, err := strconv.Atoi(row[1])
			active, count := parseUnsignedCounter(row[12]), parseUnsignedCounter(row[13])
			if err == nil && n >= 0 && active != nil && count != nil {
				result.mobileRadioByUID[n] = mobileRadioCharge{*active, *count}
			}
		}
		if uid == 0 || row[1] != uidText || (row[2] != "l" && row[3] != "pwi") {
			continue
		}
		switch row[3] {
		case "nt":
			if len(row) >= 8 {
				result.mobileBytes = checkinPairSum(row[4], row[5])
				result.wifiBytes = checkinPairSum(row[6], row[7])
			}
			_, hasRadio := result.mobileRadioByUID[uid]
			result.hasUIDStats = result.hasUIDStats || result.mobileBytes != nil || result.wifiBytes != nil || hasRadio
		case "cpu":
			if len(row) >= 6 {
				result.cpuUserMS = parseUnsignedCounter(row[4])
				result.cpuSystemMS = parseUnsignedCounter(row[5])
			}
			result.hasUIDStats = result.hasUIDStats || result.cpuUserMS != nil || result.cpuSystemMS != nil
		case "pwi":
			if len(row) >= 6 && row[4] == "uid" {
				if n, err := strconv.ParseFloat(row[5], 64); err == nil && n >= 0 && !math.IsInf(n, 0) {
					result.drainMAh = &n
					result.hasUIDStats = true
				}
			}
		default:
			result.hasUIDStats = result.hasUIDStats || row[3] != ""
		}
	}
	return result
}

func checkinPairSum(a, b string) *int64 {
	x, y := parseUnsignedCounter(a), parseUnsignedCounter(b)
	if x == nil || y == nil {
		return nil
	}
	n := *x + *y
	return &n
}

func parseUnsignedCounter(s string) *int64 {
	n, err := strconv.ParseInt(s, 10, 64)
	if err != nil || n < 0 {
		return nil
	}
	return &n
}

type threadCounters struct {
	voluntary, involuntary, runtimeNS int64
}

type batteryThread struct {
	name      string
	count     *threadCounters
	startTick *int64
}

type threadMetric struct {
	TID                 string  `json:"tid"`
	Name                string  `json:"name"`
	Voluntary           int64   `json:"voluntary_context_switches"`
	Involuntary         int64   `json:"nonvoluntary_context_switches"`
	RuntimeNS           int64   `json:"cpu_runtime_ns"`
	ContextSwitchesPerS float64 `json:"context_switches_per_s"`
}

func parseBatteryThreads(raw string) map[string]batteryThread {
	threads := make(map[string]batteryThread)
	for line := range strings.Lines(raw) {
		fields := strings.Split(strings.TrimSpace(line), "|")
		if (len(fields) != 5 && len(fields) != 6) || fields[0] == "" {
			continue
		}
		v, nv, ns := parseUnsignedCounter(fields[2]), parseUnsignedCounter(fields[3]), parseUnsignedCounter(fields[4])
		thread := batteryThread{name: fields[1]}
		if len(fields) == 6 {
			thread.startTick = parseUnsignedCounter(fields[5])
		}
		if fields[1] != "" && v != nil && nv != nil && ns != nil {
			thread.count = &threadCounters{*v, *nv, *ns}
		}
		threads[fields[0]] = thread
	}
	return threads
}

func hasCompleteBatteryThread(threads map[string]batteryThread) bool {
	for _, thread := range threads {
		if thread.count != nil {
			return true
		}
	}
	return false
}

func compareBatteryThreads(start, end map[string]batteryThread, duration float64) (threadCounters, []threadMetric) {
	var totals threadCounters
	top := []threadMetric{}
	for tid, thread := range end {
		if thread.count == nil {
			continue
		}
		var base threadCounters
		if previous, ok := start[tid]; ok {
			if previous.count == nil {
				continue
			}
			countersMonotonic := thread.count.voluntary >= previous.count.voluntary &&
				thread.count.involuntary >= previous.count.involuntary && thread.count.runtimeNS >= previous.count.runtimeNS
			sameThread := thread.name == previous.name && countersMonotonic
			if thread.startTick != nil && previous.startTick != nil {
				sameThread = *thread.startTick == *previous.startTick
			}
			if sameThread {
				if !countersMonotonic {
					continue
				}
				base = *previous.count
			}
		}
		v := thread.count.voluntary - base.voluntary
		nv := thread.count.involuntary - base.involuntary
		ns := thread.count.runtimeNS - base.runtimeNS
		totals.voluntary += v
		totals.involuntary += nv
		totals.runtimeNS += ns
		top = append(top, threadMetric{tid, thread.name, v, nv, ns, float64(v+nv) / duration})
	}
	slices.SortFunc(top, func(a, b threadMetric) int {
		if a.ContextSwitchesPerS > b.ContextSwitchesPerS {
			return -1
		}
		if a.ContextSwitchesPerS < b.ContextSwitchesPerS {
			return 1
		}
		return strings.Compare(a.TID, b.TID)
	})
	return totals, top[:min(len(top), 6)]
}

type radioOffsetStretch struct {
	start, end time.Duration
	openAtEnd  bool
}

type batteryHistory struct {
	reset     time.Time
	stretches []radioOffsetStretch
	active    *float64
	percent   *float64
}

var (
	batteryDurationPart = regexp.MustCompile(`^([0-9]+)(ms|d|h|m|s)`)
	batteryActiveTime   = regexp.MustCompile(`^([0-9dhms ]+)(?:\(([0-9]+(?:\.[0-9]+)?)%\))?`)
	batteryNetworkTime  = regexp.MustCompile(`^(.+?)(?:\s*:\s*|\s+)((?:[0-9]+(?:ms|d|h|m|s)\s*)+|0)\s*(?:\(|$)`)
)

func parseBatteryDuration(s string) (time.Duration, bool) {
	var duration time.Duration
	s = strings.TrimSpace(strings.TrimPrefix(s, "+"))
	if s == "0" {
		return 0, true
	}
	if s == "" {
		return 0, false
	}
	for s != "" {
		part := batteryDurationPart.FindStringSubmatch(s)
		if part == nil {
			return 0, false
		}
		if part[2] == "d" {
			days, err := strconv.Atoi(part[1])
			if err != nil || days > 106751 {
				return 0, false
			}
			duration += time.Duration(days) * 24 * time.Hour
		} else {
			delta, err := time.ParseDuration(part[0])
			if err != nil {
				return 0, false
			}
			duration += delta
		}
		s = strings.TrimSpace(s[len(part[0]):])
	}
	return duration, true
}

type batteryNetworkDuration struct {
	name     string
	duration time.Duration
}

type batteryConditions struct {
	screenOn          *time.Duration
	hasCellularActive bool
	nonLTE            []batteryNetworkDuration
}

func parseBatteryConditions(raw string) batteryConditions {
	var conditions batteryConditions
	var inStats bool
	networkIndent := -1
	for rawLine := range strings.Lines(raw) {
		line := strings.TrimSpace(rawLine)
		if strings.HasPrefix(line, "Statistics since ") {
			if inStats {
				break
			}
			inStats = true
		}
		if !inStats || line == "" {
			continue
		}
		if value, ok := strings.CutPrefix(line, "Screen on:"); ok {
			duration, _, _ := strings.Cut(value, "(")
			if parsed, ok := parseBatteryDuration(duration); ok {
				conditions.screenOn = &parsed
			}
		}
		if value, ok := strings.CutPrefix(line, "Cellular kernel active time:"); ok {
			active, _ := parseBatteryActiveTime(value)
			conditions.hasCellularActive = conditions.hasCellularActive || active != nil
		}
		indent := len(rawLine) - len(strings.TrimLeft(rawLine, " \t"))
		switch strings.ToLower(line) {
		case "cellular radio access technology:", "phone data connection levels:", "phone data connection types:":
			networkIndent = indent
			continue
		}
		if indent <= networkIndent {
			networkIndent = -1
		}
		if networkIndent == -1 {
			continue
		}
		match := batteryNetworkTime.FindStringSubmatch(line)
		if match == nil {
			continue
		}
		switch strings.ToLower(match[1]) {
		case "lte", "lte_ca", "lte-ca", "lte ca", "none", "other", "oos":
			continue
		}
		if duration, ok := parseBatteryDuration(match[2]); ok {
			conditions.nonLTE = append(conditions.nonLTE, batteryNetworkDuration{match[1], duration})
		}
	}
	return conditions
}

func parseBatteryActiveTime(value string) (active, percent *float64) {
	match := batteryActiveTime.FindStringSubmatch(strings.TrimSpace(value))
	if match == nil {
		return nil, nil
	}
	if duration, ok := parseBatteryDuration(match[1]); ok {
		active = new(duration.Seconds())
	}
	if match[2] != "" {
		n, _ := strconv.ParseFloat(match[2], 64)
		percent = &n
	}
	return active, percent
}

func parseBatteryHistory(raw string) batteryHistory {
	var history batteryHistory
	var started, finished, on, sawTransition bool
	var start, last time.Duration
	for line := range strings.Lines(raw) {
		line = strings.TrimSpace(line)
		if value, ok := strings.CutPrefix(line, "Cellular kernel active time:"); ok {
			active, percent := parseBatteryActiveTime(value)
			if active != nil {
				history.active = active
			}
			if percent != nil {
				history.percent = percent
			}
		}
		if finished {
			continue
		}
		if _, reset, ok := strings.Cut(line, "RESET:TIME:"); ok && !started {
			history.reset, _ = time.Parse("2006-01-02-15-04-05", strings.TrimSpace(reset))
			started = true
		}
		if !started {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) == 0 {
			finished = true
			continue
		}
		offset, ok := parseBatteryDuration(fields[0])
		if !ok || offset < last {
			continue
		}
		last = offset
		for _, field := range fields[1:] {
			switch field {
			case "+mobile_radio":
				if !on {
					start, on = offset, true
				}
				sawTransition = true
			case "-mobile_radio":
				if on || !sawTransition {
					history.stretches = append(history.stretches, radioOffsetStretch{start: start, end: offset})
				}
				on, sawTransition = false, true
			}
		}
	}
	if on {
		history.stretches = append(history.stretches, radioOffsetStretch{start: start, end: last, openAtEnd: true})
	}
	return history
}
