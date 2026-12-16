# androidbatt

`androidbatt` measures what the Lantern Android app costs in battery while it
sits connected and idle on LTE, on a physical phone. It builds Lantern from
the lantern checkout it runs in, optionally with a radiance checkout in place
of the version lantern pins, installs it, connects it, turns the screen off
for one window (60 minutes by default) and collects everything needed to
explain the numbers, not just reproduce them.

From the lantern repository root, with radiance checked out beside it, one
command builds the APK, installs it, runs the window and analyses it:

```sh
make androidbatt radiance=../radiance
```

That runs `androidbatt measure`. The same steps one at a time:

```sh
go build -o bin/androidbatt ./tools/androidbatt
bin/androidbatt build -radiance ../radiance -o bin/lantern.apk
bin/androidbatt run -apk bin/lantern.apk
```

`run` (and `measure`) prints a summary and leaves a run directory (under
`bin/androidbatt-runs/` by default) with the raw data, `result.json` and a
`README.md` that tells an agent what each file is.

In a terminal, `build`, `run` and `measure` list their stages and redraw
them in place, with bars for the settling and measurement windows and a
Total bar below. The Total shows `--:--` for the total time until settling
starts, since build times vary; until then its bar only creeps forward as
stages pass. Messages such as warnings and "you can leave the phone now"
print above the stages, and the build's own output (gomobile, Gradle,
Flutter) goes only to `OUT.apk.build.log`, whose path is printed first.
Elsewhere (piped, or redirected to a file) they print one line per stage
and stream the build's output as it runs. `NO_COLOR` turns off bold and dim
text.

## Setup (once)

On the host (Linux or macOS; Windows is not supported):

- Go, and the Android SDK with platform-tools, build-tools and an NDK
  (`make install-android-sdk` installs the versions lantern's Makefile
  pins). `androidbatt` uses the SDK at `ANDROID_HOME`, else
  `ANDROID_SDK_ROOT`, else the default location (`~/Android/Sdk` on Linux,
  `~/Library/Android/sdk` on macOS), and runs the `adb`, `zipalign`,
  `apksigner` and `aapt2` in it, not ones on `PATH`. Builds use the NDK at
  `ANDROID_NDK_HOME`, else the newest one in the SDK's `ndk` directory, else
  its `ndk-bundle`, and pass both on to lantern's make. That is gomobile's
  own default, except that gomobile would pass over an NDK that can't build
  for lantern's API level or arm64, where the build fails instead; set
  `ANDROID_NDK_HOME` then. `build.json` records the SDK and NDK used.
- A lantern checkout that can build Android: `make build-android` and a
  release APK build work in it, with whatever it needs for that
  (`make install-gomobile`, Flutter, `python3`, `app.env` as lantern's
  `README-dev.md` describes, and the JDK lantern's CI uses, 21 at the time of
  writing, as `JAVA_HOME`). `androidbatt` assumes this and fails when
  lantern's build does; running `make build-android` once is a quick check
  before the first full build.
- `~/.android/debug.keystore`. Any Android debug build creates it, including
  a full `androidbatt build`; swap builds need it to exist.

On the phone (arm64, Android 11 or later, no root needed):

1. Enable developer options and USB debugging, and connect it over USB; it
   stays connected for the whole run, which reports the battery as unplugged
   in software while USB keeps charging it. With more than one device
   attached, pass `-serial` (or set `ANDROID_SERIAL`).
2. Use a SIM with mobile data on LTE. Turn Wi-Fi off, and turn off other VPNs
   and Android's always-on VPN setting.
3. Build an APK (below) and install it once with
   the SDK's `platform-tools/adb install -r bin/lantern.apk`, or with a
   first `androidbatt run -apk`, which installs before it connects and stops
   if you aren't connected yet. Open Lantern, sign in to your own account and
   connect, accepting Android's VPN prompt. `androidbatt` never handles
   credentials; it only reads the account tier from the app's Settings
   screen. If a Lantern signed with another key (for example from Google
   Play) is installed, the first install fails: uninstall it, which signs you
   out, then install and sign in again. Builds from `androidbatt` are signed
   with your debug key (unless lantern has a release keystore configured,
   which full builds then use), so later ones install over each other and
   keep you signed in.
