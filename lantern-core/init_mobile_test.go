//go:build android || ios || darwin

package lanterncore

import (
	"testing"

	"github.com/stretchr/testify/assert"

	"github.com/getlantern/lantern/lantern-core/utils"
)

func TestBackendOptionsResetTelemetryUntilMarked(t *testing.T) {
	dir := t.TempDir()
	o := backendOptions(&utils.Opts{DataDir: dir, TelemetryConsent: true})
	assert.False(t, o.PreserveTelemetryConsent, "the first start resets the saved setting")
	assert.False(t, o.TelemetryConsent, "and resets it to off, whatever the caller passes")

	MarkTelemetryConsentKept(dir)
	o = backendOptions(&utils.Opts{DataDir: dir, TelemetryConsent: true})
	assert.True(t, o.PreserveTelemetryConsent)
	assert.False(t, o.TelemetryConsent, "a startup consent value must not reach radiance")
}
