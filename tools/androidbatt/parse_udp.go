package main

import (
	"encoding/hex"
	"net/netip"
	"strconv"
	"strings"
	"time"
)

// udpRow is one /proc/net/udp or /proc/net/udp6 row from a netdev sample.
type udpRow struct {
	uid    int
	inode  string
	remote string
}

// udpSocket is one of Lantern's UDP sockets as the 2 s sampler saw it. The
// socket existed at every sample from FirstSeen to LastSeen and at none
// before OpenedAfter. ClosedBy bounds its close, which can fall up to one
// sample earlier than the sample that first misses it, since the sampler
// reads the socket tables before the counters.
type udpSocket struct {
	Inode string `json:"inode"`
	// Remote is the first connected peer seen, empty for a socket never seen
	// connected.
	Remote    string    `json:"remote"`
	FirstSeen time.Time `json:"first_seen"`
	LastSeen  time.Time `json:"last_seen"`
	// OpenedAfter is zero when the socket was in the first sample that listed
	// sockets.
	OpenedAfter time.Time `json:"opened_after"`
	// ClosedBy is the first sample after LastSeen, whether or not that sample
	// could list sockets, and nil when the socket was in the capture's last
	// sample. The sample interval ending at ClosedBy is the last that can be
	// attributed to the socket.
	ClosedBy *time.Time `json:"closed_by"`
	// ProbeCycle reports whether the socket is taken as probe-opened: its
	// opening, between OpenedAfter and FirstSeen, lies within a probe cycle,
	// or overlaps one and spans at most maxOpeningSpan.
	ProbeCycle bool `json:"probe_cycle"`
}

// maxOpeningSpan is the longest opening interval that a mere overlap with a
// probe cycle attributes to it: two sampler periods with slack. A longer one,
// after failed or late samples, could have opened well after the cycle.
const maxOpeningSpan = 5 * time.Second

// openDuring reports whether the socket existed at some point in the sample
// interval that ends at at, which is a sample time.
func (s udpSocket) openDuring(at time.Time) bool {
	return !at.Before(s.FirstSeen) && (s.ClosedBy == nil || !at.After(*s.ClosedBy))
}

// parseUDPRow parses a /proc/net/udp row; ok is false for the header and
// malformed rows.
func parseUDPRow(line string) (row udpRow, ok bool) {
	fields := strings.Fields(line)
	if len(fields) < 10 || !strings.HasSuffix(fields[0], ":") {
		return udpRow{}, false
	}
	uid, err := strconv.Atoi(fields[7])
	if err != nil {
		return udpRow{}, false
	}
	remote, ok := procAddr(fields[2])
	if !ok {
		return udpRow{}, false
	}
	return udpRow{uid: uid, inode: fields[9], remote: remote}, true
}

// procAddr decodes a /proc/net address, ADDR:PORT in hex with ADDR in
// host-order 32-bit words, to ip:port; the all-zero address decodes to "".
func procAddr(field string) (string, bool) {
	addrHex, portHex, ok := strings.Cut(field, ":")
	raw, err := hex.DecodeString(addrHex)
	port, perr := strconv.ParseUint(portHex, 16, 16)
	if !ok || err != nil || perr != nil || (len(raw) != 4 && len(raw) != 16) {
		return "", false
	}
	// The kernel writes each 32-bit word in host order; Android runs little-endian.
	for i := 0; i < len(raw); i += 4 {
		raw[i], raw[i+1], raw[i+2], raw[i+3] = raw[i+3], raw[i+2], raw[i+1], raw[i]
	}
	addr, _ := netip.AddrFromSlice(raw)
	if addr.IsUnspecified() && port == 0 {
		return "", true
	}
	return netip.AddrPortFrom(addr.Unmap(), uint16(port)).String(), true
}

// udpSockets follows uid's UDP sockets, by inode, through the samples that
// listed sockets, and marks those that opened during one of cycles. It
// returns nil when no sample listed sockets, and an empty list when samples
// listed none of uid's.
func udpSockets(snapshots []netdevSnapshot, uid int, cycles []probeCycle) []udpSocket {
	var sockets []udpSocket
	open := make(map[string]int)
	lastSeen := make(map[string]int)
	closeAfter := func(inode string) {
		if next := lastSeen[inode] + 1; next < len(snapshots) {
			closed := snapshots[next].at
			sockets[open[inode]].ClosedBy = &closed
		}
		delete(open, inode)
	}
	var previous time.Time
	for n, snapshot := range snapshots {
		if !snapshot.udpSampled {
			continue
		}
		if sockets == nil {
			sockets = []udpSocket{}
		}
		seen := make(map[string]bool)
		for _, row := range snapshot.udp {
			if row.uid != uid || seen[row.inode] {
				continue
			}
			seen[row.inode] = true
			i, ok := open[row.inode]
			if !ok {
				sockets = append(sockets, udpSocket{Inode: row.inode, FirstSeen: snapshot.at, OpenedAfter: previous})
				i = len(sockets) - 1
				open[row.inode] = i
			}
			sockets[i].LastSeen = snapshot.at
			lastSeen[row.inode] = n
			if sockets[i].Remote == "" {
				sockets[i].Remote = row.remote
			}
		}
		for inode := range open {
			if !seen[inode] {
				closeAfter(inode)
			}
		}
		previous = snapshot.at
	}
	for inode := range open {
		closeAfter(inode)
	}
	for i := range sockets {
		s := &sockets[i]
		if s.OpenedAfter.IsZero() {
			continue
		}
		short := s.FirstSeen.Sub(s.OpenedAfter) <= maxOpeningSpan
		for _, cycle := range cycles {
			within := !s.OpenedAfter.Before(cycle.Start) && !s.FirstSeen.After(cycle.End)
			overlaps := !s.FirstSeen.Before(cycle.Start) && s.OpenedAfter.Before(cycle.End)
			if within || (overlaps && short) {
				s.ProbeCycle = true
				break
			}
		}
	}
	return sockets
}
