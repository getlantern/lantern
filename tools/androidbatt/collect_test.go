package main

import (
	"os"
	"testing"
)

// The instrumentation test runs the copy in its assets.
func TestCollectScriptAssetIsCurrent(t *testing.T) {
	const asset = "../../android/app/src/androidTest/assets/androidbatt-collect.sh"
	got, err := os.ReadFile(asset)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != collectScript() {
		t.Errorf("%s is stale; regenerate it with: go run ./tools/androidbatt collect-script > %s", asset, asset[len("../../"):])
	}
}
