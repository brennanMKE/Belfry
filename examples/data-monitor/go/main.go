// Command belfrytop is a btop-style view of a Belfry host, drawn from `belfry data` output.
//
// It runs `belfry data host` and `belfry data processes` (add -host NAME for a paired host), or
// reads their NDJSON lines from a pipe (`-`) or a recorded file (-demo FILE). Standard library
// only, raw ANSI escapes. Press q or Ctrl-C to quit.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// Line is one line of `belfry data`: the service's payload in Data, the rest describing it.
type Line struct {
	Kind    string          `json:"kind"`
	Service string          `json:"service"`
	Topic   string          `json:"topic"`
	Version int             `json:"version"`
	Host    string          `json:"host"`
	Seq     uint64          `json:"seq"`
	Epoch   string          `json:"epoch"`
	Reason  string          `json:"reason"`
	Data    json.RawMessage `json:"data"`
}

// HostSnapshot is the part of a host/1 snapshot this view draws; other fields are ignored.
type HostSnapshot struct {
	CPU struct {
		CoreCount        int       `json:"coreCount"`
		AggregatePercent *float64  `json:"aggregatePercent"`
		PerCorePercent   []float64 `json:"perCorePercent"`
	} `json:"cpu"`
	Memory struct {
		TotalBytes uint64 `json:"totalBytes"`
		UsedBytes  uint64 `json:"usedBytes"`
	} `json:"memory"`
	Swap *struct {
		TotalBytes uint64 `json:"totalBytes"`
		UsedBytes  uint64 `json:"usedBytes"`
	} `json:"swap"`
	Pressure string `json:"pressure"`
	Load     *struct {
		One     float64 `json:"one"`
		Five    float64 `json:"five"`
		Fifteen float64 `json:"fifteen"`
	} `json:"load"`
	UptimeSeconds *int64 `json:"uptimeSeconds"`
}

// ProcessList is a processes/1 list snapshot.
type ProcessList struct {
	Processes []struct {
		PID         int32    `json:"pid"`
		Name        string   `json:"name"`
		CPUPercent  *float64 `json:"cpuPercent"`
		MemoryBytes *uint64  `json:"memoryBytes"`
	} `json:"processes"`
	TotalCount int `json:"totalCount"`
}

// State holds the newest snapshot of each service.
type State struct {
	Host      *HostSnapshot
	Processes *ProcessList
	HostName  string
	History   []float64
	Status    string
}

// Apply reads one line; it reports whether the view changed. Lines of another version or kind
// are skipped (must-ignore), as are fields this view doesn't know.
func (s *State) Apply(text string) bool {
	var line Line
	if err := json.Unmarshal([]byte(text), &line); err != nil {
		return false
	}
	if line.Kind == "ended" {
		s.Status = fmt.Sprintf("%s ended: %s", line.Service, line.Reason)
		return true
	}
	if line.Kind != "snapshot" || line.Version != 1 {
		return false
	}
	if line.Host != "" {
		s.HostName = line.Host
	}
	switch {
	case line.Service == "host" && line.Topic == "metrics":
		var host HostSnapshot
		if json.Unmarshal(line.Data, &host) != nil {
			return false
		}
		s.Host = &host
		if host.CPU.AggregatePercent != nil {
			s.History = append(s.History, *host.CPU.AggregatePercent)
			if len(s.History) > 240 {
				s.History = s.History[len(s.History)-240:]
			}
		}
		s.Status = ""
		return true
	case line.Service == "processes" && line.Topic == "list":
		var list ProcessList
		if json.Unmarshal(line.Data, &list) != nil {
			return false
		}
		s.Processes = &list
		return true
	}
	return false
}

// A segment is text in one style; a row is segments; the screen is rows.
type segment struct {
	text  string
	style string
}

type row []segment

var colors = map[string]string{
	"low": "\x1b[32m", "mid": "\x1b[33m", "high": "\x1b[31m", "title": "\x1b[36m",
	"head": "\x1b[1;35m", "label": "\x1b[34m", "dim": "\x1b[2m", "plain": "",
}

func level(percent *float64) string {
	switch {
	case percent == nil:
		return "dim"
	case *percent >= 80:
		return "high"
	case *percent >= 50:
		return "mid"
	}
	return "low"
}

