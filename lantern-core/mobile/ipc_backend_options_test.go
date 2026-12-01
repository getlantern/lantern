package mobile

import (
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/getlantern/lantern/lantern-core/utils"
)

func TestIPCBackendOptionsResetTelemetryOnce(t *testing.T) {
	o := ipcBackendOptions(nil, &utils.Opts{TelemetryConsent: true}, "info")
	assert.True(t, o.PreserveTelemetryConsent, "a startup consent value must not overwrite the saved one")
	assert.True(t, o.ResetTelemetryConsentOnce)
}
