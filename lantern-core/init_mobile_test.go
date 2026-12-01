//go:build android || ios || darwin

package lanterncore

import (
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/getlantern/lantern/lantern-core/utils"
)

func TestBackendOptionsResetTelemetryOnce(t *testing.T) {
	o := backendOptions(&utils.Opts{TelemetryConsent: true})
	assert.True(t, o.PreserveTelemetryConsent, "a startup consent value must not overwrite the saved one")
	assert.True(t, o.ResetTelemetryConsentOnce)
}
