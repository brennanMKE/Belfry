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

#endif