func bar(percent *float64, width int) string {
	if width <= 0 {
		return ""
	}
	if percent == nil {
		return strings.Repeat("░", width)
	}
	p := *percent
	if p < 0 {
		p = 0
	} else if p > 100 {
		p = 100
	}
	filled := int(p/100*float64(width) + 0.5)
	return strings.Repeat("█", filled) + strings.Repeat("░", width-filled)
}

func spark(values []float64, width int) string {
	levels := []rune(" ▁▂▃▄▅▆▇█")
	if width <= 0 {
		return ""
	}
	if len(values) > width {
		values = values[len(values)-width:]
	}
	var b strings.Builder
	b.WriteString(strings.Repeat(" ", width-len(values)))
	for _, v := range values {
		i := int(v/100*float64(len(levels)-1) + 0.5)
		if i >= len(levels) {
			i = len(levels) - 1
		}
		if i < 0 {
			i = 0
		}
		b.WriteRune(levels[i])
	}
	return b.String()
}

func humanBytes(value uint64) string {
	units := []string{"B", "KiB", "MiB", "GiB", "TiB"}
	size := float64(value)
	for i, unit := range units {
		if size < 1024 || i == len(units)-1 {
			if i == 0 {
				return fmt.Sprintf("%d B", value)
			}
			return fmt.Sprintf("%.1f %s", size, unit)
		}
		size /= 1024
	}
	return "-"
}

func humanUptime(seconds *int64) string {
	if seconds == nil {
		return "-"
	}
	days, rest := *seconds/86400, *seconds%86400
	hours, minutes := rest/3600, rest%3600/60
	if days > 0 {
		return fmt.Sprintf("%dd %dh %dm", days, hours, minutes)
	}
	return fmt.Sprintf("%dh %dm", hours, minutes)
}

func width(text string) int { return len([]rune(text)) }

func pad(text string, n int) string {
	if w := width(text); w < n {
		return text + strings.Repeat(" ", n-w)
	}
	return string([]rune(text)[:n])
}

