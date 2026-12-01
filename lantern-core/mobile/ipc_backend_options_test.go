package mobile

import (
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/getlantern/lantern/lantern-core/utils"
)

func TestIPCBackendOptionsKeepSavedTelemetryConsent(t *testing.T) {
	o := ipcBackendOptions(nil, &utils.Opts{TelemetryConsent: true}, "info")
	assert.True(t, o.PreserveTelemetryConsent)
	assert.False(t, o.TelemetryConsent, "a startup consent value must not reach radiance")
}