4. Keep the phone unlocked when a run starts. It connects through the UI, and
   once it prints "connected" the phone can be left alone. If it can't find
   the connect switch, it says so and stops; open Lantern's home screen and
   rerun. If a run is killed outright, the phone may still report itself
   unplugged until `adb shell dumpsys battery reset`.

## Building

Run `androidbatt build` from anywhere in a lantern checkout, or the make
recipe from its root:

```sh
androidbatt build [-radiance DIR [-ref REF]] [-swap | -base-apk APK] [-log-level LEVEL] [-exec-trace] -o OUT.apk
make build-androidbatt [radiance=../radiance] [ref=REF] [swap=1 | base_apk=APK] [log_level=LEVEL] [exec_trace=1] [apk=bin/androidbatt.apk]
```

`swap` and `exec_trace` are off when empty, `0`, `false` or `no`.

- **lantern**: the checkout it runs in, as checked out, uncommitted and
  untracked changes included (except changes to `androidbatt` itself, which
  never reach the APK). To build another lantern ref, check it out or use a
  worktree; git leaves `app.env` out of a new worktree, so copy it in for a
  full build (`build` refuses without it). Use a lantern branch when a
  radiance change needs a lantern change.
- **radiance**: without `-radiance`, whatever lantern's `go.mod` names: the
  required version, or the target of a `replace` (a local git checkout's
  commit and diff are recorded). A `go.work` is ignored (`GOWORK=off`, with a
  warning) so the build matches the recorded `go.mod`; use `-radiance` to
  build a local checkout. That builds lantern as it is, a baseline for a
  radiance change or the build for a lantern-only one. `-radiance DIR` builds
  that checkout instead, uncommitted and untracked changes included, and
  `-ref` a branch, tag or commit of its repository from a temporary worktree.

With `-radiance`, the build points lantern's `go.mod` at the radiance tree
with a `replace`. A `replace` only applies in the main module, so radiance's
own `replace` directives are copied too; where lantern replaces the same
module differently, radiance's wins and the build records a warning. Either
way, the build runs lantern's own make targets with the ABIs narrowed to `arm64-v8a`
(`android.abis=arm64-v8a` on the make command line):

- **full** (default): `build-android`, `pubget`, `gen`, then lantern's
  `android_apk_for_abi` recipe for arm64, the same `flutter build apk
  --release` lantern ships. Without a release keystore configured, Gradle
  signs it with the debug key.
- **swap** (`-swap` or `-base-apk`): `build-android` only, then the AAR's
  `libgojni.so` replaces the one in a base APK, other ABIs' libraries are
  dropped (so the result is arm64-only, like a full build), and it is zipaligned
  (16 KiB pages) and debug-signed. The base is `-base-apk`, or with `-swap`
  the public release APK of the tag lantern is checked out at, checked
  against the sha256 in its `update.json`. The build refuses when the two
  libraries' JNI entry points differ, a sign that the base APK's Java and
  Kotlin don't match. It is faster, needs no Flutter, and keeps the app's
  Dart code byte for byte as shipped, but includes only lantern's Go changes.

Start with a full build. Swap suits a Go-only change measured against a
released app: `-swap` needs lantern checked out exactly at a release tag and
network access to download it, while `-base-apk` takes any APK of the same
lantern version. A release tag may predate `androidbatt`: check it out in a
worktree (`git worktree add ../lantern-vX.Y.Z vX.Y.Z`) and run there a binary
built from a checkout that has it. A successful build ends with
`built OUT.apk (sha256 ...)`.

