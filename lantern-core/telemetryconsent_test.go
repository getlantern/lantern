package lanterncore

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestTelemetryConsentKept(t *testing.T) {
	dir := t.TempDir()
	assert.False(t, TelemetryConsentKept(dir), "reset until the marker exists")

	MarkTelemetryConsentKept(dir)
	assert.True(t, TelemetryConsentKept(dir), "keep the saved setting once marked")

	assert.True(t, TelemetryConsentKept(""), "no data dir: keep the saved setting")

	// A marker that can't be checked keeps the saved setting rather than
	// resetting a choice on every start.
	notDir := filepath.Join(t.TempDir(), "file")
	require.NoError(t, os.WriteFile(notDir, nil, 0o600))
	assert.True(t, TelemetryConsentKept(notDir))
}
