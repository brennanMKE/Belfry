# Data monitor examples

Two small programs that draw a btop-style live view of a Belfry host from `belfry data`
output: CPU per core as bars, total CPU with a history line, memory and swap, load, uptime and
the top processes by CPU. Same layout, two languages, standard library only:

| | |
|---|---|
| [`python/`](python/) | `belfry_top.py`, Python 3.9+, `curses` |
| [`go/`](go/) | `belfrytop`, Go, raw ANSI escapes |

Both run `belfry data host` and `belfry data processes` themselves (restarting either when it
ends, for example while the host hands off), or read those lines from a pipe, or replay
`sample.ndjson`. Press `q` or Ctrl-C to quit; resizing the terminal redraws.

## What they read

`belfry data <service>` prints one JSON object per line (docs/agent-cli.md, "Data services"):

```json
{"data":{"cpu":{"aggregatePercent":7.7,"coreCount":12,"perCorePercent":[26,22.3,...]},...},"epoch":"…","host":"mini","kind":"snapshot","seq":2,"service":"host","topic":"metrics","version":1}
```

The programs keep the newest `host/1` `metrics` and `processes/1` `list` snapshot, skip lines of
any other kind or version, and ignore fields they don't know, so a newer Belfry that adds fields
keeps working with them. `processes/1` needs the device's `controlOwn` permission; `host/1` is
also offered to observers.

## `sample.ndjson`

Eight `host/1` and eight `processes/1` lines recorded through `belfry data` from belfry-host's
real readers on a Mac (the test suite's in-process host, named `mini`). To keep it small and
anonymous the process lists were cut to 30 system processes and their `path` fields removed;
`totalCount` is still the real count. The first host snapshot has no CPU percentages yet: a
host needs two samples to compute them, as a live one does.

```bash
python3 python/belfry_top.py --demo sample.ndjson
(cd go && go run . -demo ../sample.ndjson)
```
