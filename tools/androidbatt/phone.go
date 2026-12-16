package main

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// phoneInfo is what a run records about the phone and its cellular link.
type phoneInfo struct {
	Model          string `json:"model"`
	Manufacturer   string `json:"manufacturer"`
	AndroidVersion string `json:"android_version"`
	SDK            string `json:"sdk"`
	Build          string `json:"build"`
	Carrier        string `json:"carrier"`
	NetworkType    string `json:"network_type"`
	// Signal is the telephony registry's SignalStrength entry chosen by
	// parseSignal, as Android prints it.
	Signal      string `json:"signal,omitempty"`
	SignalLevel int    `json:"signal_level"`
}

func readPhoneInfo(ctx context.Context, d *device) (phoneInfo, error) {
	props := []string{"ro.product.model", "ro.product.manufacturer", "ro.build.version.release",
		"ro.build.version.sdk", "ro.build.display.id", "gsm.operator.alpha", "gsm.network.type"}
	out, err := d.shell(ctx, "for p in "+strings.Join(props, " ")+"; do echo \"$(getprop $p)\"; done")
	if err != nil {
		return phoneInfo{}, err
	}
	v := strings.Split(strings.TrimRight(out, "\n"), "\n")
	for len(v) < len(props) {
		v = append(v, "")
	}
	p := phoneInfo{Model: v[0], Manufacturer: v[1], AndroidVersion: v[2], SDK: v[3], Build: v[4], Carrier: v[5], NetworkType: v[6]}
	reg, err := d.shell(ctx, "dumpsys telephony.registry")
	if err == nil {
		p.Signal, p.SignalLevel = parseSignal(reg)
	}
	return p, nil
}

var (
	signalLine  = regexp.MustCompile(`mSignalStrength=SignalStrength:\{([^\n]*)\}`)
	signalEntry = regexp.MustCompile(`(?:^|,)m(Lte|Nr|Wcdma|Gsm|Tdscdma|Cdma)=|,primary=`)
	signalLevel = regexp.MustCompile(`level ?= ?(\d+)`)
	primaryRAT  = regexp.MustCompile(`primary=CellSignalStrength(\w+)`)
)

// parseSignal returns the first SIM's signal for its primary radio
// technology, or for the technology with the highest level when Android
// doesn't name one.
func parseSignal(registry string) (string, int) {
	m := signalLine.FindStringSubmatch(registry)
	if m == nil {
		return "", 0
	}
	want := ""
	if p := primaryRAT.FindStringSubmatch(m[1]); p != nil {
		want = p[1]
	}
	best, bestLevel := "", -1
	// Entries can contain commas (NR's CQI list), so each runs to the next
	// entry's start rather than to the next comma.
	body := m[1]
	starts := signalEntry.FindAllStringSubmatchIndex(body, -1)
	for i, st := range starts {
		if st[2] < 0 {
			continue
		}
		end := len(body)
		if i+1 < len(starts) {
			end = starts[i+1][0]
		}
		entry := body[st[1]:end]
		lm := signalLevel.FindAllStringSubmatch(entry, -1)
		if lm == nil {
			continue
		}
		level, _ := strconv.Atoi(lm[len(lm)-1][1])
		rat := body[st[2]:st[3]]
		if strings.EqualFold(rat, want) {
			return entry, level
		}
		if level > bestLevel {
			best, bestLevel = entry, level
		}
	}
	return best, max(bestLevel, 0)
}

// netState is the phone's network state that a run checks.
type netState struct {
	WifiOn       bool   `json:"wifi_on"`
	DefaultNetID string `json:"default_net_id"`
	DefaultType  string `json:"default_type"`
	Cellular     bool   `json:"cellular"`
	Wifi         bool   `json:"wifi"`
	Iface        string `json:"iface"`
	// RadioType is gsm.network.type: each SIM's network type, such as LTE or
	// NR, comma-separated.
	RadioType string `json:"radio_type"`
	TunUp     bool   `json:"tun_up"`
}

const (
	networkCellular = "cellular"
	networkWifi     = "wifi"
)

// problem says why n fails a run on network, or returns "". A cellular run
// needs Wi-Fi off and a cellular default network with a SIM on LTE; a Wi-Fi
// run needs a Wi-Fi default network.
func (n netState) problem(network string) string {
	if network == networkWifi {
		switch {
		case n.DefaultNetID == "":
			return "there is no default network"
		case !n.Wifi:
			return "the default network is " + n.DefaultType + ", not Wi-Fi"
		case n.Iface == "":
			return "the default Wi-Fi network has no interface"
		}
		return ""
	}
	switch {
	case n.WifiOn:
		return "Wi-Fi is on"
	case n.DefaultNetID == "":
		return "there is no default network"
	case !n.Cellular:
		return "the default network is " + n.DefaultType + ", not cellular"
	case n.Iface == "":
		return "the default cellular network has no interface"
	case !onLTE(n.RadioType):
		return fmt.Sprintf("no SIM is on LTE (%q)", n.RadioType)
	}
	return ""
}

// onLTE reports whether any SIM in gsm.network.type is on LTE. Which SIM
// carries data isn't known here; the analysis checks the data connection's
// type over the window from batterystats.
func onLTE(types string) bool {
	for _, t := range strings.Split(types, ",") {
		if t == "LTE" || t == "LTE_CA" {
			return true
		}
	}
	return false
}

