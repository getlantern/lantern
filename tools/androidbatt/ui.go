package main

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"
)

// uiNode is one node of a uiautomator dump.
type uiNode struct {
	Text      string   `xml:"text,attr"`
	Desc      string   `xml:"content-desc,attr"`
	Class     string   `xml:"class,attr"`
	Package   string   `xml:"package,attr"`
	Clickable bool     `xml:"clickable,attr"`
	BoundsStr string   `xml:"bounds,attr"`
	Children  []uiNode `xml:"node"`
}

type rect struct{ x1, y1, x2, y2 int }

func (r rect) area() int          { return (r.x2 - r.x1) * (r.y2 - r.y1) }
func (r rect) center() (int, int) { return (r.x1 + r.x2) / 2, (r.y1 + r.y2) / 2 }

func (n *uiNode) bounds() rect {
	var r rect
	fmt.Sscanf(n.BoundsStr, "[%d,%d][%d,%d]", &r.x1, &r.y1, &r.x2, &r.y2)
	return r
}

func (n *uiNode) walk(f func(*uiNode)) {
	f(n)
	for i := range n.Children {
		n.Children[i].walk(f)
	}
}

func parseUI(b []byte) (*uiNode, error) {
	var h struct {
		Nodes []uiNode `xml:"node"`
	}
	if err := xml.Unmarshal(b, &h); err != nil {
		return nil, fmt.Errorf("parsing uiautomator dump: %w", err)
	}
	if len(h.Nodes) == 0 {
		return nil, errors.New("empty uiautomator dump")
	}
	return &uiNode{Children: h.Nodes}, nil
}

// dumpUI returns the current screen. The dump can hold the signed-in
// account's email, so it is streamed from uiautomator rather than written to
// a file on either side. uiautomator fails while the screen animates, so it
// retries.
func dumpUI(ctx context.Context, d *device) (*uiNode, error) {
	var lastErr error
	for range 5 {
		dctx, cancel := context.WithTimeout(ctx, adbTimeout)
		out, err := d.command(dctx, "exec-out", "uiautomator dump /dev/tty").Output()
		cancel()
		start, end := bytes.Index(out, []byte("<?xml")), bytes.LastIndex(out, []byte("</hierarchy>"))
		if err == nil && start >= 0 && end > start {
			return parseUI(out[start : end+len("</hierarchy>")])
		}
		lastErr = err
		if _, err := d.shell(ctx, "sleep 1"); err != nil {
			return nil, err
		}
	}
	return nil, fmt.Errorf("uiautomator dump failed: %v", lastErr)
}

func unlabeled(n *uiNode) bool { return n.Text == "" && n.Desc == "" }

// findToggle locates Lantern's connect switch by shape, because Flutter
// exposes no key for it and labels are localized. It returns the center of
// the switch's smallest clickable descendant, the knob, which is what handles
// the tap.
func findToggle(root *uiNode) (x, y int, ok bool) {
	var screenH int
	root.walk(func(n *uiNode) { screenH = max(screenH, n.bounds().y2) })
	var sw *uiNode
	root.walk(func(n *uiNode) {
		b := n.bounds()
		if !n.Clickable || !unlabeled(n) || n.Class != "android.view.View" || b.y1 < screenH/8 {
			return
		}
		if w, h := b.x2-b.x1, b.y2-b.y1; w < 3*h/2 || h == 0 {
			return
		}
		if sw == nil || b.area() > sw.bounds().area() {
			sw = n
		}
	})
	if sw == nil {
		return 0, 0, false
	}
	knob := sw
	sw.walk(func(n *uiNode) {
		if n.Clickable && n.bounds().area() < knob.bounds().area() {
			knob = n
		}
	})
	x, y = knob.bounds().center()
	return x, y, true
}

// findByDesc returns the first clickable node whose content description's
// first line is label.
func findByDesc(root *uiNode, label string) *uiNode {
	var found *uiNode
	root.walk(func(n *uiNode) {
		first, _, _ := strings.Cut(n.Desc, "\n")
		if found == nil && n.Clickable && first == label {
			found = n
		}
	})
	return found
}

