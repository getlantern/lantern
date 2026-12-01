package lanterncore

import (
	"context"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/getlantern/radiance/common/settings"
)

const telemetryConsentResetMarker = ".telemetry-consent-reset"

type consentSettings interface {
	PatchSettings(ctx context.Context, updates settings.Settings) (settings.Settings, error)
}

// resetTelemetryConsent turns telemetry off once. On Android, iOS and macOS,
// every start used to overwrite the saved choice with a stale marker file's
// value, so no saved value there is known to be the user's. They can turn it
// back on in Settings, and that choice now persists. Like
// migrateNightlyLogLevel it goes through the IPC client, retries while the
// backend comes up, and records the marker only once the patch succeeds.
func resetTelemetryConsent(ctx context.Context, client consentSettings, migrateLocal func() error, dataDir string, delays []time.Duration) {
	if dataDir == "" {
		return
	}
	marker := filepath.Join(dataDir, telemetryConsentResetMarker)
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		return
	}
	for i := 0; ; i++ {
		_, err := client.PatchSettings(ctx, settings.Settings{settings.TelemetryKey: false})
		if err == nil {
			slog.Info("Reset telemetry consent to off once")
			break
		}
		if ctx.Err() != nil {
			return
		}
		if i == len(delays) {
			slog.Warn("Telemetry consent reset failed; retrying next launch", "error", err)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delays[i]):
		}
	}
	if migrateLocal != nil {
		if err := migrateLocal(); err != nil {
			slog.Warn("Telemetry consent reset not loaded locally; retrying next launch", "error", err)
			return
		}
	}
	if err := os.WriteFile(marker, nil, 0o600); err != nil {
		slog.Warn("Unable to record telemetry consent reset", "error", err)
	}
}
