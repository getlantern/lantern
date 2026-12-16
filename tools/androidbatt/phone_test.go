package main

import (
	"strings"
	"testing"
)

const connectivityDump = `NetworkFactories for:
Active default network: 662
Current Networks:
  NetworkAgentInfo{ ni{[type: MOBILE[LTE], state: CONNECTED/CONNECTED, extra: ims]}  network{506}  lp{{InterfaceName: rmnet_data1 LinkAddresses: [ 2001:db8::1/64 ] MTU: 1500}}  nc{[ Transports: CELLULAR Capabilities: IMS]}}
  NetworkAgentInfo{ ni{[type: MOBILE[LTE], state: CONNECTED/CONNECTED, extra: internet]}  network{662}  lp{{InterfaceName: rmnet_data0 LinkAddresses: [ 192.0.2.10/30 ] MTU: 1430}}  nc{[ Transports: CELLULAR Capabilities: INTERNET]}}
  NetworkAgentInfo{ ni{[type: VPN[], state: CONNECTED/CONNECTED]}  network{665}  lp{{InterfaceName: tun0 LinkAddresses: [ 10.10.1.1/30 ]}}  nc{[ Transports: VPN Capabilities: INTERNET]}}
`

func TestParseConnectivity(t *testing.T) {
	tests := []struct {
		name string
		dump string
		want netState
	}{
		{"cellular default with IMS and VPN", connectivityDump,
			netState{DefaultNetID: "662", DefaultType: "MOBILE", Cellular: true, Iface: "rmnet_data0"}},
		{"wifi default", "Active default network: 7\n  NetworkAgentInfo{ ni{[type: WIFI[], state: CONNECTED]}  network{7}  lp{{InterfaceName: wlan0 }}  nc{[ Transports: WIFI ]}}\n",
			netState{DefaultNetID: "7", DefaultType: "WIFI", Wifi: true, Iface: "wlan0"}},
		{"no default", "Active default network: none\n", netState{}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := parseConnectivity(tt.dump); got != tt.want {
				t.Errorf("got %+v, want %+v", got, tt.want)
			}
		})
	}
}

func TestNetStateProblem(t *testing.T) {
	ok := netState{DefaultNetID: "1", DefaultType: "MOBILE", Cellular: true, Iface: "rmnet_data0", RadioType: "LTE"}
	if p := ok.problem(networkCellular); p != "" {
		t.Errorf("cellular: %q", p)
	}
	wifi := ok
	wifi.WifiOn = true
	if wifi.problem(networkCellular) == "" {
		t.Error("Wi-Fi on passed")
	}
	notCell := ok
	notCell.Cellular, notCell.DefaultType = false, "WIFI"
	if notCell.problem(networkCellular) == "" {
		t.Error("Wi-Fi default passed")
	}
	dual := ok
	dual.RadioType = "NR,LTE"
	if p := dual.problem(networkCellular); p != "" {
		t.Errorf("second SIM on LTE: %q", p)
	}
	for _, radio := range []string{"NR", "HSPAP,Unknown", ""} {
		other := ok
		other.RadioType = radio
		if other.problem(networkCellular) == "" {
			t.Errorf("radio type %q passed", radio)
		}
	}
	onWifi := netState{WifiOn: true, DefaultNetID: "7", DefaultType: "WIFI", Wifi: true, Iface: "wlan0"}
	if p := onWifi.problem(networkWifi); p != "" {
		t.Errorf("wifi run on Wi-Fi: %q", p)
	}
	if ok.problem(networkWifi) == "" {
		t.Error("wifi run on cellular passed")
	}
}

func TestMissingFromStream(t *testing.T) {
	line := func(ts, msg string) string { return "12-08 " + ts + "  100  101 I GoLog   : " + msg }
	seen := map[string]bool{line("10:00:00.000", "a"): true, line("10:00:02.000", "c"): true}
	buffer := strings.Join([]string{
		"--------- beginning of main",
		line("10:00:00.000", "a"),
		line("10:00:01.000", "b"), // lost
		line("10:00:02.000", "c"), // the stream's last line
		line("10:00:03.000", "d"), // still in transit when the stream stopped
	}, "\n")
	checked, missing := missingFromStream(buffer, seen, "12-08 10:00:02.000")
	if checked != 2 || missing != 1 {
		t.Errorf("checked %d missing %d, want 2 and 1", checked, missing)
	}
}

