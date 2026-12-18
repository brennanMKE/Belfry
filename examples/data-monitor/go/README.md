# belfrytop

A btop-style view of a Belfry host from `belfry data`, in Go with only the standard library:
raw ANSI escapes, `stty` for the terminal mode and `TIOCGWINSZ` for its size. macOS and Linux.

```bash
go run .                         # this machine's server
go run . -host yoyo              # a paired host (`belfry hosts` lists them)
go run . -interval 2             # a snapshot every 2 seconds
go run . -demo ../sample.ndjson
go build -o belfrytop . && ./belfrytop -host yoyo
```

Without `-host`, `belfry data` reads this machine's server through its paired-device API, so
this machine's CLI key must be paired with it once (`belfry pair`, then
`belfry hosts pair 127.0.0.1`); on a machine without a server it reads the default paired host.
`-belfry belfry-beta` (or `BELFRY=belfry-beta`) uses the beta CLI.

From a pipe, with keys read from `/dev/tty`:

```bash
(belfry data host --host yoyo & belfry data processes --host yoyo) | ./belfrytop -
```

Without a terminal, `-frames N` prints N frames as plain text and exits, which is how it is
checked:

```bash
go vet ./... && go run . -demo ../sample.ndjson -frames 2 -width 100 -height 30
```

`q` or Ctrl-C quits and restores the terminal; a resize (SIGWINCH) redraws. When a `belfry data`
process exits, its message shows at the bottom and it is started again two seconds later.
