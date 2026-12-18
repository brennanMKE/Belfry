#!/usr/bin/env python3
"""belfry_top: a btop-style view of a Belfry host, drawn from `belfry data` output.

Runs `belfry data host` and `belfry data processes` (add --host NAME for a paired host), or
reads their NDJSON lines from a pipe (`-`) or a recorded file (--demo FILE). Standard library
only; Python 3.9 or later. Press q or Ctrl-C to quit.
"""

import argparse
import curses
import json
import os
import queue
import subprocess
import sys
import threading
import time

SPARK = " ▁▂▃▄▅▆▇█"
FULL = "█"
EMPTY = "░"


class State:
    """The latest snapshot of each service, and what to say about the feed."""

    def __init__(self):
        self.host = None
        self.processes = None
        self.host_name = ""
        self.history = []
        self.status = "waiting for data"

    def apply(self, line):
        try:
            message = json.loads(line)
        except ValueError:
            return False
        if not isinstance(message, dict):
            return False
        kind = message.get("kind")
        service = message.get("service")
        if kind == "ended":
            self.status = "{} ended: {}".format(service, message.get("reason", "?"))
            return True
        if kind != "snapshot" or message.get("version") != 1:
            # Must-ignore: another version or kind is someone else's to read.
            return False
        self.host_name = message.get("host") or self.host_name
        data = message.get("data") or {}
        if service == "host" and message.get("topic") == "metrics":
            self.host = data
            total = (data.get("cpu") or {}).get("aggregatePercent")
            if total is not None:
                self.history = (self.history + [total])[-240:]
            self.status = ""
            return True
        if service == "processes" and message.get("topic") == "list":
            self.processes = data
            return True
        return False


def human_bytes(value):
    if value is None:
        return "-"
    units = ["B", "KiB", "MiB", "GiB", "TiB"]
    size = float(value)
    for unit in units:
        if size < 1024 or unit == units[-1]:
            return "{:.1f} {}".format(size, unit) if unit != "B" else "{} B".format(int(size))
        size /= 1024
    return "-"


def human_uptime(seconds):
    if seconds is None:
        return "-"
    days, rest = divmod(int(seconds), 86400)
    hours, rest = divmod(rest, 3600)
    minutes = rest // 60
    return "{}d {}h {}m".format(days, hours, minutes) if days else "{}h {}m".format(hours, minutes)


def level(percent):
    if percent is None:
        return "dim"
    if percent >= 80:
        return "high"
    if percent >= 50:
        return "mid"
    return "low"


def bar(percent, width):
    if width <= 0:
        return ""
    if percent is None:
        return EMPTY * width
    filled = int(round(max(0.0, min(100.0, percent)) / 100.0 * width))
    return FULL * filled + EMPTY * (width - filled)


def spark(values, width):
    values = values[-width:] if width > 0 else []
    text = "".join(SPARK[min(len(SPARK) - 1, int(v / 100.0 * (len(SPARK) - 1) + 0.5))] for v in values)
    return text.rjust(width)


