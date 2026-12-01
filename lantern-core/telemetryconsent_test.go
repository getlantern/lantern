package lanterncore

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/getlantern/radiance/common/settings"
	"github.com/stretchr/testify/assert"
)

type fakeConsentSettings struct {
	telemetry any
	patchErrs []error
	patches   int
}

func (f *fakeConsentSettings) PatchSettings(_ context.Context, updates settings.Settings) (settings.Settings, error) {
	f.patches++
	if len(f.patchErrs) > 0 {
		err := f.patchErrs[0]
		f.patchErrs = f.patchErrs[1:]
		return nil, err
	}
	f.telemetry = updates[settings.TelemetryKey]
	return updates, nil
}

func TestResetTelemetryConsent(t *testing.T) {
	ctx := context.Background()

	t.Run("turns telemetry off once", func(t *testing.T) {
		dir := t.TempDir()
		client := &fakeConsentSettings{telemetry: true}

		resetTelemetryConsent(ctx, client, nil, dir, nil)
		assert.Equal(t, false, client.telemetry)
		assert.FileExists(t, filepath.Join(dir, telemetryConsentResetMarker))

		// A user who then opts in keeps it.
		client.telemetry = true
		resetTelemetryConsent(ctx, client, nil, dir, nil)
		assert.Equal(t, true, client.telemetry)
		assert.Equal(t, 1, client.patches)
	})

	t.Run("retries while the backend comes up", func(t *testing.T) {
		dir := t.TempDir()
		client := &fakeConsentSettings{telemetry: true, patchErrs: []error{errors.New("not ready")}}

		resetTelemetryConsent(ctx, client, nil, dir, []time.Duration{time.Millisecond})
		assert.Equal(t, false, client.telemetry)
		assert.FileExists(t, filepath.Join(dir, telemetryConsentResetMarker))
	})

	t.Run("leaves the marker unset when the reset fails", func(t *testing.T) {
		dir := t.TempDir()
		client := &fakeConsentSettings{telemetry: true, patchErrs: []error{errors.New("down"), errors.New("down")}}

		resetTelemetryConsent(ctx, client, nil, dir, []time.Duration{time.Millisecond})
		assert.Equal(t, true, client.telemetry)
		assert.NoFileExists(t, filepath.Join(dir, telemetryConsentResetMarker))
	})

	t.Run("leaves the marker unset when the local reload fails", func(t *testing.T) {
		dir := t.TempDir()
		client := &fakeConsentSettings{telemetry: true}

		resetTelemetryConsent(ctx, client, func() error { return errors.New("reload") }, dir, nil)
		assert.NoFileExists(t, filepath.Join(dir, telemetryConsentResetMarker))
	})
}
