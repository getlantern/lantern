//go:build android || ios || darwin

package lanterncore

import (
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/getlantern/lantern/lantern-core/utils"
)

func TestBackendOptionsKeepSavedTelemetryConsent(t *testing.T) {
	o := backendOptions(&utils.Opts{TelemetryConsent: true})
	assert.True(t, o.PreserveTelemetryConsent)
	assert.False(t, o.TelemetryConsent, "a startup consent value must not reach radiance")
}
