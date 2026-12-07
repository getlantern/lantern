// Package peerfixture is a scratch instrumentation fixture for Android peer traffic.
package peerfixture

import (
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	box "github.com/getlantern/lantern-box"
	"github.com/getlantern/lantern/lantern-core/utils"
	"github.com/getlantern/radiance/peer"
	"github.com/getlantern/radiance/vpn"
	"github.com/getlantern/samizdat"
	sbox "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/experimental/libbox"
	"github.com/sagernet/sing-box/option"
	sjson "github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/service"
)

const hostEcho = "10.0.2.2:19397"
const sni = "peer-qa.invalid"

var mu sync.Mutex
var active *fixture

type fixture struct {
	stream        net.Conn
	streamGuest   *samizdat.Client
	shared        libbox.PlatformInterface
	tunnelMonitor *sbox.Box
	client        *peer.Client
	api           *httptest.Server
	echo          net.Listener
	guest         samizdat.ClientConfig
	oldPort       string
	hadPort       bool
}

func Start(platform utils.PlatformInterface) error {
	_, err := utils.RunOffCgoStack(func() (int, error) {
		mu.Lock()
		defer mu.Unlock()
		if active != nil {
			return 0, errors.New("peer fixture already active")
		}
		f, err := start(platform)
		if err == nil {
			active = f
		}
		return 0, err
	})
	return err
}

func start(platform utils.PlatformInterface) (_ *fixture, retErr error) {
	f := &fixture{}
	f.oldPort, f.hadPort = os.LookupEnv("RADIANCE_PEER_EXTERNAL_PORT")
	defer func() {
		if retErr != nil {
			f.close()
		}
	}()
	var err error
	f.echo, err = net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	go serveEcho(f.echo)
	probe, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	addr := probe.Addr().(*net.TCPAddr)
	if err = probe.Close(); err != nil {
		return nil, err
	}
	if err = os.Setenv("RADIANCE_PEER_EXTERNAL_PORT", strconv.Itoa(addr.Port)); err != nil {
		return nil, err
	}
	cfg, guest, err := config(addr, f.echo.Addr().(*net.TCPAddr))
	if err != nil {
		return nil, err
	}
	f.guest = guest
	mux := http.NewServeMux()
	mux.HandleFunc("POST /peer/register", func(w http.ResponseWriter, r *http.Request) {
		var req peer.RegisterRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.InternalPort != uint16(addr.Port) {
			http.Error(w, "unexpected registration", 400)
			return
		}
		_ = json.NewEncoder(w).Encode(peer.RegisterResponse{RouteID: "local-ci-route", ServerConfig: string(cfg), HeartbeatIntervalSeconds: 600})
	})
	for _, path := range []string{"/peer/verify", "/peer/deregister"} {
		mux.HandleFunc("POST "+path, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) })
	}
	mux.HandleFunc("POST /peer/heartbeat", func(w http.ResponseWriter, r *http.Request) { _, _ = io.WriteString(w, "{}") })
	f.api = httptest.NewServer(mux)
	vpnClient := vpn.NewVPNClient(os.TempDir(), nil, platform)
	f.shared = vpnClient.BoxPlatform()
	f.client, err = peer.NewClient(peer.Config{API: peer.NewAPI(f.api.Client(), f.api.URL, "android-test-device"), BoxPlatform: f.shared, PhysicalControl: vpnClient.PhysicalInterfaceControl, PairingsOnly: func() bool { return true }})
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err = f.client.Start(ctx); err != nil {
		return nil, fmt.Errorf("start loopback peer: %w", err)
	}
	return f, nil
}

func serveEcho(l net.Listener) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		go func() { defer c.Close(); _ = c.SetDeadline(time.Now().Add(3 * time.Minute)); _, _ = io.Copy(c, c) }()
	}
}