The build edits lantern's `go.mod` (at least a comment marking the build),
`go.sum` and `android/app/libs` AAR in place and restores them afterwards, even on Ctrl-C. Only one androidbatt
build can use a lantern checkout at a time. Tracked files lantern's build
regenerates (such as `*.g.dart` from `make gen`) are put back as they were:
files you had changed (staged or not) from a backup, the rest from `HEAD`,
leaving the index alone. Don't edit the lantern checkout while a build runs:
a change to a file the build didn't touch is restored from `HEAD`. Its
untracked outputs (`bin/`, `build/`) stay, as from any lantern build.

If the process is killed outright, `go.mod` keeps a comment naming the backup
directory (`androidbatt-backup-*` in lantern's git directory, removed after a
successful restore), which `OUT.apk.build.log` also names, and the next build
refuses until `go.mod` is restored. The directory holds the pre-build `go.mod`,
`go.sum`, AAR and any tracked files you had changed, at their paths in
lantern. Copy them back; a `go.sum`, AAR or changed file the backup lacks
didn't exist before, so delete it (lantern's `.gitignore` hides the AAR from `git status`, and
`make build-android` rebuilds it). Check `git status` for regenerated files.

The built app switches radiance to `-log-level` when it starts, `debug` by
default, so the analysis can name user-message polls without a message and
datacap stream events, which radiance logs only at debug. App-connection open
time needs `trace`: sing-box logs a clean finish at debug, but a close that
ends in a closed or canceled error, the usual teardown, only at trace. Release builds pass no level, so a Go build
overlay (`-overlay` added to `GOFLAGS`) replaces lantern's
`lantern-core/mobile/mobile.go` with a copy that sets `RADIANCE_LOG_LEVEL`
when the library loads, leaving lantern's tree as it is. The build refuses if
`GOFLAGS` already has an overlay. Radiance saves the level in the app's
settings, where it stays after the test build is replaced. A release build
resets a saved `trace` to its own level when it starts, but keeps `debug`:
set that back in the app's Developer Mode (Log level), or with a build at
`-log-level info`. `-log-level ''` (`log_level=` for make) leaves
the app's level alone. Debug and trace logging cost CPU, so compare runs
built at the same level; `build.json` records it as `log_level`, and the
analysis warns when the logs show another level.

`-exec-trace` (`exec_trace=1`) adds Go's execution tracer to the same
overlay, for finding which code sends traffic the logs don't name. A
goroutine in the app looks every 5 s for `exectrace.start` in the app's
external files directory (`/sdcard/Android/data/PACKAGE/files`) and traces
while it exists. `run` creates it with the batterystats reset and deletes it
when the window ends, or when the run stops early, then pulls the trace into
the run directory as `exectrace.out`; so the trace starts up to 5 s after the
window does and ends up to 5 s after it. A trace that can't be copied stays
on the phone, and the warning gives its path. `run` arms the tracer for an APK it
installs from a `-exec-trace` build and for an APK it didn't install, whose
build it can't know; an app without the tracer ignores the file. A trace
problem only warns: it doesn't invalidate the battery measurement. If the
host dies mid-window, the file stays and the app keeps tracing until the
next run deletes it or the build is replaced. Inspect
it with `go tool trace` or `golang.org/x/exp/trace`: a goroutine blocked on
the network carries the stack that blocked it, and its creation event the
stack that started it. The tracer and its 5 s look cost CPU and wakeups,
and a trace grows by roughly 3 MB a minute, so use short windows and don't
compare a traced run's battery figures with untraced runs.
`build.json` records it as `exec_trace`.

`OUT.apk` must be outside lantern or git-ignored there (for example under
`bin/`), sidecars included. Next to it the build writes `OUT.apk.build.json`
(mode, both trees' commits and how each was chosen, the replaces applied, log level,
base APK, APK and signer sha256, toolchain, warnings),
`OUT.apk.radiance.diff` and `OUT.apk.lantern.diff` (uncommitted changes, when
any), `OUT.apk.go.mod` (the go.mod built with) and `OUT.apk.build.log`. The
diffs include untracked files in full, which `build.json` and the log list:
keep local secrets out of both checkouts, or in ignored files. Once a build
holds the lantern checkout, it deletes `OUT.apk` and these files, so a build
that fails after that leaves no earlier APK beside them. `run` copies them into the run directory, and
refuses an APK whose `build.json` names another APK's sha256.

