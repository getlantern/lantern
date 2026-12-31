package main

import (
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

type fakeClock struct{ t time.Time }

func (c *fakeClock) now() time.Time { return c.t }

func (c *fakeClock) add(d time.Duration) { c.t = c.t.Add(d) }

func newTestProgress(stages []stage, tty bool, width int) (*progress, *fakeClock, *strings.Builder) {
	clock := &fakeClock{t: time.Date(2026, 12, 9, 12, 0, 0, 0, time.UTC)}
	var out strings.Builder
	p := newProgressTo(&out, stages, tty, clock.now)
	p.size = func() (int, int) { return width, 0 }
	return p, clock, &out
}

func measureStages() []stage {
	return append(buildStages(false), runStages(3*time.Minute, time.Hour)...)
}

// line returns the rendered line that starts with prefix.
func line(t *testing.T, lines []string, prefix string) string {
	t.Helper()
	for _, l := range lines {
		if strings.HasPrefix(l, prefix) {
			return strings.Join(strings.Fields(l), " ")
		}
	}
	t.Fatalf("no line starts with %q in:\n%s", prefix, strings.Join(lines, "\n"))
	return ""
}

func TestProgressBeforeTimedStages(t *testing.T) {
	p, clock, _ := newTestProgress(measureStages(), true, 100)
	p.begin(stagePrepare)
	clock.add(30 * time.Second)
	p.begin(stageGoLibrary)
	clock.add(4*time.Minute + 5*time.Second)
	lines := p.lines(clock.now())
	if got := line(t, lines, "(1/9)"); got != "(1/9) preparing lantern done" {
		t.Errorf("finished stage shows %q", got)
	}
	if got := line(t, lines, "(2/9)"); got != "(2/9) Go library (gomobile) |" {
		t.Errorf("current stage shows %q", got)
	}
	if got := line(t, lines, "(3/9)"); got != "(3/9) Flutter deps and codegen" {
		t.Errorf("pending stage shows %q", got)
	}
	if got := line(t, lines, "(7/9)"); !strings.HasPrefix(got, "(7/9) settling window – / 3:00 [") || !strings.HasSuffix(got, "] 0%") {
		t.Errorf("pending settle shows %q", got)
	}
	total := line(t, lines, " Total")
	if !strings.HasPrefix(total, "Total 4:35 / --:-- [") {
		t.Errorf("total before settling shows %q", total)
	}
	if p.shown <= 0 || p.shown > pseudoShare {
		t.Errorf("pseudo progress %v outside (0, %v]", p.shown, pseudoShare)
	}
}

func TestProgressTimedStages(t *testing.T) {
	p, clock, _ := newTestProgress(measureStages(), true, 100)
	p.begin(stagePrepare)
	clock.add(10 * time.Minute)
	p.begin(stageSettle)
	clock.add(90 * time.Second)
	lines := p.lines(clock.now())
	if got := line(t, lines, "(7/9)"); !strings.HasPrefix(got, "(7/9) settling window 1:30 / 3:00 [") || !strings.HasSuffix(got, "] 50%") {
		t.Errorf("settle shows %q", got)
	}
	// 11:30 elapsed, 1:30 of settling and the 60 min window to go.
	if got := line(t, lines, " Total"); !strings.HasPrefix(got, "Total 11:30 / ~1:13:00 [") || !strings.HasSuffix(got, "] 15%") {
		t.Errorf("total shows %q", got)
	}
	p.begin(stageWindow)
	clock.add(2 * time.Hour)
	lines = p.lines(clock.now())
	if got := line(t, lines, "(8/9)"); !strings.Contains(got, "1:00:00 / 1:00:00") || !strings.HasSuffix(got, "] 100%") {
		t.Errorf("an overrun window shows %q", got)
	}
	if got := line(t, lines, " Total"); !strings.HasSuffix(got, "] 99%") {
		t.Errorf("total before finishing shows %q", got)
	}
	p.finish(true)
	if got := line(t, p.lines(clock.now()), " Total"); !strings.HasSuffix(got, "] 100%") {
		t.Errorf("total after finishing shows %q", got)
	}
}

func TestProgressTotalNeverDecreases(t *testing.T) {
	p, clock, _ := newTestProgress(measureStages(), true, 100)
	p.begin(stagePrepare)
	for _, s := range []string{stageGoLibrary, stageFlutterDeps, stageFlutterAPK, stagePhone, stageConnect} {
		clock.add(time.Second)
		p.begin(s)
	}
	clock.add(time.Minute)
	before, _ := p.total(clock.now())
	// Settling starts early in a short build, where elapsed/total is below
	// the pseudo progress so far.
	p.begin(stageSettle)
	after, _ := p.total(clock.now())
	if after < before {
		t.Errorf("total went from %v to %v", before, after)
	}
}

func TestProgressBuildOnlyFillsTotal(t *testing.T) {
	p, clock, _ := newTestProgress(buildStages(true), true, 100)
	p.begin(stagePrepare)
	p.begin(stageGoLibrary)
	p.begin(stageSwap)
	clock.add(10 * time.Minute)
	frac, label := p.total(clock.now())
	if label != "--:--" || frac < 0.9 {
		t.Errorf("build-only total is %v, %s", frac, label)
	}
}

func TestProgressLinesFit(t *testing.T) {
	for _, width := range []int{20, 40, 80, 200} {
		p, clock, _ := newTestProgress(measureStages(), true, width)
		p.begin(stageSettle)
		clock.add(time.Minute)
		for _, l := range p.lines(clock.now()) {
			if n := utf8.RuneCountInString(l); n >= width {
				t.Errorf("width %d: %d-column line %q", width, n, l)
			}
		}
	}
}

func TestProgressPlainOutput(t *testing.T) {
	p, _, out := newTestProgress(measureStages(), false, 0)
	p.begin(stagePrepare)
	p.printf("note %d", 1)
	p.begin(stageSettle)
	p.begin("not a stage")
	p.finish(true)
	want := "(1/9) preparing lantern\nnote 1\n(7/9) settling window (3:00)\n"
	if out.String() != want {
		t.Errorf("got %q, want %q", out.String(), want)
	}
}

func TestProgressMessageAboveBlock(t *testing.T) {
	p, _, out := newTestProgress(measureStages(), true, 100)
	p.begin(stagePrepare)
	out.Reset()
	p.printf("connected")
	// Erase the 10-line block, print the message, redraw the block.
	if !regexp.MustCompile(`^\x1b\[10A\r\x1b\[Jconnected\n(\x1b\[2K[^\n]*\n){10}$`).MatchString(out.String()) {
		t.Errorf("printf wrote %q", out.String())
	}
}

func TestProgressNarrowKeepsTimes(t *testing.T) {
	for _, width := range []int{20, 40, 60} {
		p, clock, _ := newTestProgress(measureStages(), true, width)
		p.begin(stageSettle)
		clock.add(3 * time.Minute)
		p.begin(stageWindow)
		clock.add(6 * time.Minute)
		// The window and Total lines are the last but one and last.
		lines := p.lines(clock.now())
		window := strings.Join(strings.Fields(lines[len(lines)-3]), " ")
		total := strings.Join(strings.Fields(lines[len(lines)-1]), " ")
		if !strings.HasSuffix(window, "6:00 / 1:00:00 10%") {
			t.Errorf("width %d: window shows %q", width, window)
		}
		if !strings.HasSuffix(total, "9:00 / ~1:03:00 14%") {
			t.Errorf("width %d: total shows %q", width, total)
		}
	}
}

func TestProgressShortTerminal(t *testing.T) {
	p, _, _ := newTestProgress(measureStages(), true, 100)
	p.size = func() (int, int) { return 100, 6 }
	lines := p.lines(p.now())
	if len(lines) != 5 || !strings.HasPrefix(lines[4], " Total") || !strings.HasPrefix(lines[0], "(6/9)") {
		t.Errorf("6-row terminal gets:\n%s", strings.Join(lines, "\n"))
	}
}

func TestProgressFailureKeepsTotal(t *testing.T) {
	p, clock, _ := newTestProgress(measureStages(), true, 100)
	p.begin(stageSettle)
	clock.add(3 * time.Minute)
	p.begin(stageWindow)
	clock.add(2 * time.Minute)
	p.finish(false)
	if got := line(t, p.lines(clock.now()), " Total"); !strings.HasSuffix(got, "] 7%") {
		t.Errorf("total after a failure early in the window shows %q", got)
	}
}

func TestProgressSpinner(t *testing.T) {
	p, clock, out := newTestProgress(measureStages(), true, 100)
	p.begin(stagePrepare)
	var frames []string
	for range 5 {
		got := line(t, p.lines(clock.now()), "(1/9)")
		frames = append(frames, got[len(got)-1:])
		clock.add(spinnerFrame)
	}
	if got := strings.Join(frames, ""); got != `|/-\|` {
		t.Errorf("spinner frames %q", got)
	}
	out.Reset()
	p.finish(false)
	if !regexp.MustCompile(`\(1/9\) preparing lantern +failed\n`).MatchString(out.String()) {
		t.Errorf("finish drew %q", out.String())
	}
}

func TestProgressFinishDropsBold(t *testing.T) {
	p, _, out := newTestProgress(measureStages(), true, 100)
	p.style = true
	p.begin(stagePrepare)
	if !strings.Contains(out.String(), "\x1b[1m(1/9)") {
		t.Fatalf("current stage not bold: %q", out.String())
	}
	out.Reset()
	p.finish(false)
	if strings.Contains(out.String(), "\x1b[1m") {
		t.Errorf("final frame still bold: %q", out.String())
	}
}
