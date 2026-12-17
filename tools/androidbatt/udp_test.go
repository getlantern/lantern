package main

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestProcAddr(t *testing.T) {
	for field, want := range map[string]string{
		"0A0200C0:01BB":                         "192.0.2.10:443",
		"0000000000000000FFFF00000A0200C0:01BB": "192.0.2.10:443",
		"B80D0120000000000000000001000000:0035": "[2001:db8::1]:53",
		"00000000:0000":                         "",
		"00000000000000000000000000000000:0000": "",
	} {
		got, ok := procAddr(field)
		if !ok || got != want {
			t.Errorf("procAddr(%q) = %q, %t; want %q", field, got, ok, want)
		}
	}
	if _, ok := procAddr("0A0200:01BB"); ok {
		t.Error("procAddr accepted a 3-byte address")
	}
}

// udpNetdev builds a netdev.txt whose samples, 2 s apart from base, list the
// given sockets; each sample's entry is "inode:uid:remote" rows, and a nil
// entry is a sample that couldn't list sockets.
func udpNetdev(base time.Time, samples ...[]string) string {
	var b strings.Builder
	for i, rows := range samples {
		fmt.Fprintf(&b, "T %d.000000000\n", base.Add(time.Duration(i)*2*time.Second).Unix())
		b.WriteString("cell0: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n  tun0: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n")
		if rows != nil {
			b.WriteString("U\n")
		}
		for j, row := range rows {
			inode, rest, _ := strings.Cut(row, ":")
			uid, remote, _ := strings.Cut(rest, ":")
			fmt.Fprintf(&b, "U   %d: 0A00000A:9C40 %s 01 00000000:00000000 00:00000000 00000000 %s        0 %s 2 0000000000000000 0\n", j, remote, uid, inode)
		}
	}
	return b.String()
}

func TestUDPSocketsFollowLifetimes(t *testing.T) {
	base := time.Date(2026, 12, 9, 3, 0, 0, 0, time.UTC)
	at := func(sample int) time.Time { return base.Add(time.Duration(sample) * 2 * time.Second) }
	const (
		early = "1:10303:076433C6:1F90"
		probe = "2:10303:0A0200C0:01BB"
		later = "3:10303:0A0200C0:01BC"
		other = "4:10099:0A0200C0:01BB"
	)
	raw := udpNetdev(base,
		[]string{early},
		[]string{early, other},
		[]string{early, probe},
		[]string{early, probe},
		[]string{probe},
		[]string{},
		[]string{later},
	)
	cycles := []probeCycle{{Start: at(1).Add(time.Second), End: at(2).Add(time.Second), Dials: 1}}
	sockets := udpSockets(parseNetdev(raw), 10303, cycles)
	if len(sockets) != 3 {
		t.Fatalf("got %d sockets, want 3 (UID 10099's left out): %+v", len(sockets), sockets)
	}
	first, second, third := sockets[0], sockets[1], sockets[2]
	if first.Remote != "198.51.100.7:8080" || !first.OpenedAfter.IsZero() || first.ProbeCycle || first.ClosedBy == nil || !first.ClosedBy.Equal(at(4)) {
		t.Errorf("socket in the first sample: %+v", first)
	}
	if !second.ProbeCycle || !second.OpenedAfter.Equal(at(1)) || !second.FirstSeen.Equal(at(2)) || !second.LastSeen.Equal(at(4)) || !second.ClosedBy.Equal(at(5)) {
		t.Errorf("socket opened in the cycle: %+v", second)
	}
	if third.ProbeCycle || third.ClosedBy != nil {
		t.Errorf("socket opened after the cycle: %+v", third)
	}
	for _, test := range []struct {
		sample int
		want   bool
	}{{1, false}, {2, true}, {4, true}, {5, true}, {6, false}} {
		if got := second.openDuring(at(test.sample)); got != test.want {
			t.Errorf("openDuring(sample %d) = %t, want %t", test.sample, got, test.want)
		}
	}
	if got := udpSockets(parseNetdev("T 1796862346.0\ncell0: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n"), 10303, nil); got != nil {
		t.Errorf("netdev without socket lists gave %+v, want nil", got)
	}
	if got := udpSockets(parseNetdev(udpNetdev(base, []string{other})), 10303, nil); got == nil || len(got) != 0 {
		t.Errorf("socket lists without Lantern's sockets gave %#v, want empty", got)
	}

	// A socket absent at the sample taken exactly at the cycle's end opened
	// after it.
	edge := udpSockets(parseNetdev(udpNetdev(base, []string{}, []string{}, []string{probe})), 10303,
		[]probeCycle{{Start: at(0), End: at(1), Dials: 1}})
	if len(edge) != 1 || edge[0].ProbeCycle {
		t.Errorf("socket first seen after the cycle's end marked probe-opened: %+v", edge)
	}

	reconnected := udpSockets(parseNetdev(udpNetdev(base, []string{probe}, []string{"2:10303:076433C6:1F90"})), 10303, nil)
	if len(reconnected) != 1 || reconnected[0].Remote != "192.0.2.10:443" {
		t.Errorf("a socket that connected to another peer split: %+v", reconnected)
	}

	// Samples after the last that could list sockets bound the close.
	if got := udpSockets(parseNetdev(udpNetdev(base, []string{probe}, nil, nil)), 10303, nil); len(got) != 1 || got[0].ClosedBy == nil || !got[0].ClosedBy.Equal(at(1)) {
		t.Errorf("socket last seen before samples without socket lists: %+v", got)
	}
	if got := udpSockets(parseNetdev(udpNetdev(base, []string{probe}, nil, []string{})), 10303, nil); len(got) != 1 || got[0].ClosedBy == nil || !got[0].ClosedBy.Equal(at(1)) {
		t.Errorf("socket missing after a sample without a socket list: %+v", got)
	}
	// After samples that couldn't list sockets, a long opening interval that
	// merely overlaps a cycle doesn't count; one inside a cycle does.
	gap := parseNetdev(udpNetdev(base, []string{}, nil, nil, []string{probe}))
	if got := udpSockets(gap, 10303, []probeCycle{{Start: at(1), End: at(1).Add(time.Second), Dials: 1}}); len(got) != 1 || got[0].ProbeCycle {
		t.Errorf("socket with a 6 s opening interval overlapping a cycle marked probe-opened: %+v", got)
	}
	if got := udpSockets(gap, 10303, []probeCycle{{Start: at(0), End: at(10), Dials: 1}}); len(got) != 1 || !got[0].ProbeCycle {
		t.Errorf("socket whose opening interval lies inside a cycle not marked probe-opened: %+v", got)
	}
}

