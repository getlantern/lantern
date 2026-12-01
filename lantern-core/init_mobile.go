//go:build android || ios || darwin

package lanterncore

import (
	"context"
	"runtime"

	"github.com/getlantern/radiance/backend"
	"github.com/getlantern/radiance/ipc"

	"github.com/getlantern/lantern/lantern-core/utils"
)

func createClient(ctx context.Context, opts *utils.Opts) (*ipc.Client, error) {
	if runtime.GOOS == "android" {
		return ipc.NewRemoteClient(), nil
	}
	return ipc.NewClient(ctx, backendOptions(opts))
}

// backendOptions keeps the saved telemetry_enabled setting once
// TelemetryConsentKept, and otherwise starts with telemetry off. The app's
// client can use the extension's backend instead of its own, so this path
// never records the reset: the extension does, or the user's choice.
func backendOptions(opts *utils.Opts) backend.Options {
	return backend.Options{
		DataDir:                  opts.DataDir,
		LogDir:                   opts.LogDir,
		DeviceID:                 opts.Deviceid,
		LogLevel:                 opts.LogLevel,
		Locale:                   opts.Locale,
		TimeZone:                 opts.TimeZone,
		PreserveTelemetryConsent: TelemetryConsentKept(opts.DataDir),
		EnvOverrides:             opts.RadianceEnvOverrides(),
		UserMessageCapabilities:  utils.UserMessageCapabilities(),
	}
}
