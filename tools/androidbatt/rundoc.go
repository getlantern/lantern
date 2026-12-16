package main

// runReadme is written into each analysed run directory as README.md, so an agent
// given only the directory can analyse it.
const runReadme = `# androidbatt run

One screen-off idle window of the Lantern Android app on LTE, measured on a
physical phone. These files include device, account-tier and server details.
Keep them private. To regenerate the analysis, run ` + "`androidbatt analyze -run DIR`" + `.

## What held the radio on

1. Open ` + "`summary.txt`" + ` and check ` + "`valid`" + `, ` + "`invalid_reasons`" + ` and ` + "`logcat.gaps`" + ` in
   ` + "`result.json`" + `. Read ` + "`attribution.by_cause`" + ` for the largest shares, then
   ` + "`attribution.verdict`" + ` and ` + "`attribution.radio_active_by_uid`" + `. Android's UID
   accounting and the sample-based cause estimate answer different questions.
2. Find a long or representative stretch in ` + "`radio_stretches.tsv`" + `. Use its UTC
   ` + "`start_time`" + ` and ` + "`end_time`" + ` to find matching rows in ` + "`events.tsv`" + ` and
   ` + "`appconns.tsv`" + `. Search ` + "`golog.txt`" + ` or ` + "`logcat.txt`" + ` by the GoLog UTC ` + "`time=`" + `
   and the PIDs in ` + "`pid.start`" + ` and ` + "`pid.end`" + `. App connections link the inbound
   and outbound by PID and ` + "`id=`" + `. ` + "`carriers.tsv`" + ` shows which outbound
   carried the matched connections around that time.
3. Find the corresponding ` + "`T`" + ` blocks in ` + "`netdev.txt`" + ` using Unix time.
   Subtract adjacent cellular and ` + "`tun0`" + ` packet totals and use the later
   timestamp. Check samples immediately before the stretch too. A positive
   tunnel delta supports tunneled traffic. A known zero tunnel delta within
   a probe cycle supports probe activity. For untunneled, unlogged bursts,
   check the period histogram and whether Hysteria2 carried an open stream.
   Roughly 10 s spacing is consistent with a QUIC/Hysteria2 server keepalive.
   On the test phone the radio tail was about 11 s, so those bursts can keep
   it on. The pattern alone identifies neither the sender nor the packet type.
   ` + "`udpsockets.tsv`" + ` narrows it: a Lantern UDP socket open across the
   bursts, and its peer, names a QUIC session that may be sending them.

## Files

- ` + "`meta.json`" + ` records how the run was made, including package, UID, cellular
  interface, settle and window timing, validity, APK, phone and network
  snapshots, account tier and server card seen in the UI, PIDs, Doze state,
  and collector health. ` + "`build/`" + ` may contain ` + "`build.json`" + ` with build inputs
  and toolchain, ` + "`radiance.diff`" + ` and ` + "`lantern.diff`" + ` with local edits, the
  ` + "`go.mod`" + ` used to build, and ` + "`build.log`" + `.
- ` + "`t.start`" + ` and ` + "`t.end`" + ` are Unix seconds. The battery was unplugged in
  software and the screen turned off a few seconds before the start; new runs
  reset batterystats at ` + "`t.start`" + ` and dump it right after ` + "`t.end`" + `, older runs
  reset it before turning the screen off.
  ` + "`pid.start`" + ` and ` + "`pid.end`" + ` identify the Lantern process at each snapshot.
- ` + "`threads.start`" + ` and ` + "`threads.end`" + ` hold ` + "`tid|comm|voluntary|nonvoluntary|runtime_ns|starttime`" + `
  rows, ` + "`starttime`" + ` in clock ticks since boot. Older runs lack ` + "`starttime`" + ` and
  may contain partial rows from threads that exited mid-snapshot.
- ` + "`logcat.txt`" + ` is Android threadtime output. New runs stream it to the host.
  Older runs dumped the buffer after the window. ` + "`golog.txt`" + ` contains GoLog
  lines. If absent, analyze extracts and deduplicates them in order. Activity
  uses the start/end PIDs when known. Log health examines the full capture.
- ` + "`netdev.txt`" + ` contains roughly 2 s ` + "`/proc/net/dev`" + ` samples of the cellular
  interface, ` + "`wlan0`" + ` and ` + "`tun0`" + ` in blocks headed ` + "`T <unix.nanos>`" + `. In new
  runs each block ends with a line ` + "`U`" + ` followed by ` + "`U ROW`" + ` lines: the
  ` + "`/proc/net/udp`" + ` and ` + "`/proc/net/udp6`" + ` rows that mention Lantern's UID,
  which analyze filters to the UID column. The tables are read just before
  the block's counters; a block whose tables couldn't be read has no ` + "`U`" + `
  line.
- ` + "`udpsockets.tsv`" + ` lists Lantern's UDP sockets by ` + "`inode`" + `, with the
  first connected ` + "`remote`" + ` address seen (empty when never connected), ` + "`opened_after`" + ` (the
  last sample without it, empty when it was in the first sample that listed
  sockets), ` + "`first_seen`" + `,
  ` + "`last_seen`" + `, ` + "`closed_by`" + ` (the first sample after its last sighting, even one whose
  socket tables couldn't be read; the sample interval ending there is the
  last that can be attributed to it, so a socket in the last successful
  listing can have one though it outlived the capture; empty when it was in
  the capture's last sample) and ` + "`probe_cycle`" + `, whether it is marked probe-opened
  (see ` + "`probe_udp_socket`" + ` below). A socket that opened and closed between two samples is missing.
- ` + "`bs.txt`" + ` is ` + "`dumpsys batterystats`" + ` text. The history following ` + "`RESET:TIME`" + `
  contains relative ` + "`+mobile_radio`" + ` and ` + "`-mobile_radio`" + ` transitions. The
  since-reset statistics contain screen-on time, cellular kernel activity,
  and, where available, time by data connection type.
- ` + "`bs.checkin`" + ` is collected with ` + "`dumpsys batterystats -c`" + ` (current stats plus
  history rows). Older runs used ` + "`--checkin`" + `, which can return a saved
  session. Analyze uses the checkin statistics and skips the history rows.
- ` + "`alarm.txt`" + ` contains the alarm dump. ` + "`connectivity.txt`" + ` contains Android's
  networks, VPN and underlying network at the end. ` + "`deviceidle.txt`" + `,
  ` + "`deep.state`" + ` and ` + "`light.state`" + ` describe Doze.
- ` + "`result.json`" + ` contains the analysis schema below. ` + "`summary.txt`" + ` gives the
  human-readable totals, verdict and validity.
- ` + "`appconns.tsv`" + ` lists ` + "`time`" + `, ` + "`id`" + `, ` + "`network`" + `, ` + "`outbound_tag`" + `, ` + "`protocol`" + `,
  ` + "`server`" + `, ` + "`destination`" + ` and ` + "`closed_time`" + ` per matched app connection.
  ` + "`closed_time`" + ` is the last close of either direction, or a failed open, empty
  when the log has none. Sing-box logs a clean finish at debug, but a close
  that ends in a closed or canceled error only at trace. ` + "`carriers.tsv`" + `
  groups consecutive connections by outbound tag, with ` + "`first_time`" + `,
  ` + "`last_time`" + `, protocol, server and ` + "`tcp`" + `/` + "`udp`" + ` counts. A segment spans
  observed connections and can contain idle time.
- ` + "`events.tsv`" + ` lists timestamped probe dials, probing starts and stops,
  config fetches, user-message polls (` + "`user_message_fetch`" + `), datacap stream
  connects and updates (` + "`datacap`" + `), connections radiance opens through its
  ` + "`bypass-in`" + ` inbound (` + "`control_connection`" + `), and transport creation and
  closure. Columns include ` + "`time`" + `,
  ` + "`kind`" + `, ` + "`protocol`" + `, ` + "`outbound_tag`" + `, ` + "`destination`" + ` and ` + "`message`" + ` as available.
- ` + "`exectrace.out`" + `, from a build with ` + "`-exec-trace`" + `, is Go's execution trace
  of the app from up to 5 s after ` + "`t.start`" + ` to up to 5 s after ` + "`t.end`" + `;
  ` + "`meta.json`" + `'s ` + "`exec_trace`" + ` gives its size, whether the app confirmed
  stopping it, and any write error it reported. The tracer itself costs CPU and
  wakeups. Its sync events carry wall-clock snapshots for lining it up with
  the other files.
- ` + "`radio_stretches.tsv`" + ` mirrors the radio stretches in ` + "`result.json`" + `. Each
  cause has seconds and percentage columns, and ` + "`events_json`" + ` contains the
  events inside that stretch, including matched app connection opens.

## Result and validity

` + "`meta`" + ` embeds ` + "`meta.json`" + ` verbatim, or is null. ` + "`window`" + ` gives ` + "`start_time`" + `,
` + "`end_time`" + `, ` + "`duration_s`" + `, ` + "`package`" + `, ` + "`uid`" + `, ` + "`cell_iface`" + ` and ` + "`network`" + ` (` + "`cellular`" + ` or ` + "`wifi`" + `; ` + "`cell_iface`" + ` is the measured
interface either way). On ` + "`wifi`" + `, radio-on time is modelled from the traffic
samples, as ` + "`radio_source`" + ` says, and the LTE and ` + "`wlan0`" + ` checks are skipped. Analyze uses the
selected UID or looks up the package in checkin. Without a selected cellular
interface, it infers one from observed packet deltas. ` + "`batterystats_window_s`" + `
is elapsed time on battery since reset from checkin's ` + "`bt`" + ` row, or null.
` + "`batterystats_start_unix`" + ` is the same row's start clock in Unix seconds
with millisecond precision, or null. ` + "`netdev_largest_gap_s`" + ` is the largest
gap between consecutive netdev samples with cellular-interface counters in
` + "`[t.start, t.end]`" + `, or null if fewer than two are available.
` + "`rules`" + ` records ` + "`screen_on_limit_s`" + `, ` + "`batterystats_window_margin_s`" + `,
` + "`netdev_gap_limit_s`" + `, ` + "`non_lte_time_limit_s`" + ` and ` + "`thread_accounting`" + `.
` + "`warnings`" + ` records missing inputs or metrics, scant cellular activity, and alignment problems.

` + "`valid`" + ` requires collection validity when supplied, no analysis validity
failure and an empty ` + "`logcat.gaps`" + `. ` + "`invalid_reasons`" + ` records:

- Collection problems from ` + "`run`" + `, including an aborted run, an unreadable or
  unsuitable end network (Wi-Fi on, unavailable/noncellular default, no
  cellular interface or non-LTE radio type), changed default network or
  interface, tunnel down at the end, missing start PID or changed PID,
  early logcat termination, GoLog lines found in the phone buffer but
  missing from the stream, or sampler termination or restart.
- Analysis problems, which also apply to directories without ` + "`meta.json`" + `:
  differing ` + "`pid.start`" + ` and ` + "`pid.end`" + `, ` + "`wlan0`" + ` packet growth within the window,
  over 5 s of screen-on time since reset,
  missing ` + "`tun0`" + ` samples within the window (reported as timestamp ranges),
  no usable cellular netdev deltas in the window, or a netdev sample gap
  over 10 s between samples or at either window edge.
- No complete rows in either thread snapshot, no usable Lantern UID
  statistics or battery time (` + "`bt`" + `) in checkin, or neither a usable
  screen-on time nor a usable cellular kernel active time in the since-reset
  section of ` + "`bs.txt`" + `.
- A difference over 120 s between the checkin duration and the measured
  duration, or between the checkin start clock and ` + "`t.start`" + ` when the
  clock is available.
- More than 30 s on a reported non-LTE data connection type.
  LTE, LTE_CA and no-service labels ` + "`none`" + `, ` + "`other`" + ` and ` + "`oos`" + ` are allowed.
  The reason lists the offending types and durations. Missing connection
  type statistics leave that check unavailable.
- Logcat gaps including a missing or empty log, unavailable UTC offset,
  unusable timestamps or incomplete coverage, Lantern chatty or dropped
  markers, repeated headers for the same buffer, collector restarts or early
  termination. A buffer's first header can appear anywhere in the stream.

` + "`logcat`" + ` records ` + "`golog_lines`" + `, the observed ` + "`first_time`" + ` and ` + "`last_time`" + `,
` + "`covers_window`" + `, ` + "`lantern_chatty_markers`" + `, ` + "`lantern_dropped_markers`" + `,
` + "`mid_file_buffer_markers`" + ` (the count of repeated buffer headers), optional
` + "`logcat_stream`" + ` with ` + "`restarts`" + ` and
` + "`ended_early`" + `, and the ` + "`gaps`" + ` that feed validity. Top-level
` + "`log_level`" + ` is the radiance level the build set, empty when unknown or
left to the app. ` + "`golog_debug_lines`" + ` and ` + "`golog_trace_lines`" + ` count Lantern's
GoLog lines at DEBUG and TRACE in the window, or every process's when the run
has no PID snapshots. A warning notes when they don't match ` + "`log_level`" + `:
lines missing for the level set, or present for a lower one.

### Metrics and activity

Rates use the measured window. Unavailable numeric metrics are null.

| Fields in metrics | Definition |
|---|---|
| ` + "`lantern_mobile_bytes`" + `, ` + "`lantern_wifi_bytes`" + ` and corresponding ` + "`lantern_mobile_mb_per_hour`" + `, ` + "`lantern_wifi_mb_per_hour`" + ` | RX + TX from Lantern's checkin ` + "`nt`" + ` row, with decimal MB for rates. |
| ` + "`api_iantem_io_probe_dials`" + `, ` + "`probe_dials`" + ` and corresponding ` + "`api_iantem_io_probe_dials_per_hour`" + `, ` + "`probe_dials_per_hour`" + ` | TCP ` + "`outbound connection to`" + ` lines to the legacy API destination and, separately, those without an ` + "`id=`" + `, counted within the window. |
| ` + "`probe_cycle_count`" + `, ` + "`config_fetch_count`" + ` | Cycles with at least one dial in the window and fetch events in the window, using ` + "`[t.start, t.end)`" + `. Top-level ` + "`probe_cycle_count`" + ` repeats the metric. |
| ` + "`context_switches`" + `, ` + "`voluntary_context_switches`" + `, ` + "`context_switches_per_s`" + `, ` + "`voluntary_context_switches_per_s`" + `, ` + "`cpu_runtime_ns`" + `, ` + "`cpu_s_per_hour`" + ` | Thread snapshot deltas. New and reused TIDs count from zero. Matching ` + "`starttime`" + ` values identify the same thread even after a rename. If either row lacks ` + "`starttime`" + `, a changed name or decreased counter indicates reuse. Partial rows cannot supply a delta, and threads that exit before the end snapshot are omitted. |
| ` + "`batterystats_cpu_user_s`" + `, ` + "`batterystats_cpu_system_s`" + `, ` + "`batterystats_cpu_s_per_hour`" + ` | Lantern's checkin ` + "`cpu`" + ` user and system times and their combined hourly rate. |
| ` + "`cellular_kernel_active_s`" + `, ` + "`cellular_kernel_active_percent`" + ` | Device-wide cellular kernel activity from ` + "`bs.txt`" + `. The percent comes from Android when present, otherwise from active seconds over the window. |
| ` + "`longest_radio_on_s`" + `, ` + "`longest_cellular_silence_s`" + ` | Longest history stretch and longest gap between adjacent active cellular samples in the window. Silence is unavailable with fewer than two active samples. |
| ` + "`estimated_drain_mah`" + `, ` + "`estimated_drain_mah_per_hour`" + ` | Lantern's estimated charge use from the checkin ` + "`pwi`" + ` UID row and its hourly rate. |
| ` + "`user_message_fetch_count`" + `, ` + "`datacap_event_count`" + `, ` + "`control_connection_count`" + ` | Those events in the window. Datacap events and polls that find no message need debug logging. |
| ` + "`probe_udp_socket_count`" + `, ` + "`probe_udp_socket_open_s`" + `, ` + "`longest_probe_udp_socket_s`" + `, ` + "`other_udp_socket_count`" + `, ` + "`other_udp_socket_open_s`" + ` | Lantern's UDP sockets that existed in the window, split by ` + "`probe_cycle`" + `. Spans run from first to last sighting, clipped to the window; open seconds are the time covered by at least one, the longest the longest probe-opened span. Null when no sample in the window listed sockets, with a warning when samples outside it did; zero when the lists hold none of Lantern's. |
| ` + "`app_connection_open_s`" + ` | Per protocol, window seconds with at least one app connection open. A connection with no logged close counts as open until ` + "`t.end`" + `. Null when ` + "`golog_trace_lines`" + ` is 0. |
| ` + "`app_connection_counts`" + `, ` + "`window_app_connection_counts`" + ` | Counts by TCP/UDP and protocol. The first starts at ` + "`t.start`" + ` and includes the rest of the capture, as shown in the summary. The second ends before ` + "`t.end`" + `. |

` + "`top_threads`" + ` lists up to six threads ranked by ` + "`context_switches_per_s`" + `,
with ` + "`tid`" + `, ` + "`name`" + `, ` + "`voluntary_context_switches`" + `,
` + "`nonvoluntary_context_switches`" + ` and ` + "`cpu_runtime_ns`" + `. ` + "`app_connections`" + `,
` + "`carriers`" + ` and ` + "`udp_sockets`" + ` contain the full data represented by their
TSVs; ` + "`udp_sockets`" + ` is null when ` + "`netdev.txt`" + ` has no socket lists and empty when they hold none of Lantern's. ` + "`probing`" + `
lists starts and stops with their messages. ` + "`config_fetches`" + ` lists all fetch
times. ` + "`probe_cycles`" + ` lists each cycle's padded ` + "`start`" + ` and ` + "`end`" + ` and ` + "`dials`" + `.
Dials at most 30 s apart form a cycle. Coverage starts 3 s before the first
dial and ends 15 s after the last. The 15 s probe tail is an analysis
assumption. These lists include events outside the measurement window.

### Radio attribution

` + "`attribution.rules`" + ` records ` + "`sample_classification`" + `,
` + "`stretch_start_classification`" + `, ` + "`probe_cycle_coverage`" + `,
` + "`per_second_attribution`" + `, ` + "`period_estimation`" + ` and ` + "`android_uid_accounting`" + `.
Timing parameters include
` + "`start_sample_tolerance_s`" + `, ` + "`radio_tail_s`" + `, ` + "`probe_cycle_gap_s`" + `,
` + "`probe_cycle_tail_s`" + `, ` + "`event_tolerance_s`" + `, ` + "`burst_join_gap_s`" + ` and
` + "`min_period_occurrences`" + `.
` + "`phone_utc_offset_s`" + ` comes from the difference between GoLog threadtime and
its UTC timestamp. ` + "`history_reset_time`" + ` is the reset origin converted to UTC.
` + "`stretches`" + ` is empty when UTC alignment is unavailable. Aligned stretches
are clipped to ` + "`[t.start, t.end]`" + `. Each contains the clipped history offsets
(` + "`start_offset_s`" + `, ` + "`end_offset_s`" + `), UTC ` + "`start_time`" + ` and ` + "`end_time`" + `, ` + "`duration_s`" + `, and ` + "`open_at_history_end`" + `
when the history ends while the radio is still active. Each stretch records
` + "`cellular_packets`" + `, ` + "`cellular_bytes`" + `, ` + "`tun0_packets`" + `, ` + "`events`" + ` and active sample
counts. A sample with positive cellular packet delta is ` + "`tunneled`" + ` with a
positive tunnel delta, ` + "`untunneled`" + ` with a known zero tunnel delta, and
` + "`unknown`" + ` when the tunnel delta is unavailable. The corresponding
` + "`untunneled_active_samples`" + `, ` + "`tunneled_active_samples`" + ` and
` + "`unknown_active_samples`" + ` are also summed across stretches.

` + "`started_by`" + ` uses the first active sample within 3 s of the original
history start and no later than the clipped end, or is unknown if no such
sample exists. The clipped durations are summed into ` + "`untunneled_started_radio_on_s`" + `,
` + "`tunneled_started_radio_on_s`" + ` and ` + "`unknown_started_radio_on_s`" + `.
` + "`attribution.radio_on_s`" + ` totals the clipped stretches.

` + "`by_cause`" + ` reports ` + "`radio_on_s`" + ` and ` + "`radio_on_percent`" + ` for each cause,
per stretch and overall. For each one-second bin from a stretch's clipped start,
use the latest active cellular sample at or before the bin start, within
the 11.5 s analysis tail. Count the remaining fraction for a partial final
bin. Use ` + "`unexplained`" + ` when an eligible sample or its tunnel
delta is unavailable. Otherwise apply this priority:

1. ` + "`tunneled`" + ` for a positive tunnel delta.
2. ` + "`probe_cycle`" + ` for a sample within a probe cycle's padded coverage.
3. ` + "`config_fetch`" + `, ` + "`user_message_fetch`" + `, ` + "`datacap`" + `, ` + "`control_connection`" + `,
   ` + "`transport`" + `, then ` + "`app_connection`" + `, if the respective event occurred at
   or up to 3 s before the sample. A user-message poll is logged when it
   completes, so it also matches samples up to 3 s before it.
4. ` + "`probe_udp_socket`" + ` when one of Lantern's UDP sockets marked probe-opened
   existed at some point in the sample's interval. A socket is marked when
   the interval in which it opened, from ` + "`opened_after`" + ` to ` + "`first_seen`" + `, lies
   within a probe cycle, or overlaps one and spans at most 5 s, so it may
   have opened just after the cycle. An open socket
   bounds its traffic rather than proving it sent the sample's packets, and a
   probe's session that auto-select later uses for app traffic stays in this
   cause for as long as it lives; a socket far outliving the others from its
   cycle in ` + "`udpsockets.tsv`" + ` suggests that. On
   the test phone a probe through Hysteria2 left its QUIC session open, with
   a 10 s keepalive, until the server closed it as idle; the server's idle
   timeout is configuration, which is why the socket's life is measured
   rather than assumed. Other sockets claim no time, since one long-lived socket would claim every untunneled sample.
5. ` + "`untunneled_unlogged`" + ` when the other causes did not match. This may
   include traffic from Lantern, other apps or the system.

Period estimation joins active samples up to 3 s apart within the window.
A burst qualifies only if every sample is ` + "`untunneled_unlogged`" + `.
` + "`untunneled_unlogged_bursts`" + ` counts qualifying bursts and
` + "`untunneled_unlogged_inter_burst_gaps`" + ` counts the gaps between their starts.
` + "`untunneled_unlogged_inter_burst_periods`" + ` is the rounded-second histogram
with ` + "`period_s`" + ` and ` + "`occurrences`" + `. ` + "`dominant_untunneled_unlogged_period`" + `
needs at least three occurrences. ` + "`verdict`" + ` ranks radio-on cause shares
and calls a dominant 9–11 s pattern keepalive-like if it accounts for more
than half of those gaps.

` + "`radio_active_by_uid`" + ` lists up to eight UIDs by Android's recorded
` + "`radio_active_s`" + `, with ` + "`uid`" + `, up to three names in ` + "`packages`" + `, Android's
allocation ` + "`count`" + `, and ` + "`radio_active_percent`" + ` of cellular kernel active time
when available. ` + "`lantern_radio_active_s`" + ` and ` + "`lantern_radio_active_percent`" + `
give Lantern's values even when it falls outside the ranking. Android 11
splits radio-active time in each accounting interval in proportion to the
mobile packets per UID. Lantern's allocation includes tunneled packets
Lantern sends for other apps.

## Comparing runs

Use valid runs, compare repeated windows on the same phone, carrier and
location, and check ` + "`carriers`" + ` and ` + "`window_app_connection_counts`" + ` for
comparable traffic. One stock build ranged from 58% to 87% radio on across
LTE runs. Compare device-wide radio time, the per-cause breakdown and
Android's separate UID figures. Sample-based attribution cannot identify
the sender of untunneled packets individually.
`
