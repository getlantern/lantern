package lanterncore

import (
	"context"
	"errors"
	"testing"

	"github.com/getlantern/radiance/common/settings"
	"github.com/getlantern/radiance/telemetry"
	"github.com/stretchr/testify/require"
)

type appEventRecorder struct {
	prefs  settings.Settings
	err    error
	events []telemetry.AppEvent
}

func (r *appEventRecorder) Settings(context.Context) (settings.Settings, error) {
	return r.prefs, r.err
}

func (r *appEventRecorder) RecordAppEvent(_ context.Context, event telemetry.AppEvent) error {
	r.events = append(r.events, event)
	return nil
}

func TestRecordAppEventRequiresCurrentConsent(t *testing.T) {
	for _, tc := range []struct {
		name  string
		prefs settings.Settings
		err   error
	}{
		{"disabled", settings.Settings{settings.TelemetryKey: false}, nil},
		{"missing", settings.Settings{}, nil},
		{"wrong type", settings.Settings{settings.TelemetryKey: "true"}, nil},
		{"unreadable", settings.Settings{settings.TelemetryKey: true}, errors.New("settings unavailable")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			recorder := &appEventRecorder{prefs: settings.Settings{settings.TelemetryKey: true}}
			event := telemetry.AppEvent{Name: "checkout.opened", Attributes: map[string]string{"checkout.source": "settings"}}
			require.NoError(t, recordAppEvent(t.Context(), recorder, event.Name, `{"checkout.source":"settings"}`))
			require.Equal(t, []telemetry.AppEvent{event}, recorder.events)

			recorder.prefs, recorder.err = tc.prefs, tc.err
			require.NoError(t, recordAppEvent(t.Context(), recorder, "checkout.exited", "{}"))
			require.Len(t, recorder.events, 1)
		})
	}
}