func config(addr, echo *net.TCPAddr) ([]byte, samizdat.ClientConfig, error) {
	var guest samizdat.ClientConfig
	auth, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, guest, err
	}
	certKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, guest, err
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), DNSNames: []string{sni}}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &certKey.PublicKey, certKey)
	if err != nil {
		return nil, guest, err
	}
	keyDER, err := x509.MarshalECPrivateKey(certKey)
	if err != nil {
		return nil, guest, err
	}
	var id [8]byte
	if _, err = rand.Read(id[:]); err != nil {
		return nil, guest, err
	}
	guest = samizdat.ClientConfig{ServerAddr: addr.String(), ServerName: sni, PublicKey: auth.PublicKey().Bytes(), ShortID: id}

	// The authenticated inbound is loopback-only. Only these two test echo endpoints
	// are reachable and every other destination is rejected unconditionally.
	const tpl = `{"inbounds":[{"type":"samizdat","tag":"samizdat-in","listen":"127.0.0.1","listen_port":%d,"private_key":%q,"short_ids":[%q],"cert_pem":%q,"key_pem":%q,"masquerade_domain":%q}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rule_set":[{"type":"inline","tag":"geosite-malware","rules":[{"domain":["malware.invalid"]}]},{"type":"inline","tag":"geoip-malware","rules":[{"ip_cidr":["192.0.2.1/32"]}]},{"type":"inline","tag":"geosite-phishing","rules":[{"domain":["phishing.invalid"]}]},{"type":"inline","tag":"geosite-cryptominers","rules":[{"domain":["miner.invalid"]}]}],"rules":[{"ip_cidr":["127.0.0.1/32"],"port":%d,"network":"tcp","action":"route","outbound":"direct"},{"ip_cidr":["10.0.2.2/32"],"port":19397,"network":"tcp","action":"route","outbound":"direct"},{"action":"reject","rule_set":["geosite-malware","geoip-malware","geosite-phishing","geosite-cryptominers"]},{"action":"reject","ip_cidr":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16"]},{"action":"reject","port":[25,465,587]},{"action":"reject"}]}}`
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	key := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	return []byte(fmt.Sprintf(tpl, addr.Port, hex.EncodeToString(auth.Bytes()), hex.EncodeToString(id[:]), string(cert), string(key), sni, echo.Port)), guest, nil
}

func Exchange(nonce string) (string, error)            { return exchange(nonce, "", false, false) }
func ExchangeAt(nonce, address string) (string, error) { return exchange(nonce, address, false, false) }

// BeginStream establishes and proves a new authenticated stream before a VPN transition.
// ContinueStream only writes to the original stream; it cannot reconnect.
func BeginStream(nonce, address string) (string, error) { return exchange(nonce, address, true, true) }
func ContinueStream(nonce string) (string, error)       { return exchange(nonce, "", true, false) }

func exchange(nonce, address string, persistent, open bool) (string, error) {
	return utils.RunOffCgoStack(func() (string, error) {
		mu.Lock()
		defer mu.Unlock()
		if active == nil {
			return "", errors.New("peer fixture is stopped")
		}
		if len(nonce) == 0 || len(nonce) > 512 {
			return "", errors.New("invalid nonce length")
		}
		if address != "" && address != hostEcho {
			return "", errors.New("unsupported QA destination")
		}
		if address == "" {
			address = active.echo.Addr().String()
		}
		var conn net.Conn
		if persistent && !open {
			conn = active.stream
			if conn == nil {
				return "", errors.New("no existing guest stream")
			}
		} else {
			guest, err := samizdat.NewClient(active.guest)
			if err != nil {
				return "", err
			}
			ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
			defer cancel()
			conn, err = guest.DialContext(ctx, "tcp", address)
			if err != nil {
				_ = guest.Close()
				return "", fmt.Errorf("guest dial: %w", err)
			}
			if persistent {
				active.closeStream()
				active.stream, active.streamGuest = conn, guest
			} else {
				defer guest.Close()
				defer conn.Close()
			}
		}
		started := time.Now()
		var expired atomic.Bool
		stop := time.AfterFunc(10*time.Second, func() { expired.Store(true); _ = conn.Close() })
		defer stop.Stop()
		if _, err := io.WriteString(conn, nonce); err != nil {
			return "", fmt.Errorf("guest write after %s (fixture deadline=%t): %w", time.Since(started), expired.Load(), err)
		}
		b := make([]byte, len(nonce))
		if _, err := io.ReadFull(conn, b); err != nil {
			return "", fmt.Errorf("guest read after %s (fixture deadline=%t): %w", time.Since(started), expired.Load(), err)
		}
		return string(b), nil
	})
}