// Render lays the screen out for a terminal of cols by lines.
func Render(s *State, cols, lines int, now time.Time) []row {
	if cols < 20 {
		cols = 20
	}
	var rows []row
	add := func(segments ...segment) { rows = append(rows, row(segments)) }
	rule := func(title, right string) {
		left := "─ " + title + " "
		if right != "" {
			right = " " + right + " "
		}
		fill := cols - width(left) - width(right)
		if fill < 0 {
			fill = 0
		}
		add(segment{left + strings.Repeat("─", fill) + right, "title"})
	}

	host := s.Host
	if host == nil {
		host = &HostSnapshot{}
	}
	head := " belfry top  " + orDefault(s.HostName, "?")
	load := "- - -"
	if host.Load != nil {
		load = fmt.Sprintf("%.2f %.2f %.2f", host.Load.One, host.Load.Five, host.Load.Fifteen)
	}
	info := fmt.Sprintf("up %s  load %s  %s ", humanUptime(host.UptimeSeconds), load, now.Format("15:04:05"))
	gap := cols - width(head) - width(info)
	if gap < 1 {
		gap = 1
	}
	add(segment{head, "head"}, segment{strings.Repeat(" ", gap) + info, "dim"})

	cpu := host.CPU
	total := cpu.AggregatePercent
	rule("cpu", fmt.Sprintf("%d cores", cpu.CoreCount))
	number := "     -%"
	if total != nil {
		number = fmt.Sprintf(" %5.1f%%", *total)
	}
	inner := cols - 7 - width(number) - 2
	add(segment{" total ", "label"}, segment{bar(total, inner), level(total)}, segment{number, level(total)})
	add(segment{"       ", "label"}, segment{spark(s.History, inner), level(total)})

	if len(cpu.PerCorePercent) > 0 {
		columns := cols / 30
		if columns < 1 {
			columns = 1
		} else if columns > 4 {
			columns = 4
		}
		cell := cols / columns
		for start := 0; start < len(cpu.PerCorePercent); start += columns {
			var segments []segment
			for i := start; i < start+columns && i < len(cpu.PerCorePercent); i++ {
				value := cpu.PerCorePercent[i]
				name := fmt.Sprintf(" c%-3d", i)
				text := fmt.Sprintf(" %5.1f%% ", value)
				segments = append(segments, segment{name, "label"},
					segment{bar(&value, cell-width(name)-width(text)-1), level(&value)},
					segment{text, level(&value)})
			}
			add(segments...)
		}
	} else {
		add(segment{" per-core CPU arrives with the second snapshot", "dim"})
	}

	rule("memory", host.Pressure)
	meter := func(name string, used, total uint64) {
		percent := 0.0
		if total > 0 {
			percent = 100 * float64(used) / float64(total)
		}
		text := fmt.Sprintf(" %s / %s ", humanBytes(used), humanBytes(total))
		label := " " + name + " "
		add(segment{label, "label"}, segment{bar(&percent, cols-width(label)-width(text)-7), level(&percent)},
			segment{text, "plain"}, segment{fmt.Sprintf("%5.1f%%", percent), level(&percent)})
	}
	if host.Memory.TotalBytes > 0 {
		meter("mem ", host.Memory.UsedBytes, host.Memory.TotalBytes)
	}
	if host.Swap != nil {
		meter("swap", host.Swap.UsedBytes, host.Swap.TotalBytes)
	}

	list := s.Processes
	if list == nil {
		list = &ProcessList{}
	}
	processes := append(list.Processes[:0:0], list.Processes...)
	cpuOf := func(p *float64) float64 {
		if p == nil {
			return -1
		}
		return *p
	}
	memOf := func(p *uint64) uint64 {
		if p == nil {
			return 0
		}
		return *p
	}
	sort.SliceStable(processes, func(i, j int) bool {
		a, b := processes[i], processes[j]
		if cpuOf(a.CPUPercent) != cpuOf(b.CPUPercent) {
			return cpuOf(a.CPUPercent) > cpuOf(b.CPUPercent)
		}
		if memOf(a.MemoryBytes) != memOf(b.MemoryBytes) {
			return memOf(a.MemoryBytes) > memOf(b.MemoryBytes)
		}
		return a.PID < b.PID
	})
	totalCount := list.TotalCount
	if totalCount == 0 {
		totalCount = len(processes)
	}
	rule("processes", fmt.Sprintf("%d running", totalCount))
	nameWidth := cols - 32
	if nameWidth < 8 {
		nameWidth = 8
	}
	add(segment{fmt.Sprintf("%7s  %s %7s %11s", "PID", pad("NAME", nameWidth), "CPU%", "MEM"), "label"})
	room := lines - len(rows) - 1
	for i := 0; i < len(processes) && i < room; i++ {
		p := processes[i]
		percent := "-"
		var shown *float64
		if p.CPUPercent != nil {
			percent = fmt.Sprintf("%.1f", *p.CPUPercent)
			capped := *p.CPUPercent
			if capped > 100 {
				capped = 100
			}
			shown = &capped
		}
		memory := "-"
		if p.MemoryBytes != nil {
			memory = humanBytes(*p.MemoryBytes)
		}
		add(segment{fmt.Sprintf("%7d  %s ", p.PID, pad(p.Name, nameWidth)), "plain"},
			segment{fmt.Sprintf("%7s", percent), level(shown)}, segment{fmt.Sprintf(" %11s", memory), "plain"})
	}
	for len(rows) < lines-1 {
		add(segment{"", "plain"})
	}
	footer := " q quit"
	if s.Status != "" {
		footer += "   " + s.Status
	}
	add(segment{footer, "dim"})
	if len(rows) > lines {
		rows = rows[:lines]
	}
	return rows
}

func orDefault(text, fallback string) string {
	if text == "" {
		return fallback
	}
	return text
}