// accountTier reads the tier from Settings' Account tile, whose description
// is "Account", then a badge for Pro or expired accounts, then the email. It
// returns only "pro", "expired" or "free", never the tile's other text, so
// the email can't be recorded; it returns "" when there is no Account tile.
func accountTier(root *uiNode) string {
	var tier string
	root.walk(func(n *uiNode) {
		lines := strings.Split(n.Desc, "\n")
		if tier != "" || lines[0] != "Account" {
			return
		}
		tier = "free"
		if len(lines) >= 2 {
			if badge := strings.ToLower(strings.TrimSpace(lines[1])); badge == "pro" || badge == "expired" {
				tier = badge
			}
		}
	})
	return tier
}

// locationCard returns the home screen's server card, which starts with a
// flag emoji and lists the location and protocol, as its lines after the flag
// joined with " / ".
func locationCard(root *uiNode) string {
	var card string
	root.walk(func(n *uiNode) {
		lines := strings.Split(n.Desc, "\n")
		if card == "" && len(lines) >= 3 && isFlag(lines[0]) {
			card = strings.Join(lines[1:], " / ")
		}
	})
	return card
}

func isFlag(s string) bool {
	rs := []rune(strings.TrimSpace(s))
	return len(rs) == 2 && unicode.Is(unicode.Regional_Indicator, rs[0]) && unicode.Is(unicode.Regional_Indicator, rs[1])
}

// uiState is what a run reads from Lantern's screens.
type uiState struct {
	AccountTier string `json:"account_tier"`
	// Location is the home screen's server card at connect time.
	Location string `json:"location,omitempty"`
}

// connect restarts pkg and connects it through its UI, then reads the tier
// from Settings. The phone must be unlocked.
func connect(ctx context.Context, d *device, pkg string) (uiState, error) {
	var st uiState
	if _, err := d.shell(ctx, "input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard; sleep 1"); err != nil {
		return st, err
	}
	if out, _ := d.shell(ctx, "dumpsys window | grep -c isKeyguardShowing=true"); strings.TrimSpace(out) != "0" {
		return st, errors.New("the phone is locked; unlock it and keep the screen on until the run says it has connected")
	}
	if _, err := d.shell(ctx, "am force-stop "+pkg+"; monkey -p "+pkg+" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 6"); err != nil {
		return st, err
	}
	var root *uiNode
	var x, y int
	found := false
	for attempt := 0; attempt < 10 && !found; attempt++ {
		var err error
		if root, err = dumpUI(ctx, d); err != nil {
			return st, err
		}
		if x, y, found = findToggle(root); !found {
			d.shell(ctx, "sleep 2")
		}
	}
	if !found {
		return st, errors.New("could not find Lantern's connect switch on screen; open Lantern's home screen and rerun")
	}
	// Lantern was just force-stopped, so a tun0 that is up belongs to another
	// VPN or an always-on Lantern, and can't show whether the tap connected.
	out, err := d.shell(ctx, tunUpCheck+" && echo up || echo down")
	if err != nil {
		return st, err
	}
	if strings.TrimSpace(out) != "down" {
		return st, errors.New("tun0 is already up before connecting; turn off other VPNs and Android's always-on VPN setting, then rerun")
	}
	if _, err := d.shell(ctx, fmt.Sprintf("input tap %d %d", x, y)); err != nil {
		return st, err
	}
	out, err = d.shellWait(ctx, time.Minute, `i=0; while [ $i -lt 60 ]; do `+tunUpCheck+` && echo up && exit 0; sleep 1; i=$((i+1)); done; echo down`)
	if err != nil {
		return st, err
	}
	if strings.TrimSpace(out) != "up" {
		if root, err := dumpUI(ctx, d); err == nil {
			vpnDialog := false
			root.walk(func(n *uiNode) { vpnDialog = vpnDialog || n.Package == "com.android.vpndialogs" })
			if vpnDialog {
				return st, errors.New("Android is asking to allow Lantern's VPN; allow it once on the phone, then rerun")
			}
		}
		return st, errors.New("tun0 did not come up within 60 s of tapping connect")
	}
	d.shell(ctx, "sleep 3")
	if root, err := dumpUI(ctx, d); err == nil {
		st.Location = locationCard(root)
		if s := findByDesc(root, "Settings"); s != nil {
			x, y := s.bounds().center()
			d.shell(ctx, fmt.Sprintf("input tap %d %d; sleep 3", x, y))
			if root, err := dumpUI(ctx, d); err == nil {
				st.AccountTier = accountTier(root)
			}
			d.shell(ctx, "input keyevent KEYCODE_BACK")
		}
	}
	if st.AccountTier == "" {
		st.AccountTier = "unknown"
	}
	return st, nil
}