func (f *fixture) closeStream() {
	if f.stream != nil {
		_ = f.stream.Close()
		_ = f.streamGuest.Close()
		f.stream, f.streamGuest = nil, nil
	}
}

// StartTunnel opens the TUN through the same shared platform and LanternVpnService
// as production. Packets captured by the QA route are rejected, so a TCP stream
// caught by the VPN cannot use the tunnel to complete an echo.
func StartTunnel() error {
	_, err := utils.RunOffCgoStack(func() (int, error) {
		mu.Lock()
		defer mu.Unlock()
		if active == nil || active.shared == nil || active.tunnelMonitor != nil {
			return 0, errors.New("unexpected tunnel monitor state")
		}
		ctx := service.ContextWith[adapter.PlatformInterface](box.Context(context.Background()), libbox.NewPlatformInterfaceWrapper(active.shared))
		const tunnelConfig = `{
                "inbounds": [{
                    "type": "tun", "tag": "peer-qa-tun", "address": ["198.18.0.1/30"],
                    "mtu": 1500, "stack": "gvisor", "auto_route": true, "dns_mode": "disabled",
                    "route_address": ["198.18.0.2/32", "10.0.2.2/32"]
                }],
                "route": {"auto_detect_interface": true, "rules": [{"action": "reject"}]}
            }`
		options, err := sjson.UnmarshalExtendedContext[option.Options](ctx, []byte(tunnelConfig))
		if err != nil {
			return 0, err
		}
		b, err := sbox.New(sbox.Options{Context: ctx, Options: options})
		if err != nil {
			return 0, err
		}
		if err = b.Start(); err != nil {
			return 0, err
		}
		active.tunnelMonitor = b
		return 0, nil
	})
	return err
}

// TunnelDefaultInterface reports the interface actually delivered by the shared
// platform into the live tunnel box's network manager.
func TunnelDefaultInterface() string {
	mu.Lock()
	defer mu.Unlock()
	if active == nil || active.tunnelMonitor == nil {
		return ""
	}
	current := active.tunnelMonitor.Network().DefaultNetworkInterface()
	if current == nil {
		return ""
	}
	return current.Name
}

func StopTunnel() error {
	_, err := utils.RunOffCgoStack(func() (int, error) {
		mu.Lock()
		defer mu.Unlock()
		if active == nil || active.tunnelMonitor == nil {
			return 0, nil
		}
		err := active.tunnelMonitor.Close()
		active.tunnelMonitor = nil
		return 0, err
	})
	return err
}
func Stop() error {
	_, err := utils.RunOffCgoStack(func() (int, error) {
		mu.Lock()
		defer mu.Unlock()
		if active == nil {
			return 0, nil
		}
		err := active.close()
		active = nil
		return 0, err
	})
	return err
}
func (f *fixture) close() error {
	f.closeStream()
	if f.tunnelMonitor != nil {
		_ = f.tunnelMonitor.Close()
		f.tunnelMonitor = nil
	}
	var err error
	if f.client != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		err = f.client.Stop(ctx)
		cancel()
	}
	if f.api != nil {
		f.api.Close()
	}
	if f.echo != nil {
		_ = f.echo.Close()
	}
	if f.hadPort {
		_ = os.Setenv("RADIANCE_PEER_EXTERNAL_PORT", f.oldPort)
	} else {
		_ = os.Unsetenv("RADIANCE_PEER_EXTERNAL_PORT")
	}
	return err
}
