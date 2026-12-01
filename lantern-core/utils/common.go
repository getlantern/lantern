package utils

import (
	commonenv "github.com/getlantern/radiance/common/env"
	"github.com/sagernet/sing-box/experimental/libbox"
)

type Opts struct {
	LogDir     string
	DataDir    string
	Deviceid   string
	AppVersion string
	LogLevel   string
	Locale     string
	TimeZone   string
	Env        string
	// TelemetryConsent is ignored: the backend keeps the saved
	// telemetry_enabled setting, or starts it off once (TelemetryConsentKept).
	TelemetryConsent bool
	Platform         PlatformInterface
}

// RadianceEnvOverrides returns values that mobile and extension processes may
// not inherit from the host. In particular, Radiance needs the installed app
// version for message targeting.
func (o *Opts) RadianceEnvOverrides() map[string]string {
	if o == nil || o.AppVersion == "" {
		return nil
	}
	return map[string]string{commonenv.AppVersion.String(): o.AppVersion}
}

// IsStaging reports whether Env selects the staging environment. Both
// spellings are accepted; keep every env check on this method so the
// vocabulary can't drift between call sites.
func (o *Opts) IsStaging() bool {
	return o.Env == "stage" || o.Env == "staging"
}

type PrivateServerEventListener interface {
	OpenBrowser(url string) error
	OnPrivateServerEvent(event string)
	OnError(err string)
}

// FlutterEvent represents the structure sent to Flutter.
type FlutterEvent struct {
	Type    string `json:"type"`
	Message string `json:"message"`
}

type FlutterEventEmitter interface {
	SendEvent(event *FlutterEvent)
}

// highVolumeEvents arrive too often to log their payloads, as the iOS, macOS and
// Android listeners treat them too. The snapshots come every second while sharing
// and carry the addresses of the peers relayed.
var highVolumeEvents = map[string]bool{
	"peer-connection":    true,
	"data-cap-event":     true,
	"unbounded-snapshot": true,
	"peer-snapshot":      true,
}

// IsHighVolumeEvent reports whether only an event's type should be logged.
func IsHighVolumeEvent(eventType string) bool {
	return highVolumeEvents[eventType]
}

// LogListener receives log entries streamed from the IPC client.
type LogListener interface {
	OnLogEntry(entry string)
}

type PlatformInterface interface {
	libbox.PlatformInterface
	RestartService() error
	PostServiceClose()
}

// SameInterfaceUpdateListener compares the Go listener behind gomobile proxies.
func SameInterfaceUpdateListener(a, b libbox.InterfaceUpdateListener) bool {
	return a != nil && b != nil && a == b
}
