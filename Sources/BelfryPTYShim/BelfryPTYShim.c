// BelfryPTYShim.c

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "BelfryPTYShim.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <spawn.h>
#include <sys/event.h>
#include <util.h>
#else
#include <poll.h>
#include <pty.h>
#include <sys/syscall.h>
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_close_range
#define SYS_close_range 436
#endif
#endif

// The exit watch: a kqueue with a one-shot EVFILT_PROC/NOTE_EXIT on Apple platforms, a pidfd on
// Linux (5.3+). Either becomes readable when the child exits, and a pidfd stays valid for a child
// that hasn't been reaped, so an exit before the watch is armed is never missed.
static int open_exit_watch(pid_t pid, int *out_fd) {
#if defined(__APPLE__)
    int exit_queue = kqueue();
    if (exit_queue < 0) return errno;
    fcntl(exit_queue, F_SETFD, FD_CLOEXEC);
    struct kevent change;
    EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(exit_queue, &change, 1, NULL, 0, NULL) != 0) {
        int error = errno;
        close(exit_queue);
        return error;
    }
    *out_fd = exit_queue;
    return 0;
#else
    long fd = syscall(SYS_pidfd_open, pid, 0);
    if (fd < 0) return errno;
    fcntl((int)fd, F_SETFD, FD_CLOEXEC);
    *out_fd = (int)fd;
    return 0;
#endif
}

int belfry_exit_watch_fired(int exit_watch) {
#if defined(__APPLE__)
    struct kevent event;
    struct timespec now = {0, 0};
    if (kevent(exit_watch, NULL, 0, &event, 1, &now) != 1) return 0;
    return event.filter == EVFILT_PROC && (event.fflags & NOTE_EXIT) != 0;
#else
    struct pollfd entry = {.fd = exit_watch, .events = POLLIN, .revents = 0};
    int ready;
    do {
        ready = poll(&entry, 1, 0);
    } while (ready < 0 && errno == EINTR);
    return ready == 1 && (entry.revents & (POLLIN | POLLHUP)) != 0;
#endif
}

// In a forked child: closes every fd from 3 up except `keep`. Async-signal-safe.
static void close_from_3(int keep, int max_fd) {
#if !defined(__APPLE__)
    if (keep > 3 && syscall(SYS_close_range, 3, keep - 1, 0) != 0) goto loop;
    if (syscall(SYS_close_range, keep + 1, ~0U, 0) == 0) return;
loop:
#endif
    for (int fd = 3; fd < max_fd; fd++) {
        if (fd != keep) close(fd);
    }
}

// Before fork: getdtablesize and sysconf are not async-signal-safe.
static int open_fd_limit(void) {
#if defined(__APPLE__)
    return getdtablesize();
#else
    long limit = sysconf(_SC_OPEN_MAX);
    return limit > 0 && limit < 65536 ? (int)limit : 65536;
#endif
}

static void report_and_exit(int fd, int error) {
    ssize_t ignored = write(fd, &error, sizeof(error));
    (void)ignored;
    _exit(127);
}

// forkpty is not thread-safe: it uses ptsname, which returns a static buffer.
static pthread_mutex_t forkpty_lock = PTHREAD_MUTEX_INITIALIZER;

static void reap(pid_t pid) {
    int status;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
}