func TestParseSignal(t *testing.T) {
	reg := `  mSignalStrength=SignalStrength:{mCdma=CellSignalStrengthCdma: cdmaDbm=2147483647 level=0,mGsm=CellSignalStrengthGsm: rssi=2147483647 level=0,mLte=CellSignalStrengthLte: rssi=-71 rsrp=-101 rsrq=-12 rssnr=4 level=3,mNr=CellSignalStrengthNr:{ ssRsrp = 2147483647 level = 0 },primary=CellSignalStrengthLte}
  mSignalStrength=SignalStrength:{mLte=CellSignalStrengthLte: rssi=-90 level=1,primary=CellSignalStrengthLte}`
	sig, level := parseSignal(reg)
	if level != 3 || sig != "CellSignalStrengthLte: rssi=-71 rsrp=-101 rsrq=-12 rssnr=4 level=3" {
		t.Errorf("got %q level %d", sig, level)
	}
	nr := `  mSignalStrength=SignalStrength:{mLte=CellSignalStrengthLte: rssi=-71 level=3,mNr=CellSignalStrengthNr:{ csiCqiReport = [3, 5] ssRsrp = -95 level = 2 },primary=CellSignalStrengthNr}`
	if sig, level := parseSignal(nr); level != 2 || !strings.HasPrefix(sig, "CellSignalStrengthNr:") {
		t.Errorf("NR primary: got %q level %d", sig, level)
	}
	if sig, level := parseSignal("nothing here"); sig != "" || level != 0 {
		t.Errorf("empty registry: %q %d", sig, level)
	}
}

// homeScreen mirrors the shape of Lantern's home screen in a uiautomator dump.
const homeScreen = `<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
<node text="" content-desc="" class="android.widget.FrameLayout" package="org.example.app" clickable="false" bounds="[0,0][1080,2047]">
 <node text="" content-desc="Settings" class="android.widget.ImageView" package="org.example.app" clickable="true" bounds="[11,119][137,245]" />
 <node text="" content-desc="" class="android.widget.ImageView" package="org.example.app" clickable="true" bounds="[933,119][1080,245]" />
 <node text="" content-desc="" class="android.view.View" package="org.example.app" clickable="true" bounds="[329,555][751,758]">
  <node text="" content-desc="" class="android.view.View" package="org.example.app" clickable="true" bounds="[344,570][736,743]">
   <node text="" content-desc="" class="android.view.View" package="org.example.app" clickable="true" bounds="[344,566][524,746]" />
  </node>
 </node>
 <node text="" content-desc="VPN Status&#10;Disconnected" class="android.view.View" package="org.example.app" clickable="false" bounds="[42,1078][1038,1874]" />
 <node text="" content-desc="&#127475;&#127473;&#10;Smart Location&#10;Testland - Exampleville&#10;Proto" class="android.view.View" package="org.example.app" clickable="true" bounds="[42,1265][1038,1501]" />
 <node text="" content-desc="" class="android.view.View" package="org.example.app" clickable="true" bounds="[42,1950][540,2047]" />
</node></hierarchy>`

const settingsScreen = `<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
<node text="" content-desc="Tile: Account" class="android.view.View" package="org.example.app" clickable="true" bounds="[0,300][1080,500]">
 <node text="" content-desc="Account&#10;Pro&#10;someone@example.com" class="android.view.View" package="org.example.app" clickable="false" bounds="[0,300][1080,500]" />
</node></hierarchy>`

func TestFindToggle(t *testing.T) {
	root, err := parseUI([]byte(homeScreen))
	if err != nil {
		t.Fatal(err)
	}
	x, y, ok := findToggle(root)
	if !ok || x != 434 || y != 656 {
		t.Errorf("got (%d,%d) ok=%v, want the knob's center (434,656)", x, y, ok)
	}
	if card := locationCard(root); card != "Smart Location / Testland - Exampleville / Proto" {
		t.Errorf("location card %q", card)
	}
	if s := findByDesc(root, "Settings"); s == nil || s.bounds() != (rect{11, 119, 137, 245}) {
		t.Errorf("settings button %+v", s)
	}
}

func TestFindToggleAbsent(t *testing.T) {
	root, err := parseUI([]byte(settingsScreen))
	if err != nil {
		t.Fatal(err)
	}
	if _, _, ok := findToggle(root); ok {
		t.Error("found a switch on the settings screen")
	}
}

func TestAccountTier(t *testing.T) {
	root, err := parseUI([]byte(settingsScreen))
	if err != nil {
		t.Fatal(err)
	}
	if tier := accountTier(root); tier != "pro" {
		t.Errorf("tier %q", tier)
	}
	free := strings.Replace(settingsScreen, "Account&#10;Pro&#10;someone@example.com", "Account&#10;someone@example.com", 1)
	if free == settingsScreen {
		t.Fatal("fixture changed")
	}
	if root, err = parseUI([]byte(free)); err != nil {
		t.Fatal(err)
	}
	if tier := accountTier(root); tier != "free" {
		t.Errorf("signed-in free account: tier %q", tier)
	}
}
