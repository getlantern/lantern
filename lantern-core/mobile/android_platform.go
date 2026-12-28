package mobile

import (
	"context"

	"github.com/sagernet/sing-box/experimental/libbox"

	"github.com/getlantern/lantern/lantern-core/utils"
)

// AndroidPlatformInterface distinguishes a restart superseded by Stop from a startup failure.
type AndroidPlatformInterface interface {
	libbox.PlatformInterface
	// RestartService returns false without an error only when Stop took over.
	RestartService() (bool, error)
	PostServiceClose()
}

type androidPlatform struct{ AndroidPlatformInterface }

func (p androidPlatform) RestartService() error {
	restarted, err := p.AndroidPlatformInterface.RestartService()
	if err == nil && !restarted {
		return context.Canceled
	}
	return err
}

// StartAndroidIPCServer adapts Android's restart result to the native VPN lifecycle.
func StartAndroidIPCServer(platform AndroidPlatformInterface, opts *utils.Opts) error {
	return StartIPCServer(androidPlatform{platform}, opts)
}