int belfry_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                     unsigned short cols, unsigned short rows, unsigned short xpixel,
                     unsigned short ypixel, int *out_master, pid_t *out_pid, int *out_exit_queue) {
    if (path == NULL || argv == NULL || envp == NULL || out_master == NULL || out_pid == NULL ||
        out_exit_queue == NULL) {
        return EINVAL;
    }
    // [0] is the parent's, [1] the child's. The child waits for EOF on it before exec, and
    // reports an exec failure on it. A socket rather than a pipe, because shutdown() releases the
    // child even if a concurrent fork has inherited a copy of the parent's end.
    int handshake[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, handshake) != 0) {
        return errno;
    }
    fcntl(handshake[0], F_SETFD, FD_CLOEXEC);
    fcntl(handshake[1], F_SETFD, FD_CLOEXEC);

    int max_fd = open_fd_limit();
    struct winsize size;
    memset(&size, 0, sizeof(size));
    size.ws_col = cols;
    size.ws_row = rows;
    size.ws_xpixel = xpixel;
    size.ws_ypixel = ypixel;

    int master = -1;
    pthread_mutex_lock(&forkpty_lock);
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    int error = errno;
    if (pid != 0) pthread_mutex_unlock(&forkpty_lock);
    if (pid < 0) {
        close(handshake[0]);
        close(handshake[1]);
        return error;
    }
    if (pid == 0) {
        // Child: async-signal-safe calls only until execve.
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig == SIGKILL || sig == SIGSTOP) continue;
            sigaction(sig, &dfl, NULL);
        }
        sigset_t empty;
        sigemptyset(&empty);
        sigprocmask(SIG_SETMASK, &empty, NULL);
        close_from_3(handshake[1], max_fd);
        // Wait until the parent watches for our exit, so it can never miss it.
        char go;
        ssize_t got;
        do {
            got = read(handshake[1], &go, 1);
        } while (got < 0 && errno == EINTR);
        // Without IUTF8 (off by default on macOS), the kernel's line editing erases one byte of a
        // multibyte character on Backspace.
        struct termios mode;
        if (tcgetattr(STDIN_FILENO, &mode) == 0) {
            mode.c_iflag |= IUTF8;
            tcsetattr(STDIN_FILENO, TCSANOW, &mode);
        }
        // A folder that can't be entered fails the spawn: a shell in / would run a startup command there.
        if (chdir(cwd == NULL ? "/" : cwd) != 0) report_and_exit(handshake[1], errno);
        execve(path, argv, envp);
        report_and_exit(handshake[1], errno);
    }

    close(handshake[1]);
    fcntl(master, F_SETFD, FD_CLOEXEC);
    int exit_queue = -1;
    int watch = open_exit_watch(pid, &exit_queue);
    if (watch != 0) {
        // Only if the child is already gone, which it can't be by itself, or out of fds.
        kill(pid, SIGKILL);
        close(handshake[0]);
        reap(pid);
        close(master);
        return watch;
    }
    shutdown(handshake[0], SHUT_WR);
    int child_error = 0;
    ssize_t got;
    do {
        got = read(handshake[0], &child_error, sizeof(child_error));
    } while (got < 0 && errno == EINTR);
    close(handshake[0]);
    if (got == (ssize_t)sizeof(child_error)) {
        reap(pid);
        close(master);
        close(exit_queue);
        return child_error != 0 ? child_error : ECHILD;
    }
    *out_master = master;
    *out_pid = pid;
    *out_exit_queue = exit_queue;
    return 0;
}

