package main

import "testing"

func TestSplitOutboundTag(t *testing.T) {
	for _, c := range []struct{ in, protocol, server string }{
		{"outbound/samizdat[samizdat-out-x-1]", "samizdat", "samizdat-out-x-1"},
		{"outbound/samizdat-out-x-1[samizdat]", "samizdat", "samizdat-out-x-1"},
		{"outbound/mutableautoselect[auto]", "mutableautoselect", "auto"},
		{"outbound/auto[mutableautoselect]", "mutableautoselect", "auto"},
		{"outbound/manual[mutableselector]", "mutableselector", "manual"},
		{"outbound/choose[selector]", "selector", "choose"},
		{"outbound/fastest[urltest]", "urltest", "fastest"},
		{"outbound/bypass[direct]", "direct", "bypass"},
		{"outbound/reject[block]", "block", "reject"},
		{"outbound/selector[direct]", "selector", "direct"},
		{"outbound/direct[direct]", "direct", "direct"},
		{"inbound/tun[tun-in]", "", ""},
	} {
		if p, s := splitOutboundTag(c.in); p != c.protocol || s != c.server {
			t.Errorf("%s: got %q %q, want %q %q", c.in, p, s, c.protocol, c.server)
		}
	}
}
