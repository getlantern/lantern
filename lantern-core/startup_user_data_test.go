package lanterncore

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/getlantern/radiance/account"
)

func TestStartupUserDataFetchSignsOutRejectedToken(t *testing.T) {
	original := startupUserDataFetchDelays
	t.Cleanup(func() { startupUserDataFetchDelays = original })
	startupUserDataFetchDelays = make([]time.Duration, len(original))

	rejected := fmt.Errorf("wrapped: %w", account.ErrNotAuthorized)
	offline := errors.New("network unreachable")
	repeat := func(err error, n int) []error {
		out := make([]error, n)
		for i := range out {
			out[i] = err
		}
		return out
	}
	attempts := len(original) + 1
	for _, tt := range []struct {
		name         string
		results      []error
		signOutFails bool
		wantSignOuts int
		want         []string
	}{
		{name: "second rejection signs out", results: repeat(rejected, 2), wantSignOuts: 1, want: []string{EventTypeAccountNotAuthorized}},
		{name: "rejected once the network is up", results: append(repeat(offline, 3), repeat(rejected, 2)...), wantSignOuts: 1, want: []string{EventTypeAccountNotAuthorized}},
		{name: "rejections need not be in a row", results: []error{rejected, offline, rejected}, wantSignOuts: 1, want: []string{EventTypeAccountNotAuthorized}},
		{name: "account was left alone", results: repeat(rejected, attempts), signOutFails: true, wantSignOuts: attempts - 1},
		{name: "one rejection only", results: append(repeat(offline, attempts-1), rejected)},
		{name: "network errors only", results: repeat(offline, attempts)},
		{name: "rejection clears", results: []error{rejected, nil}, want: []string{EventTypeUserData}},
	} {
		t.Run(tt.name, func(t *testing.T) {
			emitter := &recordingFlutterEmitter{}
			lc := &LanternCore{ctx: context.Background(), eventEmitter: emitter}
			calls, signOuts := 0, 0
			lc.fetchUserDataAtStartup(123, func() error {
				err := tt.results[calls]
				calls++
				return err
			}, func() bool {
				signOuts++
				return !tt.signOutFails
			})
			require.Equal(t, len(tt.results), calls)
			require.Equal(t, tt.wantSignOuts, signOuts)
			var got []string
			for _, event := range emitter.events {
				got = append(got, event.Type)
			}
			require.Equal(t, tt.want, got)
		})
	}
}