def render(state, width, height):
    """The screen as rows of (text, style) segments; styles are names draw() maps to colors."""
    rows = []
    width = max(width, 20)

    def add(*segments):
        rows.append(list(segments))

    def rule(title, right=""):
        line = "─ " + title + " "
        fill = width - len(line) - len(right) - 2
        add((line + "─" * max(fill, 0) + (" " + right + " " if right else ""), "title"))

    host = state.host or {}
    cpu = host.get("cpu") or {}
    load = host.get("load") or {}
    clock = time.strftime("%H:%M:%S")
    head = " belfry top  {}".format(state.host_name or "?")
    info = "up {}  load {} {} {}  {} ".format(
        human_uptime(host.get("uptimeSeconds")),
        *("{:.2f}".format(load[k]) if k in load else "-" for k in ("one", "five", "fifteen")),
        clock,
    )
    add((head, "head"), (" " * max(width - len(head) - len(info), 1) + info, "dim"))

    total = cpu.get("aggregatePercent")
    rule("cpu", "{} cores".format(cpu.get("coreCount", "?")))
    label = " total "
    number = " {:5.1f}%".format(total) if total is not None else "     -%"
    inner = width - len(label) - len(number) - 2
    add((label, "label"), (bar(total, inner), level(total)), (number, level(total)))
    add(("       ", "label"), (spark(state.history, inner), level(total)))

    cores = cpu.get("perCorePercent") or []
    if cores:
        columns = max(1, min(4, width // 30))
        cell = width // columns
        for start in range(0, len(cores), columns):
            segments = []
            for index in range(start, min(start + columns, len(cores))):
                value = cores[index]
                name = " c{:<3}".format(index)
                text = "{:5.1f}% ".format(value)
                inner = cell - len(name) - len(text) - 1
                segments += [(name, "label"), (bar(value, inner), level(value)), (" " + text, level(value))]
            add(*segments)
    else:
        add((" per-core CPU arrives with the second snapshot", "dim"))

    memory = host.get("memory") or {}
    swap = host.get("swap")
    rule("memory", host.get("pressure") or "")
    for name, used, total_bytes in (("mem ", memory.get("usedBytes"), memory.get("totalBytes")),
                                    ("swap", (swap or {}).get("usedBytes"), (swap or {}).get("totalBytes"))):
        if total_bytes is None:
            continue
        percent = (100.0 * used / total_bytes) if total_bytes else 0.0
        text = " {} / {} ".format(human_bytes(used), human_bytes(total_bytes))
        label = " " + name + " "
        inner = width - len(label) - len(text) - 7
        add((label, "label"), (bar(percent, inner), level(percent)), (text, "plain"), ("{:5.1f}%".format(percent), level(percent)))

    listing = state.processes or {}
    processes = list(listing.get("processes") or [])
    processes.sort(key=lambda p: (-(p.get("cpuPercent") or -1.0), -(p.get("memoryBytes") or 0), p.get("pid", 0)))
    rule("processes", "{} running".format(listing.get("totalCount", len(processes))))
    name_width = max(8, width - 32)
    add(("{:>7}  {:<{w}} {:>7} {:>11}".format("PID", "NAME", "CPU%", "MEM", w=name_width)[:width], "label"))
    room = height - len(rows) - 1
    for process in processes[:max(room, 0)]:
        percent = process.get("cpuPercent")
        add(("{:>7}  {:<{w}.{w}} ".format(process.get("pid", 0), process.get("name", "?"), w=name_width), "plain"),
            ("{:>7}".format("{:.1f}".format(percent) if percent is not None else "-"), level(percent and min(percent, 100))),
            (" {:>11}".format(human_bytes(process.get("memoryBytes"))), "plain"))
    while len(rows) < height - 1:
        add(("", "plain"))
    footer = " q quit" + ("   " + state.status if state.status else "")
    add((footer[:width], "dim"))
    return rows[:height]


def plain(rows, width):
    return "\n".join("".join(text for text, _ in row)[:width].rstrip() for row in rows)


class Feed:
    """Lines from `belfry data` processes (restarted when they end), a pipe, or a recording."""

    def __init__(self, args):
        self.args = args
        self.lines = queue.Queue()
        self.children = []
        self.stopping = threading.Event()

    def start(self):
        if self.args.demo:
            threading.Thread(target=self.replay, daemon=True).start()
        elif self.args.source == "-":
            source = os.fdopen(os.dup(sys.stdin.fileno()), "r", encoding="utf-8", errors="replace")
            threading.Thread(target=self.pump, args=(source,), daemon=True).start()
        else:
            for service in ("host", "processes"):
                threading.Thread(target=self.run, args=(service,), daemon=True).start()

    def command(self, service):
        command = [self.args.belfry, "data", service, "--interval", str(self.args.interval)]
        if self.args.host:
            command += ["--host", self.args.host]
        return command

    def run(self, service):
        while not self.stopping.is_set():
            try:
                child = subprocess.Popen(self.command(service), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                         stdin=subprocess.DEVNULL, text=True, bufsize=1)
            except OSError as error:
                self.lines.put(("fatal", "can't run {}: {}".format(self.args.belfry, error)))
                return
            self.children.append(child)
            for line in child.stdout:
                self.lines.put(("line", line))
            child.wait()
            error = child.stderr.read().strip()
            if self.stopping.is_set():
                return
            self.lines.put(("status", error or "{} exited {}; restarting".format(service, child.returncode)))
            self.stopping.wait(2)

    def pump(self, source):
        for line in source:
            self.lines.put(("line", line))
        self.lines.put(("end", "input ended"))

    def replay(self):
        while not self.stopping.is_set():
            try:
                recording = open(self.args.demo, encoding="utf-8")
            except OSError as error:
                self.lines.put(("fatal", str(error)))
                return
            with recording:
                for line in recording:
                    self.lines.put(("line", line))
                    if '"service":"host"' in line and not self.args.frames:
                        if self.stopping.wait(1 / self.args.speed):
                            return
            if self.args.frames:
                self.lines.put(("end", ""))
                return

    def stop(self):
        self.stopping.set()
        for child in self.children:
            if child.poll() is None:
                child.terminate()


def headless(args):
    """--frames N: render N frames (one per host snapshot) as plain text, for checking output."""
    state = State()
    feed = Feed(args)
    feed.start()
    frames = 0
    while frames < args.frames:
        kind, payload = feed.lines.get()
        if kind in ("end", "fatal"):
            if payload:
                print("belfry_top: " + payload, file=sys.stderr)
            break
        if kind == "status":
            state.status = payload
            continue
        if state.apply(payload) and '"service":"host"' in payload and state.processes is not None:
            frames += 1
            print(plain(render(state, args.width, args.height), args.width))
            print("=" * args.width)
    feed.stop()
    return 0 if frames else 1


STYLES = {}


def draw(screen, rows):
    screen.erase()
    height, width = screen.getmaxyx()
    for y, row in enumerate(rows[:height]):
        x = 0
        for text, style in row:
            if x >= width - 1:
                break
            try:
                screen.addstr(y, x, text[:width - 1 - x], STYLES.get(style, 0))
            except curses.error:
                pass
            x += len(text)
    screen.refresh()


def interactive(screen, args):
    curses.curs_set(0)
    screen.timeout(200)
    if curses.has_colors():
        curses.use_default_colors()
        for number, (name, color) in enumerate((("low", curses.COLOR_GREEN), ("mid", curses.COLOR_YELLOW),
                                                ("high", curses.COLOR_RED), ("title", curses.COLOR_CYAN),
                                                ("head", curses.COLOR_MAGENTA), ("label", curses.COLOR_BLUE)), start=1):
            curses.init_pair(number, color, -1)
            STYLES[name] = curses.color_pair(number)
        STYLES["head"] |= curses.A_BOLD
        STYLES["dim"] = curses.A_DIM
    state = State()
    feed = Feed(args)
    feed.start()
    try:
        while True:
            changed = False
            while True:
                try:
                    kind, payload = feed.lines.get_nowait()
                except queue.Empty:
                    break
                if kind in ("status", "fatal", "end"):
                    state.status = payload
                    changed = True
                elif kind == "line":
                    changed = state.apply(payload) or changed
            height, width = screen.getmaxyx()
            draw(screen, render(state, width, height))
            key = screen.getch()
            if key in (ord("q"), ord("Q")):
                break
            if key == curses.KEY_RESIZE:
                curses.update_lines_cols()
    finally:
        feed.stop()


def main():
    parser = argparse.ArgumentParser(description="A btop-style view of a Belfry host from `belfry data`.")
    parser.add_argument("source", nargs="?", help="- to read `belfry data` lines from stdin")
    parser.add_argument("--host", help="a paired host (`belfry hosts` lists them); default: this machine's server")
    parser.add_argument("--belfry", default=os.environ.get("BELFRY", "belfry"), help="the belfry command (default: belfry)")
    parser.add_argument("--interval", type=int, default=1, help="seconds between snapshots, 1 to 60")
    parser.add_argument("--demo", metavar="FILE", help="replay a recorded NDJSON file instead")
    parser.add_argument("--speed", type=float, default=1.0, help="--demo: snapshots per second")
    parser.add_argument("--frames", type=int, default=0, help="print N frames as plain text and exit (no terminal)")
    parser.add_argument("--width", type=int, default=100, help="--frames: columns")
    parser.add_argument("--height", type=int, default=32, help="--frames: rows")
    args = parser.parse_args()

    if args.frames:
        return headless(args)
    if args.source == "-":
        # Keys come from the terminal; the pipe stays readable on a duplicate of the old stdin.
        tty = os.open("/dev/tty", os.O_RDONLY)
        saved = os.dup(0)
        os.dup2(tty, 0)
        os.close(tty)
        sys.stdin = os.fdopen(saved, "r", encoding="utf-8", errors="replace")
    try:
        curses.wrapper(interactive, args)
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
