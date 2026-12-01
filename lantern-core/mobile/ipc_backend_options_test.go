package mobile

import (
	"testing"

	"github.com/stretchr/testify/assert"

	lanterncore "github.com/getlantern/lantern/lantern-core"
	"github.com/getlantern/lantern/lantern-core/utils"
)

func TestIPCBackendOptionsResetTelemetryUntilMarked(t *testing.T) {
	dir := t.TempDir()
	o := ipcBackendOptions(nil, &utils.Opts{DataDir: dir, TelemetryConsent: true}, "info")
	assert.False(t, o.PreserveTelemetryConsent, "the first start resets the saved setting")
	assert.False(t, o.TelemetryConsent, "and resets it to off, whatever the caller passes")

	lanterncore.MarkTelemetryConsentKept(dir)
	o = ipcBackendOptions(nil, &utils.Opts{DataDir: dir, TelemetryConsent: true}, "info")
	assert.True(t, o.PreserveTelemetryConsent)
	assert.False(t, o.TelemetryConsent, "a startup consent value must not reach radiance")
}