## Running

```sh
androidbatt run [-apk APK] [-serial S] [-minutes 60] [-settle 3m] [-out bin/androidbatt-runs] [-label NAME] [-network cellular|wifi]
androidbatt measure [build flags] [-o bin/androidbatt.apk] [run flags, without -apk]
make androidbatt [build variables] [serial=S] [minutes=60] [settle=3m] [runs=bin/androidbatt-runs] [label=NAME] [network=wifi]
```

`make androidbatt` runs `androidbatt measure`, which takes `build`'s flags
(with `-o` defaulting to `bin/androidbatt.apk`) and `run`'s, builds, then
runs with that APK, so one Total bar covers both.

Without `-apk` it measures the Lantern already installed. A run:

1. installs the APK (`adb install -r`) and looks up Lantern's UID;
2. refuses to start unless Wi-Fi is off and Android's default network is
   cellular with a SIM on LTE (`gsm.network.type` `LTE` or `LTE_CA`). The
   cellular interface is the default network's, read from
   `dumpsys connectivity` (on many phones `rmnet_data0`, but the IMS network
   has its own `rmnet` interface, so the name is not assumed). Whether the
   data connection stayed on LTE is checked afterwards, from batterystats;
3. clears logcat and streams it to the host for the rest of the run, because
   the phone's buffer can't hold an hour of Lantern's logs;
4. restarts Lantern, taps its connect switch (found in a `uiautomator` dump
   by shape, since Flutter gives it no label), waits for `tun0`, and reads
   the account tier from Settings. It refuses if `tun0` is up before the tap,
   which means another VPN or Android's always-on VPN setting owns it;
5. starts a `/proc/net/dev` sampler on the phone (every 2 s: cellular
   interface, `wlan0`, `tun0`);
6. waits the settle time (3 min), then unplugs the battery in software,
   turns the screen off, snapshots Lantern's threads after 5 s, and resets
   batterystats, which starts the window (`t.start`);
7. waits on the phone until `t.start` plus the window and, in the same phone
   command, snapshots the threads again and dumps batterystats (text, and
   checkin format with `-c`: `--checkin` would return a saved earlier session
   if Android has one); then collects alarms, connectivity and the Doze state;
8. restores the battery state and checks the network again. The run is
   marked invalid if the default network, its interface or LTE changed,
   Wi-Fi was on at the end, `tun0` was down at the end, Lantern's process
   restarted, or a collector lost data; the analysis adds its own checks;
