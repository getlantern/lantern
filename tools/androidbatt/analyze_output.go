package main

import (
	"bytes"
	"cmp"
	"encoding/csv"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

func countAppConnections(connections []appConnection) []connectionCount {
	type key struct{ network, protocol string }
	totals := make(map[key]int)
	for _, conn := range connections {
		totals[key{conn.Network, conn.Protocol}]++
	}
	counts := []connectionCount{}
	for k, total := range totals {
		counts = append(counts, connectionCount{k.network, k.protocol, total})
	}
	slices.SortFunc(counts, func(a, b connectionCount) int {
		return cmp.Or(strings.Compare(a.Network, b.Network), strings.Compare(a.Protocol, b.Protocol))
	})
	return counts
}

func summaryNumber(n *float64, decimals int) string {
	if n == nil {
		return "n/a"
	}
	return strconv.FormatFloat(*n, 'f', decimals, 64)
}

func analysisTimeString(at *time.Time) string {
	if at == nil {
		return ""
	}
	return at.Format(time.RFC3339Nano)
}

func (a *analysis) resultJSON() ([]byte, error) {
	body, err := json.MarshalIndent(a, "", "  ")
	if err != nil {
		return nil, err
	}
	meta := []byte(a.Meta)
	if len(meta) == 0 {
		meta = []byte("null")
	}
	var out bytes.Buffer
	out.WriteString("{\n  \"meta\": ")
	out.Write(meta)
	out.WriteByte(',')
	out.Write(body[1:])
	out.WriteByte('\n')
	return out.Bytes(), nil
}

func (a *analysis) writeOutputs(dir string, events []analysisEvent) error {
	result, err := a.resultJSON()
	if err != nil {
		return err
	}
	stretches, err := a.stretchTSV()
	if err != nil {
		return err
	}
	for _, output := range []struct {
		name string
		data []byte
	}{
		{"appconns.tsv", a.connectionsTSV()},
		{"carriers.tsv", a.carriersTSV()},
		{"udpsockets.tsv", a.udpSocketsTSV()},
		{"radio_stretches.tsv", stretches},
		{"events.tsv", eventTSV(events)},
		{"README.md", []byte(runReadme)},
		{"summary.txt", []byte(a.summary())},
		{"result.json", result},
	} {
		if err := writeAnalysisFile(dir, output.name, output.data); err != nil {
			return err
		}
	}
	return nil
}

func writeAnalysisFile(dir, name string, data []byte) error {
	tmp, err := os.CreateTemp(dir, "."+name+".*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, writeErr := tmp.Write(data)
	closeErr := tmp.Close()
	if writeErr != nil {
		return writeErr
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp.Name(), filepath.Join(dir, name))
}

type analysisTSV struct {
	buffer bytes.Buffer
	writer *csv.Writer
}

var analysisTSVNewlines = strings.NewReplacer("\r", "\\r", "\n", "\\n")

func newAnalysisTSV(header ...string) *analysisTSV {
	tsv := &analysisTSV{}
	tsv.writer = csv.NewWriter(&tsv.buffer)
	tsv.writer.Comma = '\t'
	tsv.add(header...)
	return tsv
}

func (tsv *analysisTSV) add(columns ...string) {
	for i, column := range columns {
		columns[i] = analysisTSVNewlines.Replace(column)
	}
	tsv.writer.Write(columns)
}

func (tsv *analysisTSV) bytes() []byte {
	tsv.writer.Flush()
	return tsv.buffer.Bytes()
}

func (a *analysis) connectionsTSV() []byte {
	tsv := newAnalysisTSV("time", "id", "network", "outbound_tag", "protocol", "server", "destination", "closed_time")
	for _, c := range a.AppConnections {
		tsv.add(analysisTimeString(&c.Time), c.ID, c.Network, c.OutboundTag, c.Protocol, c.Server, c.Destination, analysisTimeString(c.Closed))
	}
	return tsv.bytes()
}

func (a *analysis) carriersTSV() []byte {
	tsv := newAnalysisTSV("first_time", "last_time", "outbound_tag", "protocol", "server", "tcp", "udp")
	for _, c := range a.Carriers {
		tsv.add(analysisTimeString(&c.First), analysisTimeString(&c.Last), c.OutboundTag, c.Protocol, c.Server, strconv.Itoa(c.TCP), strconv.Itoa(c.UDP))
	}
	return tsv.bytes()
}

func (a *analysis) stretchTSV() ([]byte, error) {
	header := []string{
		"start_time", "end_time", "start_offset_s", "end_offset_s", "duration_s", "open_at_history_end",
		"started_by", "cellular_packets", "cellular_bytes", "tun0_packets",
		"untunneled_active_samples", "tunneled_active_samples", "unknown_active_samples",
	}
	for _, cause := range radioCauses {
		header = append(header, cause.key+"_radio_on_s", cause.key+"_radio_on_percent")
	}
	tsv := newAnalysisTSV(append(header, "events_json")...)
	for _, span := range a.Attribution.Stretches {
		events, err := json.Marshal(span.Events)
		if err != nil {
			return nil, err
		}
		row := []string{analysisTimeString(span.Start), analysisTimeString(span.End),
			strconv.FormatFloat(span.StartOffsetS, 'f', 3, 64),
			strconv.FormatFloat(span.EndOffsetS, 'f', 3, 64),
			strconv.FormatFloat(span.DurationS, 'f', 3, 64),
			strconv.FormatBool(span.OpenAtHistoryEnd), span.StartedBy,
			strconv.FormatUint(span.CellPackets, 10), strconv.FormatUint(span.CellBytes, 10), strconv.FormatUint(span.TunPackets, 10),
			strconv.Itoa(span.UntunneledSamples), strconv.Itoa(span.TunneledSamples), strconv.Itoa(span.UnknownSamples),
		}
		for _, cause := range radioCauses {
			share := span.ByCause[cause.key]
			row = append(row, strconv.FormatFloat(share.Seconds, 'f', 3, 64), strconv.FormatFloat(share.Percent, 'f', 3, 64))
		}
		tsv.add(append(row, string(events))...)
	}
	return tsv.bytes(), nil
}

func eventTSV(events []analysisEvent) []byte {
	tsv := newAnalysisTSV("time", "kind", "protocol", "outbound_tag", "destination", "message")
	for _, event := range events {
		tsv.add(analysisTimeString(&event.Time), event.Kind, event.Protocol, event.OutboundTag, event.Destination, event.Message)
	}
	return tsv.bytes()
}

type timeSpan struct{ from, to time.Time }

// unionSeconds returns the seconds covered by at least one of spans.
func unionSeconds(spans []timeSpan) float64 {
	spans = slices.Clone(spans)
	slices.SortFunc(spans, func(a, b timeSpan) int { return a.from.Compare(b.from) })
	var total time.Duration
	var last time.Time
	for _, s := range spans {
		from := s.from
		if from.Before(last) {
			from = last
		}
		if from.Before(s.to) {
			total += s.to.Sub(from)
			last = s.to
		}
	}
	return total.Seconds()
}

// appConnectionOpenSeconds returns, per protocol, the seconds of [start, end)
// with at least one app connection open. A connection with no logged close
// counts as open until end.
func appConnectionOpenSeconds(connections []appConnection, start, end time.Time) map[string]float64 {
	spans := make(map[string][]timeSpan)
	for _, c := range connections {
		to := end
		if c.Closed != nil && c.Closed.Before(end) {
			to = *c.Closed
		}
		from := c.Time
		if from.Before(start) {
			from = start
		}
		if from.Before(to) {
			spans[c.Protocol] = append(spans[c.Protocol], timeSpan{from, to})
		}
	}
	open := make(map[string]float64)
	for protocol, list := range spans {
		open[protocol] = unionSeconds(list)
	}
	return open
}

func (a *analysis) udpSocketsTSV() []byte {
	tsv := newAnalysisTSV("inode", "remote", "opened_after", "first_seen", "last_seen", "closed_by", "probe_cycle")
	for _, s := range a.UDPSockets {
		var openedAfter *time.Time
		if !s.OpenedAfter.IsZero() {
			openedAfter = &s.OpenedAfter
		}
		tsv.add(s.Inode, s.Remote, analysisTimeString(openedAfter), analysisTimeString(&s.FirstSeen), analysisTimeString(&s.LastSeen), analysisTimeString(s.ClosedBy), strconv.FormatBool(s.ProbeCycle))
	}
	return tsv.bytes()
}
