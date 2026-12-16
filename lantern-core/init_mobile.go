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

// backendOptions keeps the saved telemetry_enabled setting, after turning it
// off once: earlier versions overwrote it at every start from a stale value,
// so it isn't known to be the user's choice.
func backendOptions(opts *utils.Opts) backend.Options {
	return backend.Options{
		DataDir:                   opts.DataDir,
		LogDir:                    opts.LogDir,
		DeviceID:                  opts.Deviceid,
		LogLevel:                  opts.LogLevel,
		Locale:                    opts.Locale,
		TimeZone:                  opts.TimeZone,
		PreserveTelemetryConsent:  true,
		ResetTelemetryConsentOnce: true,
		EnvOverrides:              opts.RadianceEnvOverrides(),
		UserMessageCapabilities:   utils.UserMessageCapabilities(),
	}
}