func readNetState(ctx context.Context, d *device) (netState, error) {
	wifi, err := d.shell(ctx, "dumpsys wifi | grep -m1 '^Wi-Fi is'")
	if err != nil {
		return netState{}, err
	}
	conn, err := d.shell(ctx, "dumpsys connectivity")
	if err != nil {
		return netState{}, err
	}
	n := parseConnectivity(conn)
	n.WifiOn = !strings.Contains(wifi, "Wi-Fi is disabled")
	radio, err := d.shell(ctx, "getprop gsm.network.type")
	if err != nil {
		return netState{}, err
	}
	n.RadioType = strings.TrimSpace(radio)
	tun, _ := d.shell(ctx, tunUpCheck+" && echo up")
	n.TunUp = strings.TrimSpace(tun) == "up"
	return n, nil
}

var (
	activeDefault = regexp.MustCompile(`(?m)^Active default network: (\S+)`)
	agentNetwork  = regexp.MustCompile(`network\{(\d+)\}`)
	agentType     = regexp.MustCompile(`type: ([A-Z_]+)`)
	agentIface    = regexp.MustCompile(`InterfaceName: ([^\s,}]+)`)
	agentCaps     = regexp.MustCompile(`Transports: ([A-Z_|]+)`)
)

// parseConnectivity reads the system default network from dumpsys
// connectivity. The default is the underlying network even while a VPN is up.
func parseConnectivity(dump string) netState {
	var n netState
	m := activeDefault.FindStringSubmatch(dump)
	if m == nil || m[1] == "none" {
		return n
	}
	n.DefaultNetID = m[1]
	for _, line := range strings.Split(dump, "\n") {
		if !strings.Contains(line, "NetworkAgentInfo{") {
			continue
		}
		id := agentNetwork.FindStringSubmatch(line)
		if id == nil || id[1] != n.DefaultNetID {
			continue
		}
		if t := agentType.FindStringSubmatch(line); t != nil {
			n.DefaultType = t[1]
		}
		if c := agentCaps.FindStringSubmatch(line); c != nil {
			n.Cellular = strings.Contains(c[1], "CELLULAR")
			n.Wifi = strings.Contains(c[1], "WIFI")
			if n.DefaultType == "" {
				n.DefaultType = c[1]
			}
		} else {
			n.Cellular = n.DefaultType == "MOBILE"
			n.Wifi = n.DefaultType == "WIFI"
		}
		if i := agentIface.FindStringSubmatch(line); i != nil {
			n.Iface = i[1]
		}
		break
	}
	return n
}

// packageUID fails if pkg is not installed.
func packageUID(ctx context.Context, d *device, pkg string) (int, error) {
	out, err := d.shell(ctx, "pm list packages -U "+pkg)
	if err != nil {
		return 0, err
	}
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) == 2 && f[0] == "package:"+pkg && strings.HasPrefix(f[1], "uid:") {
			uid, _, _ := strings.Cut(strings.TrimPrefix(f[1], "uid:"), ",")
			return strconv.Atoi(uid)
		}
	}
	return 0, fmt.Errorf("%s is not installed", pkg)
}

// installedAPK returns the installed versionName and the sha256 of pkg's base
// APK on the phone.
func installedAPK(ctx context.Context, d *device, pkg string) (version, sha string, err error) {
	out, err := d.shell(ctx, "dumpsys package "+pkg+" | grep -m1 versionName=; sha256sum $(pm path "+pkg+" | grep base.apk | cut -d: -f2)")
	if err != nil {
		return "", "", err
	}
	for _, l := range strings.Split(out, "\n") {
		l = strings.TrimSpace(l)
		if v, ok := strings.CutPrefix(l, "versionName="); ok {
			version = v
		} else if f := strings.Fields(l); len(f) == 2 && len(f[0]) == 64 {
			sha = f[0]
		}
	}
	if sha == "" {
		return version, "", errors.New("could not hash the installed APK")
	}
	return version, sha, nil
}

// threadSnapshot returns a script that prints one line per thread of pkg's
// process whose counters it could read:
// tid|comm|voluntary switches|nonvoluntary switches|runtime ns|start time,
// the start time in clock ticks since boot, which tells a reused tid apart.
func threadSnapshot(pkg string) string {
	return `P=$(pidof ` + pkg + `); [ -n "$P" ] || exit 0; for t in /proc/$P/task/*; do
c=$(cat $t/comm); v=$(grep ^voluntary_ctxt $t/status | awk '{print $2}');
n=$(grep ^nonvoluntary_ctxt $t/status | awk '{print $2}'); r=$(awk '{print $1}' $t/schedstat);
s=$(cat $t/stat); s=${s##*) }; set -- $s; st=${20};
[ -n "$c" ] && [ -n "$v" ] && [ -n "$n" ] && [ -n "$r" ] && [ -n "$st" ] && echo "${t##*/}|$c|$v|$n|$r|$st"; done; true`
}

// tunUpCheck succeeds on the phone when tun0 is up. It lists every link
// because the shell user may not query one by name: on Android 11
// `ip link show tun0` fails with "request send failed: Permission denied".
const tunUpCheck = `ip -o link | grep -qE '^[0-9]+: tun0: <([^>]*,)?UP[,>]'`