func TestProbeUDPSocketClaimsUnloggedSamples(t *testing.T) {
	base := time.Date(2026, 12, 9, 3, 0, 0, 0, time.UTC)
	at := func(s int) time.Time { return base.Add(time.Duration(s) * time.Second) }
	closed := at(70)
	sockets := []udpSocket{
		{Inode: "1", FirstSeen: at(4), LastSeen: at(68), OpenedAfter: at(2), ClosedBy: &closed, ProbeCycle: true},
		{Inode: "2", FirstSeen: at(0), LastSeen: at(200)},
	}
	cycles := []probeCycle{{Start: at(1), End: at(20), Dials: 3}}
	var deltas []netdevDelta
	for _, s := range []int{10, 40, 70, 72, 100} {
		deltas = append(deltas, netdevDelta{at: at(s), cellPackets: 2, tunKnown: true})
	}
	want := []int{radioProbeCycle, radioProbeUDPSocket, radioProbeUDPSocket, radioUntunneledUnlogged, radioUntunneledUnlogged}
	for i, sample := range classifyRadioSamples(deltas, nil, cycles, sockets) {
		if sample.cause != want[i] {
			t.Errorf("sample at %s: cause %s, want %s", sample.at.Format(time.TimeOnly), radioCauses[sample.cause].key, radioCauses[want[i]].key)
		}
	}
}

func TestUDPSocketMetrics(t *testing.T) {
	base := time.Date(2026, 12, 9, 3, 0, 0, 0, time.UTC)
	at := func(s int) time.Time { return base.Add(time.Duration(s) * time.Second) }
	a := &analysis{Window: analysisWindow{Start: at(0), End: at(100)}}
	a.setUDPSocketMetrics(true)
	if a.Metrics.ProbeUDPSocketCount != nil {
		t.Fatal("metrics set without socket samples")
	}
	if !strings.Contains(udpSocketRow(nil, nil, nil), "not sampled") {
		t.Error("unsampled row doesn't say so")
	}
	a.UDPSockets = []udpSocket{
		{FirstSeen: at(10), LastSeen: at(70), ProbeCycle: true},
		{FirstSeen: at(12), LastSeen: at(60), ProbeCycle: true},
		{FirstSeen: at(90), LastSeen: at(130), ProbeCycle: true},
		{FirstSeen: at(-200), LastSeen: at(5), ProbeCycle: true},
		{FirstSeen: at(-50), LastSeen: at(20)},
		{FirstSeen: at(100), LastSeen: at(120)},
	}
	a.setUDPSocketMetrics(true)
	m := a.Metrics
	if *m.ProbeUDPSocketCount != 4 || *m.ProbeUDPSocketOpenS != 75 || *m.LongestProbeUDPSocketS != 60 || *m.OtherUDPSocketCount != 1 || *m.OtherUDPSocketOpenS != 20 {
		t.Errorf("got %d probe sockets open %v s, longest %v s; %d other open %v s; want 4, 75, 60, 1, 20",
			*m.ProbeUDPSocketCount, *m.ProbeUDPSocketOpenS, *m.LongestProbeUDPSocketS, *m.OtherUDPSocketCount, *m.OtherUDPSocketOpenS)
	}
	unlisted := &analysis{Window: a.Window, UDPSockets: a.UDPSockets}
	unlisted.setUDPSocketMetrics(false)
	if unlisted.Metrics.ProbeUDPSocketCount != nil || len(unlisted.Warnings) != 1 {
		t.Errorf("a window without socket lists reported %v probe sockets, warnings %q", unlisted.Metrics.ProbeUDPSocketCount, unlisted.Warnings)
	}
	if got := udpSocketRow(m.ProbeUDPSocketCount, m.ProbeUDPSocketOpenS, m.LongestProbeUDPSocketS); got != "4 · open 75 s · longest 60 s" {
		t.Errorf("summary row %q", got)
	}
}