// Paint turns rows into text: with escapes for a terminal, plain otherwise. Each row is cut to cols.
func Paint(rows []row, cols int, color bool) string {
	var b strings.Builder
	for y, r := range rows {
		used := 0
		var line strings.Builder
		for _, seg := range r {
			if used >= cols {
				break
			}
			text := seg.text
			if used+width(text) > cols {
				text = string([]rune(text)[:cols-used])
			}
			used += width(text)
			if color && colors[seg.style] != "" {
				line.WriteString(colors[seg.style] + text + "\x1b[0m")
			} else {
				line.WriteString(text)
			}
		}
		if color {
			b.WriteString(fmt.Sprintf("\x1b[%d;1H", y+1))
			b.WriteString(line.String())
			b.WriteString("\x1b[K")
		} else {
			b.WriteString(strings.TrimRight(line.String(), " "))
			b.WriteString("\n")
		}
	}
	return b.String()
}

// An event is a line of `belfry data`, a status to show, or the end of a recording.
type event struct {
	kind string
	text string
}

type feed struct {
	events   chan event
	stop     chan struct{}
	once     sync.Once
	mu       sync.Mutex
	children []*exec.Cmd
}

func newFeed() *feed { return &feed{events: make(chan event, 256), stop: make(chan struct{})} }

func (f *feed) stopped() bool {
	select {
	case <-f.stop:
		return true
	default:
		return false
	}
}

func (f *feed) close() {
	f.once.Do(func() {
		close(f.stop)
		f.mu.Lock()
		defer f.mu.Unlock()
		for _, child := range f.children {
			if child.Process != nil {
				child.Process.Signal(syscall.SIGTERM)
			}
		}
	})
}

func (f *feed) send(e event) {
	select {
	case f.events <- e:
	case <-f.stop:
	}
}

func (f *feed) pump(r io.Reader) {
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 64*1024), 8*1024*1024)
	for scanner.Scan() {
		f.send(event{"line", scanner.Text()})
	}
}

// run keeps `belfry data <service>` running, restarting it two seconds after it ends.
func (f *feed) run(belfry, service, host string, interval int) {
	for !f.stopped() {
		args := []string{"data", service, "--interval", fmt.Sprint(interval)}
		if host != "" {
			args = append(args, "--host", host)
		}
		cmd := exec.Command(belfry, args...)
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		out, err := cmd.StdoutPipe()
		if err == nil {
			err = cmd.Start()
		}
		if err != nil {
			f.send(event{"fatal", fmt.Sprintf("can't run %s: %v", belfry, err)})
			return
		}
		f.mu.Lock()
		f.children = append(f.children, cmd)
		f.mu.Unlock()
		f.pump(out)
		cmd.Wait()
		if f.stopped() {
			return
		}
		message := strings.TrimSpace(stderr.String())
		if message == "" {
			message = fmt.Sprintf("%s exited; restarting", service)
		}
		f.send(event{"status", message})
		select {
		case <-time.After(2 * time.Second):
		case <-f.stop:
			return
		}
	}
}

// replay sends a recording's lines, one host snapshot per tick; fast replays it once at full speed.
func (f *feed) replay(path string, speed float64, fast bool) {
	for !f.stopped() {
		file, err := os.Open(path)
		if err != nil {
			f.send(event{"fatal", err.Error()})
			return
		}
		scanner := bufio.NewScanner(file)
		scanner.Buffer(make([]byte, 64*1024), 8*1024*1024)
		for scanner.Scan() {
			text := scanner.Text()
			f.send(event{"line", text})
			if !fast && strings.Contains(text, `"service":"host"`) {
				select {
				case <-time.After(time.Duration(float64(time.Second) / speed)):
				case <-f.stop:
					file.Close()
					return
				}
			}
		}
		file.Close()
		if fast {
			f.send(event{"end", ""})
			return
		}
	}
}

// terminal is the controlling terminal in cbreak mode on the alternate screen.
type terminal struct {
	tty   *os.File
	saved string
}

func stty(tty *os.File, args ...string) (string, error) {
	cmd := exec.Command("stty", args...)
	cmd.Stdin = tty
	out, err := cmd.Output()
	return strings.TrimSpace(string(out)), err
}

func openTerminal() (*terminal, error) {
	tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return nil, err
	}
	saved, err := stty(tty, "-g")
	if err != nil {
		tty.Close()
		return nil, fmt.Errorf("stty: %w", err)
	}
	// No echo, a key at a time; Ctrl-C still raises SIGINT.
	if _, err := stty(tty, "-icanon", "-echo", "min", "1"); err != nil {
		tty.Close()
		return nil, fmt.Errorf("stty: %w", err)
	}
	tty.WriteString("\x1b[?1049h\x1b[?25l")
	return &terminal{tty: tty, saved: saved}, nil
}

