package main

import (
	"fmt"
	"io"
	"math"
	"os"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Stage names; buildStages and runStages set their order.
const (
	stagePrepare     = "preparing lantern"
	stageGoLibrary   = "Go library (gomobile)"
	stageFlutterDeps = "Flutter deps and codegen"
	stageFlutterAPK  = "Flutter APK"
	stageSwap        = "swapping into the base APK"
	stagePhone       = "preparing the phone"
	stageConnect     = "connecting Lantern"
	stageSettle      = "settling window"
	stageWindow      = "measurement window"
	stageCollect     = "collecting and analysing"
)

// spinnerFrame is how long each spinner character shows; the display
// redraws at this rate.
const spinnerFrame = 250 * time.Millisecond

// pseudoShare is how much of the Total bar the stages before the first timed
// one fill, since their length is unknown.
const pseudoShare = 0.1

type stage struct {
	name string
	// length is set for a timed stage, which shows elapsed time and a bar.
	length         time.Duration
	started, ended time.Time
}

func buildStages(swap bool) []stage {
	if swap {
		return []stage{{name: stagePrepare}, {name: stageGoLibrary}, {name: stageSwap}}
	}
	return []stage{{name: stagePrepare}, {name: stageGoLibrary}, {name: stageFlutterDeps}, {name: stageFlutterAPK}}
}

func runStages(settle, window time.Duration) []stage {
	return []stage{{name: stagePhone}, {name: stageConnect}, {name: stageSettle, length: settle}, {name: stageWindow, length: window}, {name: stageCollect}}
}

// progress shows the stages of a command. On a terminal it redraws them in
// place, pacman style, with a Total bar below and messages printed above;
// elsewhere it prints one line per stage. Its methods are safe for concurrent
// use.
type progress struct {
	mu     sync.Mutex
	out    io.Writer
	tty    bool
	style  bool
	size   func() (cols, rows int)
	now    func() time.Time
	start  time.Time
	stages []stage
	cur    int
	// drawn is the number of lines of the block on screen.
	drawn int
	// shown is the Total fraction last drawn; it never decreases.
	shown float64
	done  bool
	stop  chan struct{}
	ended chan struct{}
}

// newProgress shows stages on f until finish is called.
func newProgress(f *os.File, stages []stage) *progress {
	tty := isTerminal(f)
	p := newProgressTo(f, stages, tty, time.Now)
	p.style = tty && os.Getenv("NO_COLOR") == ""
	p.size = func() (int, int) { return terminalSize(f) }
	if tty {
		p.stop, p.ended = make(chan struct{}), make(chan struct{})
		go p.tick()
		p.mu.Lock()
		p.draw()
		p.mu.Unlock()
	}
	return p
}

func newProgressTo(w io.Writer, stages []stage, tty bool, now func() time.Time) *progress {
	return &progress{out: w, tty: tty, size: func() (int, int) { return 0, 0 }, now: now, start: now(), stages: stages, cur: -1}
}

func isTerminal(f *os.File) bool {
	fi, err := f.Stat()
	return err == nil && fi.Mode()&os.ModeCharDevice != 0 && os.Getenv("TERM") != "dumb"
}

func (p *progress) tick() {
	defer close(p.ended)
	t := time.NewTicker(spinnerFrame)
	defer t.Stop()
	for {
		select {
		case <-p.stop:
			return
		case <-t.C:
			p.mu.Lock()
			if !p.done {
				p.draw()
			}
			p.mu.Unlock()
		}
	}
}

// begin ends the current stage and starts the named one. A name the command
// has no stage for is ignored.
func (p *progress) begin(name string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	i := p.index(name)
	if i < 0 || p.done {
		return
	}
	now := p.now()
	if p.cur >= 0 {
		p.stages[p.cur].ended = now
	}
	p.cur = i
	p.stages[i].started = now
	if p.tty {
		p.draw()
		return
	}
	line := p.label(i)
	if l := p.stages[i].length; l > 0 {
		line += " (" + clock(l) + ")"
	}
	fmt.Fprintln(p.out, line)
}

func (p *progress) index(name string) int {
	for i, s := range p.stages {
		if s.name == name {
			return i
		}
	}
	return -1
}

// printf prints a message, above the stages on a terminal.
func (p *progress) printf(format string, args ...any) {
	p.mu.Lock()
	defer p.mu.Unlock()
	msg := strings.TrimSuffix(fmt.Sprintf(format, args...), "\n")
	if !p.tty || p.done {
		fmt.Fprintln(p.out, msg)
		return
	}
	p.erase()
	fmt.Fprintln(p.out, msg)
	p.draw()
}

// finish leaves the stages on screen as they stand. If ok it ends the
// current stage and fills the Total bar; otherwise the stage that failed
// stays unfinished, so Total still counts what was left of it as remaining.
// Later calls do nothing.
func (p *progress) finish(ok bool) {
	p.mu.Lock()
	if p.done {
		p.mu.Unlock()
		return
	}
	if ok {
		if p.cur >= 0 {
			p.stages[p.cur].ended = p.now()
		}
		p.shown = 1
	}
	p.done = true
	if p.tty {
		p.draw()
	}
	p.mu.Unlock()
	if p.stop != nil {
		close(p.stop)
		<-p.ended
	}
}

func (p *progress) erase() {
	if p.drawn > 0 {
		fmt.Fprintf(p.out, "\x1b[%dA\r\x1b[J", p.drawn)
		p.drawn = 0
	}
}

func (p *progress) draw() {
	lines := p.lines(p.now())
	var b strings.Builder
	if p.drawn > 0 {
		fmt.Fprintf(&b, "\x1b[%dA\r", p.drawn)
	}
	for _, l := range lines {
		b.WriteString("\x1b[2K")
		b.WriteString(l)
		b.WriteByte('\n')
	}
	io.WriteString(p.out, b.String())
	p.drawn = len(lines)
}

func (p *progress) label(i int) string {
	return fmt.Sprintf("(%d/%d) %s", i+1, len(p.stages), p.stages[i].name)
}

// lines renders the block: a line per stage and the Total line, each
// shorter than the terminal so none wraps, and on a terminal of two or more
// rows too short for all of them only the last ones, so the block doesn't
// scroll.
func (p *progress) lines(now time.Time) []string {
	width, height := p.size()
	if width <= 0 {
		width = 80
	}
	type row struct {
		label, times string
		// frac is the bar's fill; rows without times have no bar.
		frac float64
		// status follows an untimed stage's label.
		status string
	}
	rows := make([]row, 0, len(p.stages)+1)
	for i, s := range p.stages {
		r := row{label: p.label(i)}
		switch {
		case s.length > 0:
		case !s.ended.IsZero():
			r.status = "done"
		case i == p.cur && p.done:
			r.status = "failed"
		case i == p.cur:
			r.status = string(`|/-\`[int(now.Sub(p.start)/spinnerFrame)%4])
		}
		if s.length > 0 {
			elapsed := time.Duration(0)
			if !s.started.IsZero() {
				end := now
				if !s.ended.IsZero() {
					end = s.ended
				}
				elapsed = min(end.Sub(s.started), s.length)
			}
			r.times = "–"
			if !s.started.IsZero() {
				r.times = clock(elapsed)
			}
			r.times += " / " + clock(s.length)
			r.frac = float64(elapsed) / float64(s.length)
		}
		rows = append(rows, r)
	}
	frac, total := p.total(now)
	rows = append(rows, row{label: " Total", times: clock(now.Sub(p.start)) + " / " + total, frac: frac})

	// A fixed minimum keeps the bars from changing width as times grow,
	// for runs under ten hours ("1:13:25 / ~1:13:25").
	labelW, timesW := 0, 18
	for _, r := range rows {
		labelW = max(labelW, utf8.RuneCountInString(r.label))
		timesW = max(timesW, utf8.RuneCountInString(r.times))
	}
	// label, two spaces, times, " [", bar, "] ", "100%"
	barW := width - 1 - labelW - 2 - timesW - 2 - 2 - 4
	out := make([]string, len(rows))
	for i, r := range rows {
		line := r.label
		if r.status != "" {
			line = truncate(pad(r.label, labelW), width-1-2-len(r.status)) + "  " + r.status
		}
		if r.times != "" {
			// Narrowing drops the bar, then cuts the label, then leaves
			// only the times and percentage.
			right := "  " + padLeft(r.times, timesW)
			if barW >= 10 {
				right += " " + bar(r.frac, barW)
			}
			pct := int(math.Floor(r.frac * 100))
			right += fmt.Sprintf(" %3d%%", pct)
			line = truncate(pad(r.label, labelW), width-1-utf8.RuneCountInString(right)) + right
			if utf8.RuneCountInString(right) > width-1 {
				line = fmt.Sprintf("%s %d%%", r.times, pct)
			}
		}
		line = truncate(line, width-1)
		if p.style && i < len(p.stages) {
			switch {
			case i == p.cur && !p.done:
				line = "\x1b[1m" + line + "\x1b[0m"
			case p.stages[i].started.IsZero():
				line = "\x1b[2m" + line + "\x1b[0m"
			}
		}
		out[i] = line
	}
	// The cursor sits on the row below the block.
	if height > 1 && len(out) > height-1 {
		out = out[len(out)-(height-1):]
	}
	return out
}

// total returns the Total bar's fraction and its total time. Until the
// first timed stage starts, the total time is unknown and the bar creeps
// through pseudoShare as stages pass; then the total is the elapsed time
// plus what is left of the timed stages.
func (p *progress) total(now time.Time) (float64, string) {
	first := -1
	var remaining time.Duration
	for i, s := range p.stages {
		if s.length == 0 {
			continue
		}
		if first < 0 {
			first = i
		}
		switch {
		case s.started.IsZero():
			remaining += s.length
		case s.ended.IsZero():
			remaining += max(s.length-now.Sub(s.started), 0)
		}
	}
	label := "--:--"
	var frac float64
	if first >= 0 && !p.stages[first].started.IsZero() {
		elapsed := now.Sub(p.start)
		total := elapsed + remaining
		label = "~" + clock(total)
		frac = min(float64(elapsed)/float64(total), 0.99)
	} else {
		before, share := len(p.stages), 1.0
		if first >= 0 {
			before, share = first, pseudoShare
		}
		var passed float64
		for i := range before {
			s := p.stages[i]
			switch {
			case !s.ended.IsZero():
				passed++
			case !s.started.IsZero():
				// Creep towards the end of the stage without reaching it.
				passed += 0.9 * (1 - math.Exp(-now.Sub(s.started).Seconds()/60))
			}
		}
		if before > 0 {
			frac = min(share*passed/float64(before), 0.99)
		}
	}
	p.shown = max(p.shown, frac)
	return p.shown, label
}

func bar(f float64, w int) string {
	n := int(math.Round(min(max(f, 0), 1) * float64(w)))
	return "[" + strings.Repeat("#", n) + strings.Repeat("-", w-n) + "]"
}

// clock formats d as m:ss, or h:mm:ss from an hour.
func clock(d time.Duration) string {
	s := int(d.Round(time.Second).Seconds())
	if s >= 3600 {
		return fmt.Sprintf("%d:%02d:%02d", s/3600, s/60%60, s%60)
	}
	return fmt.Sprintf("%d:%02d", s/60, s%60)
}

func pad(s string, w int) string {
	return s + strings.Repeat(" ", max(w-utf8.RuneCountInString(s), 0))
}

func padLeft(s string, w int) string {
	return strings.Repeat(" ", max(w-utf8.RuneCountInString(s), 0)) + s
}

func truncate(s string, w int) string {
	if utf8.RuneCountInString(s) <= w {
		return s
	}
	return string([]rune(s)[:max(w, 0)])
}
