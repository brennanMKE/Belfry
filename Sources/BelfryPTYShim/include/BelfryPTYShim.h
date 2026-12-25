// BelfryPTYShim.h

#ifndef BELFRY_PTY_SHIM_H
#define BELFRY_PTY_SHIM_H

#include <sys/types.h>

/// Forks a child on a new PTY (session leader, slave as controlling tty on fds 0-2) and execs
/// `path` with `argv` and `envp` in `cwd` (falls back to "/"). Returns 0 and sets the master fd
/// (close-on-exec), the pid and an exit watch for the pid (see `belfry_exit_watch_fired`),
/// armed before the child may exec, so its exit is never missed; or an errno, including the
/// child's exec failure. The caller reaps the pid and closes both fds.
int belfry_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                     unsigned short cols, unsigned short rows, unsigned short xpixel,
                     unsigned short ypixel, int *out_master, pid_t *out_pid, int *out_exit_queue);

/// TIOCSWINSZ on the master. Returns 0 or an errno.
int belfry_pty_set_size(int master, unsigned short cols, unsigned short rows,
                        unsigned short xpixel, unsigned short ypixel);

/// A close-on-exec exit watch for `pid`, for a child this process already has (one adopted across
/// an exec hand-off). Returns 0 and sets the watch, or an
/// errno (ESRCH when the pid has already exited); on failure nothing is left open.
int belfry_pty_watch_exit(pid_t pid, int *out_exit_queue);

/// Spawns `path` (absolute; no PATH search, no shell) with `argv` and `envp` in `cwd` without a
/// PTY: a new session and process group (pgid = pid), no controlling terminal, stdin on
/// /dev/null, stdout and stderr on two new pipes, default signal handlers and an empty mask, and
/// no other fd inherited. Returns 0 and sets the pid, the pipes' read ends (close-on-exec) and a
/// exit watch for the pid, or -1 there when the child was
/// already exiting (the caller then reaps it with a blocking wait); or an errno, including the
/// exec's (a missing executable or `cwd`). The caller reaps the pid and closes the fds.
int belfry_command_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                         pid_t *out_pid, int *out_stdout, int *out_stderr, int *out_exit_queue);

/// An exit watch is a kqueue with a one-shot `EVFILT_PROC`/`NOTE_EXIT` on Apple platforms and a
/// pidfd on Linux; either is readable once the child has exited. Returns 1 when the watched child
/// has exited (reap it), 0 otherwise. Never blocks.
int belfry_exit_watch_fired(int exit_watch);

/// A new, nameless, close-on-exec file in `folder`, open read-write with mode 0600: Linux's
/// O_TMPFILE, so it never has a name to find. Returns the fd, or -1 with errno set (always on
/// Apple platforms, and where the filesystem lacks O_TMPFILE); the caller then makes and unlinks
/// a named one.
int belfry_open_unnamed_file(const char *folder);

/// The most fds a hand-off keeper holds (issue 0237): PTY masters plus the state file.
#define BELFRY_KEEPER_MAX_FDS 4096

/// Starts a hand-off keeper (issue 0237): a grandchild of this process, in a session of its own,
/// that holds dups of `fds` (`fds[0]` the hand-off state file, the rest PTY masters) and nothing
/// else past stderr, while the image this process execs into starts. It writes `<folder>/
/// keeper.<its pid>.sock` (0600). On `belfry_keeper_release` it removes the socket, closes
/// everything and exits; if this process exits first (the new image crashed or quit before it
/// served), it gives the fds to the first same-user process that connects to that socket
/// (`belfry_keeper_take`) and waits for it to release them in turn, or for it to die, and so on;
/// `orphan_timeout_ms` with no such process alive and it gives up (the shells then get SIGHUP).
/// While this process lives and hasn't released it, it holds the fds whatever the time, and
/// writes one line to stderr once `serve_warning_ms` have passed. Forks, then calls only
/// async-signal-safe functions in the children. Returns 0 and sets the release channel
/// (close-on-exec; the new image gets it with the close-on-exec flag cleared) and the keeper's
/// pid, or an errno (ENAMETOOLONG: the socket path doesn't fit; ETIMEDOUT: the keeper never said
/// it was ready); on failure no keeper is left.
int belfry_keeper_spawn(const int *fds, int count, const char *folder, unsigned int orphan_timeout_ms,
                        unsigned int serve_warning_ms, int *out_channel, pid_t *out_keeper);

/// Tells a keeper to let go (one byte on its channel), then waits up to `timeout_ms` for it to
/// close the channel, which it does once its socket is gone and it holds nothing. Closes
/// `channel`. Returns 0, ETIMEDOUT, or an errno from the write.
int belfry_keeper_release(int channel, unsigned int timeout_ms);

/// Connects to the keeper socket at `path`, checks that its peer is this user's process `pid`,
/// and receives what it holds: `*out_count` fds into `fds` (state file first) with the numbers
/// they had in the host that died (`old_numbers`), and that host's pid. The connection stays open
/// in `*out_connection` (close-on-exec): write one byte and close it (`belfry_keeper_release`)
/// once every terminal is served; close it without a byte, or exit, and the keeper waits for the
/// next taker. Returns 0, ECONNREFUSED or ENOENT (nobody listens: a stale socket), EPERM (the
/// peer isn't that process of this user), EBUSY (the keeper's host still lives, so it doesn't
/// answer within `timeout_ms`), EPROTO (not a keeper's answer), or another errno.
int belfry_keeper_take(const char *path, pid_t pid, unsigned int timeout_ms, int *fds, int *old_numbers,
                       int capacity, int *out_count, pid_t *out_host, int *out_connection);

/// Whether `pid` is the session leader of the PTY whose master is `master`: Linux asks the PTY
/// for its session (TIOCGSID), macOS compares the pid's controlling terminal with the PTY's.
/// Returns 0 when it is, ESRCH when no such process runs, EPERM when it is another process, or
/// another errno when it can't tell.
int belfry_pty_session_leader(int master, pid_t pid);

#endif