9. analyses the run directory and prints the summary: validity, battery
   cost, what held the radio on (the verdict, the causes largest first and
   Android's per-app radio time), Lantern's traffic and work, and logcat
   health. It is in colour on a terminal, and `summary.txt` keeps a plain
   copy.

Timed waits run on the phone, so the host's sleep can't stretch them.

### On-device runs

`run` needs the phone on USB for the whole window. `androidbatt
collect-script` prints a shell script that collects the same files on the
phone itself, from the same pieces `run` uses, with Lantern already
connected. A copy is checked in as the instrumentation test
`BatteryIdleTest`'s asset (a test keeps it current); the test connects
Lantern, runs it and leaves a run directory in `/sdcard/androidbatt-run`,
which is how a window runs on Firebase Test Lab:

```sh
# Firebase Test Lab workflow inputs
test_target: lib/main.dart
instrumentation_args: class=org.getlantern.lantern.BatteryIdleTest
```

By hand: push the script, run
`sh androidbatt-collect.sh PACKAGE SETTLE_S WINDOW_S OUT_DIR [IFACE]` as the
shell user, pull `OUT_DIR` and pass it to `androidbatt analyze -run`. It
records less in `meta.json` than `run` and does not check that the network
stayed the same.

### Wi-Fi runs

`-network wifi` (`make androidbatt network=wifi`) measures on Wi-Fi instead,
for phones without a SIM. It needs Wi-Fi as the default network, samples its
interface in place of the cellular one, and skips the LTE checks. Lantern's
traffic, probes, sockets, CPU and context switches are measured as on
cellular.

Radio-on time is modelled, not measured: the LTE radio is taken as on from
each 2 s sample in which the Wi-Fi interface carried packets until 11.5 s
after it, and the cause attribution runs over those stretches. `radio_source`
in `result.json` says which was used. The model shows what the same traffic
would do to an LTE radio; it counts every packet on the interface, including
other devices' broadcasts, and is not calibrated against a cellular run.
Estimated drain is Android's figure for Wi-Fi, not LTE, and there is no
per-app radio time. Compare Wi-Fi runs only with Wi-Fi runs.

## Analysing

```sh
androidbatt analyze -run DIR
```

`run` calls it at the end; it also works on run directories collected by
earlier scripts with the same file names. It writes `result.json`,
`summary.txt`, the TSVs, and the run directory's `README.md` that describes
them, replacing any earlier copies.

## Metrics

Rates use the measured window, from `t.start` through `t.end`. Event counts
include the start and exclude the end. New runs collect `bs.checkin` with
`dumpsys batterystats -c`, which includes current stats and history rows.
Older runs used `--checkin`, which can return a saved session. Analysis
skips the checkin history rows and uses the text history in `bs.txt`.

| Result fields | Definition |
|---|---|
| `window`, `batterystats_window_s`, `batterystats_start_unix` | The measured window, package, UID and cellular interface, plus elapsed time on battery and the start clock from the checkin `bt` row. The start clock uses Unix seconds with millisecond precision. |
| `netdev_largest_gap_s` | Largest gap between consecutive netdev samples with cellular-interface counters in `[t.start, t.end]`. Fewer than two samples leave this unavailable. |
| `lantern_mobile_bytes`, `lantern_wifi_bytes`, `lantern_mobile_mb_per_hour`, `lantern_wifi_mb_per_hour` | RX + TX from Lantern's checkin `nt` row, with decimal MB for rates. |
| `api_iantem_io_probe_dials`, `probe_dials` and their `_per_hour` rates | GoLog `outbound connection to api.iantem.io:80` lines for the legacy count, and `outbound connection to` lines without an `id=` for the broader probe count. |
| `user_message_fetch_count`, `datacap_event_count`, `control_connection_count` | User-message polls (completed or failed), datacap stream connects and updates, and connections radiance opens through its `bypass-in` inbound, in the window. Datacap events and polls that find no message need debug logging. |
| `probe_udp_socket_count`, `probe_udp_socket_open_s`, `longest_probe_udp_socket_s`, `other_udp_socket_count`, `other_udp_socket_open_s` | Lantern's UDP sockets that existed in the window, split by whether they opened during a probe cycle, from the socket rows the netdev sampler lists every 2 s. A socket's span runs from its first to its last sighting, clipped to the window; open seconds are the window time covered by at least one span, and the longest is the longest probe-opened span. Null when no sample in the window listed sockets, with a warning when samples outside it did; a capture whose socket reads all failed reads like a run from before the sampler listed sockets. Zero when the lists hold none of Lantern's. |
| `app_connection_open_s` | Per protocol, window seconds with at least one app connection open, from sing-box's close lines; a failed open closes the connection at once. A connection with no logged close counts as open until the window ends. Null when Lantern's GoLog has no TRACE lines in the window (every process's, when the run has no PID snapshots). Over Hysteria2, an open connection keeps its QUIC keepalive armed; the keepalive fires only after a quiet spell, so open time bounds keepalive traffic rather than measuring it. |
| `probe_cycle_count`, `config_fetch_count` | Cycles with a dial in the window and fetches in the window. `probe_cycles` and `config_fetches` retain the full capture. A cycle whose last dial came before the window can still cover its first seconds, so attribution can show probe-cycle time when the count is 0. |
| `context_switches`, `voluntary_context_switches` and their `_per_s` rates, `cpu_runtime_ns`, `cpu_s_per_hour`, `top_threads` | Totals and rates from thread snapshot deltas, plus the busiest six threads by switches per second. New and reused TIDs count from zero. Matching `starttime` values identify the same thread even after a rename. If either row lacks `starttime`, a changed name or decreased counter indicates reuse. Partial rows cannot supply a delta, and threads that exit before the end snapshot are omitted. |
| `batterystats_cpu_user_s`, `batterystats_cpu_system_s`, `batterystats_cpu_s_per_hour` | Checkin `cpu` user and system times for Lantern and their combined hourly rate. |
| `cellular_kernel_active_s`, `cellular_kernel_active_percent`, `longest_radio_on_s` | Device-wide active time from `bs.txt` and the longest stretch in its radio history. The percentage uses Android's figure when available and active seconds over the window otherwise. |
| `longest_cellular_silence_s` | Largest gap between consecutive samples with cellular packet deltas in the window. Fewer than two active samples leave this unavailable. |
| `estimated_drain_mah`, `estimated_drain_mah_per_hour` | Lantern's checkin `pwi` UID power estimate and its hourly rate. |
| `app_connection_counts`, `window_app_connection_counts` | TCP/UDP counts by protocol using matched inbound and outbound connections. The first covers `t.start` through the end of log capture and matches the summary. The second covers the measurement window only. |

`valid` combines collection status and analysis checks. `invalid_reasons`
includes collection failures such as unsuitable or changed network,
Wi-Fi on at the end, PID changes, tunnel down at the end, or failed collectors.
Analysis invalidates runs for any of these conditions, which it checks
even in directories without `meta.json`:

- A PID change between `pid.start` and `pid.end`, or `wlan0` packet growth
  within the window.
- Logcat gaps, including repeated headers for the same buffer. The first
  header for each buffer can appear anywhere in the stream. The
  `logcat.mid_file_buffer_markers` field counts repeats.
- Missing `tun0` samples within the window, no usable cellular deltas, or
  a netdev sample gap over 10 s between samples or at either window edge.
- No complete rows in either thread snapshot.
- No usable Lantern UID statistics or battery time (`bt`) in checkin,
  or neither a usable screen-on time nor a usable cellular kernel active
  time in the since-reset section of `bs.txt`.
- A difference over 120 s between the checkin duration and the measured
  duration, or between the checkin start clock and `t.start` when the
  clock is available.
- Over 5 s of screen-on time since reset or over 30 s on a reported
  non-LTE data connection type. LTE_CA and the no-service labels `none`,
  `other` and `oos` are allowed.

The generated run README lists the individual checks. Unavailable numeric
metrics are JSON `null`.

## Radio attribution

`attribution.stretches` contains radio history stretches aligned to UTC
and clipped to `[t.start, t.end]`. The list is empty when UTC alignment is
unavailable. Cellular packet deltas
are classified as tunneled when the `tun0` packet delta is positive,
untunneled when it is known zero, and unknown when it is unavailable.
`started_by` uses the first active cellular sample within 3 s of the
original history start and no later than the clipped end. The three
`*_started_radio_on_s` totals assign the clipped duration to that starter.

`by_cause` gives seconds and percentages for each stretch and overall.
Analysis starts one-second bins at each clipped start and counts the
remaining duration for a partial final bin. Each bin uses the latest active
cellular sample at or before its start within an 11.5 s tail. The cause is
`unexplained` when an eligible sample or its tunnel delta is unavailable.
Otherwise, the priority is `tunneled`, `probe_cycle`, `config_fetch`,
`user_message_fetch`, `datacap`, `control_connection`, `transport`,
`app_connection`, `probe_udp_socket`, then `untunneled_unlogged`. The
individual event causes look back up to 3 s from the sample. A user-message
poll is logged when it completes, so it also matches samples up to 3 s
before it. `probe_udp_socket` covers samples while one of Lantern's UDP
sockets marked probe-opened is open. A socket is marked when the interval
in which it opened, between the last sample without it and the first with
it, lies within a probe cycle, or overlaps one and spans at most 5 s, so it
may have opened just after the cycle. On the test phone a probe through
Hysteria2 leaves its QUIC session, and its 10 s keepalive, open until the
server closes it as idle, after a timeout set in server configuration. The
sampler lists Lantern's UDP sockets every 2 s, so their lives are measured,
not assumed. An open socket bounds its traffic rather than proving it sent
a given packet, and a probe's session that auto-select later uses for app
traffic stays in this cause for as long as it lives. Other sockets are listed in
`udpsockets.tsv` and counted, but claim no time, since one long-lived
socket would otherwise claim every untunneled sample. Probe cycles
group successive dials at most 30 s apart and cover 3 s before the first
dial through 15 s after the last. The 15 s probe tail is an analysis
assumption.

`untunneled_unlogged_inter_burst_periods` shows the rounded-second gaps
between qualifying burst starts. Samples up to 3 s apart form a burst.
Every sample in a qualifying burst must have a known zero tunnel delta
and the `untunneled_unlogged` cause. The `verdict` reports a keepalive-like
pattern when the dominant gap is 9–11 s, occurs at least three times and
accounts for more than half the gaps.

`radio_active_by_uid` is Android's separate accounting, ranked by
`radio_active_s`. Android 11 splits radio-active time in each accounting
interval across UIDs in proportion to their mobile packets. Traffic
Lantern sends for other apps is included under Lantern's UID.
`lantern_radio_active_s` and `lantern_radio_active_percent` give Lantern's
allocation, with device cellular kernel active time as the denominator
for the percentage.

To verify a verdict, read `radio_stretches.tsv`, find its UTC interval in
`events.tsv` and `appconns.tsv`, then match GoLog `time=` in `logcat.txt`
and the adjacent cellular and tunnel counters in `netdev.txt`. Use
`carriers.tsv` to identify the active protocol and server around the
burst sequence. The generated run README defines every output and gives
the full procedure.

## Comparing runs

Compare valid, repeated LTE windows on the same phone, carrier and
location. Check `carriers` and `window_app_connection_counts` for
comparable protocols and traffic. One stock build ranged from 58% to 87%
radio on across LTE runs. On the test phone, the radio tail was about
11 s. Hysteria2 servers send a QUIC keepalive about every 10 s while an
app stream is open, so periodic untunneled bursts can sustain that tail.
Samizdat idle transport closures are visible in GoLog. Use the cause shares
and raw events to see which pattern each run exhibits.

Compare `cellular_kernel_active_percent` for device-wide activity,
`attribution.by_cause` for the sample-based breakdown, and the Android
UID fields for packet-proportional accounting. Those measures answer
different questions.

## What it does not model

- **Overnight Doze on battery.** The USB-connected setup with the battery
  unplugged in software reached light idle on the test phone.
- **Other networks and foreground workloads.** These runs measure
  background traffic with the screen off on LTE. Device, carrier and
  location affect the observed radio tail.
- **Per-packet ownership.** Untunneled traffic can come from Lantern,
  another app or the system. A keepalive-like cadence is evidence
  consistent with Hysteria2 when the carrier timeline supports it.
  Android's UID allocation is based on packet counts per interval.
- **Direct energy measurement.** Checkin's per-UID mAh is Android's power
  estimate. Device radio time includes traffic beyond Lantern.
- **Exited threads.** CPU and context-switch deltas omit threads that
  disappear before the end snapshot.
- **Release build equivalence.** Full local builds use the local Flutter
  toolchain, `app.env` and debug key. Swap builds retain the base APK's
  Dart and Kotlin code and replace the Go library.
