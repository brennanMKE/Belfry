// BelfryPTYShim.h

#ifndef BELFRY_PTY_SHIM_H
#define BELFRY_PTY_SHIM_H

#include <sys/types.h>

/// Forks a child on a new PTY (session leader, slave as controlling tty on fds 0-2) and execs
/// `path` with `argv` and `envp` in `cwd` (falls back to "/"). Returns 0 and sets the master fd
/// (close-on-exec), the pid and a kqueue with a one-shot `EVFILT_PROC`/`NOTE_EXIT` for the pid,
/// registered before the child may exec, so its exit is never missed; or an errno, including the
/// child's exec failure. The caller reaps the pid and closes both fds.
int belfry_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                     unsigned short cols, unsigned short rows, unsigned short xpixel,
                     unsigned short ypixel, int *out_master, pid_t *out_pid, int *out_exit_queue);

/// TIOCSWINSZ on the master. Returns 0 or an errno.
int belfry_pty_set_size(int master, unsigned short cols, unsigned short rows,
                        unsigned short xpixel, unsigned short ypixel);

/// A close-on-exec kqueue with a one-shot `EVFILT_PROC`/`NOTE_EXIT` for `pid`, for a child this
/// process already has (one adopted across an exec hand-off). Returns 0 and sets the kqueue, or an
/// errno (ESRCH when the pid has already exited); on failure nothing is left open.
int belfry_pty_watch_exit(pid_t pid, int *out_exit_queue);

#endif
