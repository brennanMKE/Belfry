# belfry_top.py

A btop-style view of a Belfry host from `belfry data`, in Python with only the standard library
(`curses`). Runs on Python 3.9 and later (`/usr/bin/python3` on macOS).

```bash
python3 belfry_top.py                    # this machine's server
python3 belfry_top.py --host yoyo        # a paired host (`belfry hosts` lists them)
python3 belfry_top.py --interval 2       # a snapshot every 2 seconds
python3 belfry_top.py --demo ../sample.ndjson
```

Without `--host`, `belfry data` reads this machine's server through its paired-device API, so
this machine's CLI key must be paired with it once (`belfry pair`, then
`belfry hosts pair 127.0.0.1`); on a machine without a server it reads the default paired host.
`--belfry belfry-beta` (or `BELFRY=belfry-beta`) uses the beta CLI.

From a pipe, with keys read from the terminal:

```bash
(belfry data host --host yoyo & belfry data processes --host yoyo) | python3 belfry_top.py -
```

Without a terminal, `--frames N` prints N frames as plain text and exits, which is how it is
checked:

```bash
python3 belfry_top.py --demo ../sample.ndjson --frames 2 --width 100 --height 30
```

`q` or Ctrl-C quits; a resize redraws. When a `belfry data` process exits (the host restarted,
or this device was refused), its message shows at the bottom and it is started again two
seconds later.
