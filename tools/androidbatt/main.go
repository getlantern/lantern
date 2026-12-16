// Androidbatt measures the battery cost of the Lantern Android app
// while it idles connected on LTE, on a physical phone.
//
// It builds Lantern for Android from the lantern checkout it runs in,
// optionally with another radiance checkout, installs it, connects it,
// measures one screen-off window and collects what is needed to explain the
// result. See README.md.
//
// Usage:
//
//	androidbatt build [-radiance DIR [-ref REF]] [-swap | -base-apk APK] -o OUT.apk
//	androidbatt measure [build flags] [-o bin/androidbatt.apk] [run flags]
//	androidbatt run [-apk APK] [-serial S] [-minutes 60] [-settle 3m] [-out DIR] [-label NAME] [-package P]
//	androidbatt analyze -run DIR [-package P] [-uid N] [-iface NAME]
//	androidbatt collect-script > android/app/src/androidTest/assets/androidbatt-collect.sh
package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	var err error
	switch os.Args[1] {
	case "build":
		err = cmdBuild(ctx, os.Args[2:])
	case "run":
		err = cmdRun(ctx, os.Args[2:])
	case "measure":
		err = cmdMeasure(ctx, os.Args[2:])
	case "analyze":
		err = cmdAnalyze(os.Args[2:])
	case "collect-script":
		_, err = fmt.Print(collectScript())
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "androidbatt:", envReplacer(secretEnv).Replace(err.Error()))
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: androidbatt build|run|measure|analyze|collect-script [flags]; see go doc ./tools/androidbatt")
	os.Exit(2)
}
