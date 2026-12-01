package lanterncore

import (
	"errors"
	"log/slog"
	"os"
	"path/filepath"
)

const telemetryConsentResetMarker = ".telemetry-consent-reset"

// TelemetryConsentKept reports whether radiance should keep the saved
// telemetry_enabled setting at startup. Until the reset marker exists it
// doesn't: on Android, iOS and macOS every start used to overwrite the saved
// choice from a stale marker file, so no saved value there is known to be the
// user's, and the backend starts once with telemetry off instead. Radiance
// applies that while constructing the backend, before telemetry or any UI
// reads it. If the marker can't be checked, the saved value is kept.
func TelemetryConsentKept(dataDir string) bool {
	if dataDir == "" {
		return true
	}
	_, err := os.Stat(filepath.Join(dataDir, telemetryConsentResetMarker))
	if errors.Is(err, os.ErrNotExist) {
		return false
	}
	if err != nil {
		slog.Warn("Unable to check the telemetry consent reset; keeping the saved setting", "error", err)
	}
	return true
}

// MarkTelemetryConsentKept records that the saved setting is the user's, so
// later starts keep it: after a backend started with telemetry off, and after
// the user chose either way.
func MarkTelemetryConsentKept(dataDir string) {
	if dataDir == "" {
		return
	}
	if err := os.WriteFile(filepath.Join(dataDir, telemetryConsentResetMarker), nil, 0o600); err != nil {
		slog.Warn("Unable to record the telemetry consent reset", "error", err)
	}
}
