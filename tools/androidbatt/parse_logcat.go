package main

import (
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

type logcatLine struct {
	local, pid, tag, message string
}

type goLogLine struct {
	logcatLine
	at time.Time
}

var (
	logcatPrefix      = regexp.MustCompile(`^([0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+)\s+([0-9]+)\s+[0-9]+\s+[VDIWEFAS]\s+([^:]+?)\s*:\s?(.*)$`)
	logfmtField       = regexp.MustCompile(`(?:^|\s)([^\s=]+)=("(?:[^"\\]|\\.)*"|\S*)`)
	connectionMessage = regexp.MustCompile(`^(inbound|outbound)( packet| UoT packet)? connection (to|from) (.+)$`)
	transportMessage  = regexp.MustCompile(`(?i)^([a-z0-9_-]+) transport (created|closed)(?:\b|$)`)
	closeMessage      = regexp.MustCompile(`^(?:(?:connection|packet) (?:upload|download) (?:finished|closed)\b|connection (?:upload|download) handshake: |open (?:packet )?connection to |listen packet connection using |report handshake success)`)
	logcatIdentical   = regexp.MustCompile(`\bidentical [0-9]+ lines?\b`)
	logcatDropped     = regexp.MustCompile(`\b(?:dropped [0-9]+|[0-9]+ dropped)\b`)
	logcatMarkerPID   = regexp.MustCompile(`(?i)\bpid\s*[=:]?\s*([0-9]+)\b`)
)

func parseLogcatLine(line string) (logcatLine, bool) {
	match := logcatPrefix.FindStringSubmatch(strings.TrimRight(line, "\r\n"))
	if match == nil {
		return logcatLine{}, false
	}
	return logcatLine{local: match[1], pid: match[2], tag: match[3], message: match[4]}, true
}

func extractGoLog(raw string) string {
	seen := make(map[string]bool)
	var out strings.Builder
	for line := range strings.Lines(raw) {
		if !strings.Contains(line, "GoLog") {
			continue
		}
		line = strings.TrimRight(line, "\r\n")
		entry, ok := parseLogcatLine(line)
		if ok && entry.tag == "GoLog" && !seen[line] {
			seen[line] = true
			out.WriteString(line)
			out.WriteByte('\n')
		}
	}
	return out.String()
}

func parseGoLog(raw string) []goLogLine {
	var logs []goLogLine
	for line := range strings.Lines(raw) {
		entry, ok := parseLogcatLine(line)
		if !ok || entry.tag != "GoLog" {
			continue
		}
		var at time.Time
		for _, field := range logfmtField.FindAllStringSubmatch(entry.message, -1) {
			if field[1] == "time" {
				at, _ = time.Parse("2006-01-02 15:04:05.999999999 UTC", strings.Trim(field[2], "\""))
				break
			}
		}
		logs = append(logs, goLogLine{entry, at})
	}
	return logs
}

// goLogLevel returns the line's own level field, not one quoted inside its
// message.
func goLogLevel(message string) string {
	for _, field := range logfmtField.FindAllStringSubmatch(message, -1) {
		if field[1] == "level" {
			return field[2]
		}
	}
	return ""
}

func parsePhoneTime(local string, reference time.Time) time.Time {
	parsed, err := time.Parse("01-02 15:04:05.999999999", local)
	if err != nil {
		return time.Time{}
	}
	year := reference.Year()
	var best time.Time
	for _, y := range []int{year, year - 1, year + 1} {
		at := time.Date(y, parsed.Month(), parsed.Day(), parsed.Hour(), parsed.Minute(), parsed.Second(), parsed.Nanosecond(), time.UTC)
		if at.Day() == parsed.Day() && (best.IsZero() || at.Sub(reference).Abs() < best.Sub(reference).Abs()) {
			best = at
		}
	}
	return best
}

func derivePhoneUTCOffset(logs []goLogLine) (time.Duration, bool) {
	counts := make(map[time.Duration]int)
	var best time.Duration
	for _, entry := range logs {
		if entry.at.IsZero() {
			continue
		}
		local := parsePhoneTime(entry.local, entry.at)
		if local.IsZero() {
			continue
		}
		difference := local.Sub(entry.at)
		offset := difference.Round(time.Minute)
		if offset.Abs() > 14*time.Hour || (offset-difference).Abs() > 5*time.Second {
			continue
		}
		counts[offset]++
		if counts[offset] > counts[best] {
			best = offset
		}
	}
	return best, counts[best] > 0
}

type logcatStreamStatus struct {
	Restarts   int  `json:"restarts"`
	EndedEarly bool `json:"ended_early"`
}

type logcatHealth struct {
	GoLogLines     int                 `json:"golog_lines"`
	First          *time.Time          `json:"first_time"`
	Last           *time.Time          `json:"last_time"`
	CoversWindow   bool                `json:"covers_window"`
	ChattyMarkers  int                 `json:"lantern_chatty_markers"`
	DroppedMarkers int                 `json:"lantern_dropped_markers"`
	BufferMarkers  int                 `json:"mid_file_buffer_markers"`
	Stream         *logcatStreamStatus `json:"logcat_stream,omitempty"`
	Gaps           []string            `json:"gaps"`
}

func checkLogcat(raw string, logs int, start, end time.Time, offset time.Duration, offsetKnown bool, pids map[string]bool, stream *logcatStreamStatus) logcatHealth {
	health := logcatHealth{GoLogLines: logs, Stream: stream, Gaps: []string{}}
	buffers := make(map[string]bool)
	localStart := start.Add(offset)
	for line := range strings.Lines(raw) {
		if buffer, ok := strings.CutPrefix(strings.TrimSpace(line), "--------- beginning of "); ok {
			if buffers[buffer] {
				health.BufferMarkers++
			}
			buffers[buffer] = true
			continue
		}
		entry, ok := parseLogcatLine(line)
		if !ok {
			continue
		}
		if offsetKnown {
			local := parsePhoneTime(entry.local, localStart)
			if !local.IsZero() {
				at := local.Add(-offset)
				if health.First == nil || at.Before(*health.First) {
					health.First = &at
				}
				if health.Last == nil || at.After(*health.Last) {
					health.Last = &at
				}
			}
		}
		lower := strings.ToLower(entry.message)
		if pids[entry.pid] && (strings.EqualFold(entry.tag, "chatty") || logcatIdentical.MatchString(lower)) {
			health.ChattyMarkers++
		}
		if logcatDropped.MatchString(lower) {
			pid := entry.pid
			if match := logcatMarkerPID.FindStringSubmatch(lower); match != nil {
				pid = match[1]
			}
			if pids[pid] {
				health.DroppedMarkers++
			}
		}
	}
	switch {
	case strings.TrimSpace(raw) == "":
		health.Gaps = append(health.Gaps, "logcat.txt is missing or empty")
	case !offsetKnown:
		health.Gaps = append(health.Gaps, "phone UTC offset unavailable for logcat coverage")
	case health.First == nil:
		health.Gaps = append(health.Gaps, "logcat has no usable threadtime timestamps")
	default:
		if health.First.After(start) {
			health.Gaps = append(health.Gaps, "logcat starts after the window")
		}
		if health.Last.Before(end) {
			health.Gaps = append(health.Gaps, "logcat ends before the window")
		}
		health.CoversWindow = !health.First.After(start) && !health.Last.Before(end)
	}
	for _, marker := range []struct {
		count  int
		reason string
	}{
		{health.ChattyMarkers, "Lantern chatty/identical-lines markers"},
		{health.DroppedMarkers, "Lantern dropped-lines markers"},
		{health.BufferMarkers, "repeated logcat buffer headers"},
	} {
		if marker.count > 0 {
			health.Gaps = append(health.Gaps, marker.reason+" ("+strconv.Itoa(marker.count)+")")
		}
	}
	if stream != nil {
		if stream.Restarts > 0 {
			health.Gaps = append(health.Gaps, "logcat stream restarted ("+strconv.Itoa(stream.Restarts)+")")
		}
		if stream.EndedEarly {
			health.Gaps = append(health.Gaps, "logcat stream ended early")
		}
	}
	return health
}

type analysisEvent struct {
	Time        time.Time `json:"time"`
	Kind        string    `json:"kind"`
	Message     string    `json:"message,omitempty"`
	Network     string    `json:"network,omitempty"`
	Protocol    string    `json:"protocol,omitempty"`
	OutboundTag string    `json:"outbound_tag,omitempty"`
	Destination string    `json:"destination,omitempty"`
}

type appConnection struct {
	Time        time.Time `json:"time"`
	ID          string    `json:"id"`
	Network     string    `json:"network"`
	OutboundTag string    `json:"outbound_tag"`
	Protocol    string    `json:"protocol"`
	Server      string    `json:"server"`
	Destination string    `json:"destination"`
	// Closed is when the last of the connection's directions ended, nil
	// when the log has no close for it, as below debug level.
	Closed *time.Time `json:"closed_time,omitempty"`
}

type carrierSegment struct {
	First       time.Time `json:"first_time"`
	Last        time.Time `json:"last_time"`
	OutboundTag string    `json:"outbound_tag"`
	Protocol    string    `json:"protocol"`
	Server      string    `json:"server"`
	TCP         int       `json:"tcp"`
	UDP         int       `json:"udp"`
}

func parseGoLogActivity(logs []goLogLine, reference time.Time, offset time.Duration, offsetKnown bool, pids map[string]bool) ([]appConnection, []analysisEvent, []time.Time) {
	logs = slices.Clone(logs)
	for i := range logs {
		if logs[i].at.IsZero() && offsetKnown {
			local := parsePhoneTime(logs[i].local, reference.Add(offset))
			if !local.IsZero() {
				logs[i].at = local.Add(-offset)
			}
		}
	}
	slices.SortStableFunc(logs, func(a, b goLogLine) int { return a.at.Compare(b.at) })
	type connectionKey struct{ pid, id string }
	inbound := make(map[connectionKey]string)
	matched := make(map[connectionKey]int)
	connections := []appConnection{}
	events := []analysisEvent{}
	var apiDials []time.Time
	for _, entry := range logs {
		if entry.at.IsZero() || (len(pids) > 0 && !pids[entry.pid]) {
			continue
		}
		var message, tag, id string
		var hasID bool
		for _, field := range logfmtField.FindAllStringSubmatch(entry.message, -1) {
			switch field[1] {
			case "msg":
				message = unquoteLogValue(field[2])
			case "tag":
				tag = unquoteLogValue(field[2])
			case "id":
				id, hasID = unquoteLogValue(field[2]), true
			}
		}
		if connection := connectionMessage.FindStringSubmatch(message); connection != nil {
			key := connectionKey{entry.pid, id}
			network := "tcp"
			if connection[2] != "" {
				network = "udp"
			}
			switch {
			case connection[1] == "inbound" && id != "" && strings.HasPrefix(tag, "inbound/tun"):
				inbound[key] = network
			case connection[1] == "inbound" && connection[3] == "from" && id != "" && strings.HasSuffix(tag, "[bypass-in]"):
				events = append(events, analysisEvent{Time: entry.at, Kind: "control_connection", Network: network})
			case connection[1] == "outbound" && connection[3] == "to":
				protocol, server := splitOutboundTag(tag)
				if connection[2] == "" && connection[4] == "api.iantem.io:80" {
					apiDials = append(apiDials, entry.at)
				}
				switch {
				case id != "" && inbound[key] != "" && matched[key] == 0 && protocol != "":
					connections = append(connections, appConnection{
						Time: entry.at, ID: id, Network: inbound[key], OutboundTag: tag,
						Protocol: protocol, Server: server, Destination: connection[4],
					})
					matched[key] = len(connections)
				case !hasID && connection[2] == "":
					events = append(events, analysisEvent{
						Time: entry.at, Kind: "probe_dial", Protocol: protocol, OutboundTag: tag, Destination: connection[4],
					})
				}
			}
			continue
		}
		if closeMessage.MatchString(message) {
			if i := matched[connectionKey{entry.pid, id}]; i > 0 && (connections[i-1].Closed == nil || entry.at.After(*connections[i-1].Closed)) {
				connections[i-1].Closed = &entry.at
			}
			continue
		}
		event := analysisEvent{Time: entry.at, Message: message}
		lower := strings.ToLower(message)
		switch {
		case strings.HasPrefix(lower, "background probing started"):
			event.Kind = "probing_started"
		case strings.HasPrefix(lower, "background probing stopped"):
			event.Kind = "probing_stopped"
		case strings.HasPrefix(lower, "fetching config"):
			event.Kind = "config_fetch"
		case strings.HasPrefix(lower, "user-message fetch completed"), strings.HasPrefix(lower, "user-message fetch failed"):
			event.Kind = "user_message_fetch"
		case strings.HasPrefix(lower, "connected to datacap sse stream"), strings.HasPrefix(lower, "datacap updated"):
			event.Kind = "datacap"
		default:
			if transport := transportMessage.FindStringSubmatch(message); transport != nil {
				event.Kind = "transport_" + strings.ToLower(transport[2])
				event.Protocol = strings.ToLower(transport[1])
			}
		}
		if event.Kind != "" {
			events = append(events, event)
		}
	}
	return connections, events, apiDials
}

func unquoteLogValue(value string) string {
	if strings.HasPrefix(value, "\"") {
		if decoded, err := strconv.Unquote(value); err == nil {
			return decoded
		}
	}
	return value
}

func splitOutboundTag(tag string) (protocol, server string) {
	tag, ok := strings.CutPrefix(tag, "outbound/")
	if !ok {
		return "", ""
	}
	protocol, server, _ = strings.Cut(tag, "[")
	server = strings.TrimSuffix(server, "]")
	if server != "" && (strings.HasPrefix(protocol, server+"-") ||
		(isNonProxyOutboundType(server) && !isNonProxyOutboundType(protocol))) {
		protocol, server = server, protocol
	}
	return protocol, server
}

func isNonProxyOutboundType(value string) bool {
	switch value {
	case "selector", "urltest", "mutableselector", "mutableautoselect", "direct", "block":
		return true
	default:
		return false
	}
}

func groupCarriers(connections []appConnection) []carrierSegment {
	carriers := []carrierSegment{}
	for _, conn := range connections {
		if len(carriers) == 0 || carriers[len(carriers)-1].Protocol != conn.Protocol || carriers[len(carriers)-1].Server != conn.Server {
			carriers = append(carriers, carrierSegment{
				First: conn.Time, OutboundTag: conn.OutboundTag, Protocol: conn.Protocol, Server: conn.Server,
			})
		}
		segment := &carriers[len(carriers)-1]
		segment.Last = conn.Time
		if conn.Network == "tcp" {
			segment.TCP++
		} else {
			segment.UDP++
		}
	}
	return carriers
}