func (t *terminal) restore() {
	t.tty.WriteString("\x1b[0m\x1b[?25h\x1b[?1049l")
	stty(t.tty, t.saved)
	t.tty.Close()
}

type winsize struct{ rows, cols, x, y uint16 }

func (t *terminal) size() (cols, lines int) {
	var ws winsize
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, t.tty.Fd(), uintptr(syscall.TIOCGWINSZ),
		uintptr(unsafe.Pointer(&ws))); errno != 0 || ws.cols == 0 {
		return 80, 24
	}
	return int(ws.cols), int(ws.rows)
}

func main() {
	host := flag.String("host", "", "a paired host (`belfry hosts` lists them); default: this machine's server")
	belfry := flag.String("belfry", orDefault(os.Getenv("BELFRY"), "belfry"), "the belfry command")
	interval := flag.Int("interval", 1, "seconds between snapshots, 1 to 60")
	demo := flag.String("demo", "", "replay a recorded NDJSON file instead")
	speed := flag.Float64("speed", 1, "-demo: snapshots per second")
	frames := flag.Int("frames", 0, "print N frames as plain text and exit (no terminal)")
	cols := flag.Int("width", 100, "-frames: columns")
	lines := flag.Int("height", 32, "-frames: rows")
	flag.Parse()

	f := newFeed()
	switch {
	case *demo != "":
		go f.replay(*demo, *speed, *frames > 0)
	case flag.Arg(0) == "-":
		go func() {
			f.pump(os.Stdin)
			f.send(event{"end", "input ended"})
		}()
	default:
		for _, service := range []string{"host", "processes"} {
			go f.run(*belfry, service, *host, *interval)
		}
	}
	defer f.close()

	state := &State{Status: "waiting for data"}
	if *frames > 0 {
		os.Exit(headless(f, state, *frames, *cols, *lines))
	}

	term, err := openTerminal()
	if err != nil {
		fmt.Fprintln(os.Stderr, "belfrytop:", err)
		os.Exit(1)
	}
	defer term.restore()

	signals := make(chan os.Signal, 4)
	signal.Notify(signals, syscall.SIGWINCH, syscall.SIGINT, syscall.SIGTERM)
	keys := make(chan byte, 16)
	go func() {
		buf := make([]byte, 16)
		for {
			n, err := term.tty.Read(buf)
			if err != nil {
				return
			}
			for _, b := range buf[:n] {
				keys <- b
			}
		}
	}()
	tick := time.NewTicker(time.Second)
	defer tick.Stop()

	draw := func() {
		c, l := term.size()
		term.tty.WriteString("\x1b[H" + Paint(Render(state, c, l, time.Now()), c, true) + "\x1b[J")
	}
	draw()
	for {
		select {
		case e := <-f.events:
			switch e.kind {
			case "line":
				if state.Apply(e.text) {
					draw()
				}
			case "status", "fatal", "end":
				state.Status = e.text
				draw()
			}
		case k := <-keys:
			if k == 'q' || k == 'Q' || k == 3 {
				return
			}
		case s := <-signals:
			if s == syscall.SIGWINCH {
				term.tty.WriteString("\x1b[2J")
				draw()
				continue
			}
			return
		case <-tick.C:
			draw()
		}
	}
}

// headless renders a frame per host snapshot once processes have arrived, as plain text.
func headless(f *feed, state *State, frames, cols, lines int) int {
	shown := 0
	for shown < frames {
		e := <-f.events
		switch e.kind {
		case "end", "fatal":
			if e.text != "" {
				fmt.Fprintln(os.Stderr, "belfrytop:", e.text)
			}
			if shown == 0 {
				return 1
			}
			return 0
		case "status":
			state.Status = e.text
		case "line":
			if state.Apply(e.text) && strings.Contains(e.text, `"service":"host"`) && state.Processes != nil {
				shown++
				fmt.Print(Paint(Render(state, cols, lines, time.Now()), cols, false))
				fmt.Println(strings.Repeat("=", cols))
			}
		}
	}
	return 0
}
