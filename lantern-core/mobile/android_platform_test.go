package mobile

import (
	"context"
	"errors"
	"testing"
)

type restartPlatform struct {
	AndroidPlatformInterface
	restarted bool
	err       error
}

func (p restartPlatform) RestartService() (bool, error) { return p.restarted, p.err }

func TestAndroidRestartService(t *testing.T) {
	failure := errors.New("startup failed")
	for _, tt := range []struct {
		name     string
		platform restartPlatform
		want     error
	}{
		{"restarted", restartPlatform{restarted: true}, nil},
		{"stopped", restartPlatform{}, context.Canceled},
		{"failed", restartPlatform{err: failure}, failure},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if err := (androidPlatform{tt.platform}).RestartService(); !errors.Is(err, tt.want) {
				t.Fatalf("RestartService() = %v, want %v", err, tt.want)
			}
		})
	}
}