int belfry_pty_set_size(int master, unsigned short cols, unsigned short rows,
                        unsigned short xpixel, unsigned short ypixel) {
    struct winsize size;
    memset(&size, 0, sizeof(size));
    size.ws_col = cols;
    size.ws_row = rows;
    size.ws_xpixel = xpixel;
    size.ws_ypixel = ypixel;
    return ioctl(master, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}

int belfry_open_unnamed_file(const char *folder) {
#if defined(O_TMPFILE)
    int fd;
    do {
        fd = open(folder, O_TMPFILE | O_RDWR | O_CLOEXEC, 0600);
    } while (fd < 0 && errno == EINTR);
    return fd;
#else
    (void)folder;
    errno = EOPNOTSUPP;
    return -1;
#endif
}

int belfry_pty_watch_exit(pid_t pid, int *out_exit_queue) {
    if (out_exit_queue == NULL) return EINVAL;
    return open_exit_watch(pid, out_exit_queue);
}

#if !defined(__APPLE__)
// Linux: fork and exec rather than posix_spawn, for the same guarantees everywhere (glibc and musl):
// a new session, stdin on /dev/null, default signals, nothing inherited past fd 2. The child
// reports a failed chdir or exec on a close-on-exec socket, so EOF there means the exec happened.
int belfry_command_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                         pid_t *out_pid, int *out_stdout, int *out_stderr, int *out_exit_queue) {
    if (path == NULL || argv == NULL || envp == NULL || cwd == NULL || out_pid == NULL ||
        out_stdout == NULL || out_stderr == NULL || out_exit_queue == NULL) {
        return EINVAL;
    }
    int out[2];
    int err[2];
    int report[2];
    if (pipe(out) != 0) return errno;
    if (pipe(err) != 0) {
        int error = errno;
        close(out[0]);
        close(out[1]);
        return error;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, report) != 0) {
        int error = errno;
        close(out[0]);
        close(out[1]);
        close(err[0]);
        close(err[1]);
        return error;
    }
    int fds[6] = {out[0], out[1], err[0], err[1], report[0], report[1]};
    for (int i = 0; i < 6; i++) fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    int max_fd = open_fd_limit();

    pid_t pid = fork();
    if (pid < 0) {
        int error = errno;
        for (int i = 0; i < 6; i++) close(fds[i]);
        return error;
    }
    if (pid == 0) {
        // Child: async-signal-safe calls only until execve.
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig == SIGKILL || sig == SIGSTOP) continue;
            sigaction(sig, &dfl, NULL);
        }
        sigset_t empty;
        sigemptyset(&empty);
        sigprocmask(SIG_SETMASK, &empty, NULL);
        if (setsid() < 0) report_and_exit(report[1], errno);
        int null = open("/dev/null", O_RDONLY);
        if (null < 0) report_and_exit(report[1], errno);
        if (dup2(null, 0) < 0 || dup2(out[1], 1) < 0 || dup2(err[1], 2) < 0) report_and_exit(report[1], errno);
        close_from_3(report[1], max_fd);
        if (chdir(cwd) != 0) report_and_exit(report[1], errno);
        execve(path, argv, envp);
        report_and_exit(report[1], errno);
    }
    close(out[1]);
    close(err[1]);
    close(report[1]);
    int exit_queue = -1;
    int watch = open_exit_watch(pid, &exit_queue);
    int child_error = 0;
    ssize_t got;
    do {
        got = read(report[0], &child_error, sizeof(child_error));
    } while (got < 0 && errno == EINTR);
    close(report[0]);
    if (got == (ssize_t)sizeof(child_error) || watch != 0) {
        if (got != (ssize_t)sizeof(child_error)) {
            kill(-pid, SIGKILL);
            kill(pid, SIGKILL);
        }
        reap(pid);
        if (exit_queue >= 0) close(exit_queue);
        close(out[0]);
        close(err[0]);
        return got == (ssize_t)sizeof(child_error) ? (child_error != 0 ? child_error : ECHILD) : watch;
    }
    *out_pid = pid;
    *out_stdout = out[0];
    *out_stderr = err[0];
    *out_exit_queue = exit_queue;
    return 0;
}
#else
int belfry_command_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                         pid_t *out_pid, int *out_stdout, int *out_stderr, int *out_exit_queue) {
    if (path == NULL || argv == NULL || envp == NULL || cwd == NULL || out_pid == NULL ||
        out_stdout == NULL || out_stderr == NULL || out_exit_queue == NULL) {
        return EINVAL;
    }
    int out[2];
    int err[2];
    if (pipe(out) != 0) return errno;
    if (pipe(err) != 0) {
        int error = errno;
        close(out[0]);
        close(out[1]);
        return error;
    }
    int fds[4] = {out[0], out[1], err[0], err[1]};
    for (int i = 0; i < 4; i++) fcntl(fds[i], F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    int error = posix_spawn_file_actions_init(&actions);
    if (error != 0) {
        for (int i = 0; i < 4; i++) close(fds[i]);
        return error;
    }
    error = posix_spawnattr_init(&attributes);
    if (error != 0) {
        posix_spawn_file_actions_destroy(&actions);
        for (int i = 0; i < 4; i++) close(fds[i]);
        return error;
    }
    sigset_t defaults;
    sigfillset(&defaults);
    sigdelset(&defaults, SIGKILL);
    sigdelset(&defaults, SIGSTOP);
    sigset_t unmasked;
    sigemptyset(&unmasked);
    // CLOEXEC_DEFAULT: the child gets fds 0-2 and nothing else, whatever the host has open.
    // SETSID: its own session and process group, with no controlling terminal to prompt on.
    short flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF |
                  POSIX_SPAWN_SETSIGMASK;
    if (error == 0) error = posix_spawnattr_setflags(&attributes, flags);
    if (error == 0) error = posix_spawnattr_setsigdefault(&attributes, &defaults);
    if (error == 0) error = posix_spawnattr_setsigmask(&attributes, &unmasked);
    if (error == 0) error = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    if (error == 0) error = posix_spawn_file_actions_adddup2(&actions, out[1], 1);
    if (error == 0) error = posix_spawn_file_actions_adddup2(&actions, err[1], 2);
    if (error == 0) error = posix_spawn_file_actions_addchdir_np(&actions, cwd);
    pid_t pid = 0;
    if (error == 0) error = posix_spawn(&pid, path, &actions, &attributes, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    close(out[1]);
    close(err[1]);
    if (error != 0) {
        close(out[0]);
        close(err[0]);
        return error;
    }
    int exit_queue = -1;
    int watch = belfry_pty_watch_exit(pid, &exit_queue);
    if (watch != 0 && watch != ESRCH) {
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
        reap(pid);
        close(out[0]);
        close(err[0]);
        return watch;
    }
    *out_pid = pid;
    *out_stdout = out[0];
    *out_stderr = err[0];
    *out_exit_queue = watch == 0 ? exit_queue : -1;
    return 0;
}
#endif
