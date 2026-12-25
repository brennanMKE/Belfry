// BelfryPTYShim.c

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "BelfryPTYShim.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <libproc.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/proc_info.h>
#include <util.h>
#else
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

// MARK: - Hand-off keeper (issue 0237)
//
// Everything from keeper_run down runs in a forked child of a multithreaded process: only
// async-signal-safe calls (plus plain syscalls such as kqueue, pidfd_open and proc_pidinfo, which
// take no user-space locks), no malloc, no stdio.

#define KEEPER_MAGIC "BELFRYKP"
#define KEEPER_VERSION 1u
#define KEEPER_CHUNK 64
#define KEEPER_NAME_PREFIX "/keeper."
#define KEEPER_NAME_SUFFIX ".sock"

struct keeper_header {
    char magic[8];
    uint32_t version;
    int32_t host_pid;
    int32_t keeper_pid;
    uint32_t count;
};

struct keeper_line {
    char text[480];
    size_t used;
};

static void line_add(struct keeper_line *line, const char *text) {
    while (*text != '\0' && line->used < sizeof(line->text) - 1) line->text[line->used++] = *text++;
}

static void line_number(struct keeper_line *line, long long value) {
    char digits[24];
    int count = 0;
    unsigned long long magnitude = value < 0 ? (unsigned long long)(-value) : (unsigned long long)value;
    if (value < 0) line_add(line, "-");
    do {
        digits[count++] = (char)('0' + magnitude % 10);
        magnitude /= 10;
    } while (magnitude != 0 && count < (int)sizeof(digits));
    while (count > 0 && line->used < sizeof(line->text) - 1) line->text[line->used++] = digits[--count];
}

static uint64_t monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000u + (uint64_t)now.tv_nsec / 1000000u;
}

static int write_all(int fd, const void *buffer, size_t length) {
    const char *bytes = buffer;
    while (length > 0) {
        ssize_t written = write(fd, bytes, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return written < 0 ? errno : EPIPE;
        bytes += written;
        length -= (size_t)written;
    }
    return 0;
}

// Reads exactly `length` bytes, waiting at most `timeout_ms` for each part (-1: no limit).
// Returns 0, ETIMEDOUT, ECONNRESET at end of file, or an errno.
static int read_exactly(int fd, void *buffer, size_t length, int timeout_ms) {
    char *bytes = buffer;
    while (length > 0) {
        struct pollfd entry = {.fd = fd, .events = POLLIN, .revents = 0};
        int ready = poll(&entry, 1, timeout_ms);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) return errno;
        if (ready == 0) return ETIMEDOUT;
        ssize_t got = read(fd, bytes, length);
        if (got < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (got < 0) return errno;
        if (got == 0) return ECONNRESET;
        bytes += got;
        length -= (size_t)got;
    }
    return 0;
}

static int peer_identity(int socket_fd, uid_t *uid, pid_t *pid) {
#if defined(__APPLE__)
    gid_t gid;
    if (getpeereid(socket_fd, uid, &gid) != 0) return errno;
    socklen_t length = sizeof(*pid);
    if (getsockopt(socket_fd, SOL_LOCAL, LOCAL_PEERPID, pid, &length) != 0) return errno;
    return 0;
#else
    struct ucred credentials;
    socklen_t length = sizeof(credentials);
    if (getsockopt(socket_fd, SOL_SOCKET, SO_PEERCRED, &credentials, &length) != 0) return errno;
    *uid = credentials.uid;
    *pid = credentials.pid;
    return 0;
#endif
}

struct keeper {
    const int *fds;
    int count;
    pid_t host;
    pid_t self;
    int channel;
    int listener;
    int watch;
    unsigned int orphan_timeout_ms;
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
};

static void keeper_say(const struct keeper *keeper, const char *first, long long number, const char *second) {
    struct keeper_line line = {.used = 0};
    line_add(&line, "belfry-host hand-off keeper ");
    line_number(&line, keeper->self);
    line_add(&line, ": ");
    line_add(&line, first);
    if (second != NULL) {
        line_number(&line, number);
        line_add(&line, second);
    }
    line.text[line.used++] = '\n';
    (void)write_all(STDERR_FILENO, line.text, line.used);
}

static void keeper_say_holding(const struct keeper *keeper, const char *why) {
    struct keeper_line line = {.used = 0};
    line_add(&line, "belfry-host hand-off keeper ");
    line_number(&line, keeper->self);
    line_add(&line, ": ");
    line_add(&line, why);
    line_add(&line, "; holding ");
    line_number(&line, keeper->count - 1);
    line_add(&line, " terminals at ");
    line_add(&line, keeper->path);
    line_add(&line, " for the next belfry-host start, for up to ");
    line_number(&line, keeper->orphan_timeout_ms / 1000);
    line_add(&line, " s");
    line.text[line.used++] = '\n';
    (void)write_all(STDERR_FILENO, line.text, line.used);
}

static void keeper_exit(const struct keeper *keeper, int code) {
    unlink(keeper->path);
    _exit(code);
}

// Whether the host has exited, once: a kqueue's one-shot NOTE_EXIT is consumed when read.
static int keeper_host_gone(struct keeper *keeper, int timeout_ms) {
    if (keeper->watch < 0) {
        uint64_t until = monotonic_ms() + (uint64_t)(timeout_ms < 0 ? 0 : timeout_ms);
        for (;;) {
            if (kill(keeper->host, 0) != 0 && errno == ESRCH) return 1;
            if (monotonic_ms() >= until) return 0;
            struct timespec pause = {0, 10 * 1000 * 1000};
            nanosleep(&pause, NULL);
        }
    }
    struct pollfd entry = {.fd = keeper->watch, .events = POLLIN, .revents = 0};
    int ready;
    do {
        ready = poll(&entry, 1, timeout_ms);
    } while (ready < 0 && errno == EINTR);
    return ready == 1 && belfry_exit_watch_fired(keeper->watch);
}

static int keeper_send(const struct keeper *keeper, int connection) {
    struct keeper_header header;
    memcpy(header.magic, KEEPER_MAGIC, sizeof(header.magic));
    header.version = KEEPER_VERSION;
    header.host_pid = keeper->host;
    header.keeper_pid = keeper->self;
    header.count = (uint32_t)keeper->count;
    int error = write_all(connection, &header, sizeof(header));
    if (error != 0) return error;
    for (int sent = 0; sent < keeper->count;) {
        int chunk = keeper->count - sent < KEEPER_CHUNK ? keeper->count - sent : KEEPER_CHUNK;
        // The count and the fds' numbers (the same in the keeper as in the host: fork keeps them).
        int32_t body[1 + KEEPER_CHUNK];
        body[0] = chunk;
        for (int i = 0; i < chunk; i++) body[1 + i] = keeper->fds[sent + i];
        union {
            char buffer[CMSG_SPACE(sizeof(int) * KEEPER_CHUNK)];
            struct cmsghdr align;
        } control;
        memset(&control, 0, sizeof(control));
        // The fds ride on the count alone; the numbers follow as plain bytes, so a reader that
        // takes exactly the count with recvmsg never sees two chunks' rights at once.
        struct iovec part = {.iov_base = body, .iov_len = sizeof(int32_t)};
        struct msghdr message;
        memset(&message, 0, sizeof(message));
        message.msg_iov = &part;
        message.msg_iovlen = 1;
        message.msg_control = control.buffer;
        message.msg_controllen = (__typeof__(message.msg_controllen))CMSG_SPACE(sizeof(int) * (size_t)chunk);
        struct cmsghdr *rights = CMSG_FIRSTHDR(&message);
        rights->cmsg_level = SOL_SOCKET;
        rights->cmsg_type = SCM_RIGHTS;
        rights->cmsg_len = (__typeof__(rights->cmsg_len))CMSG_LEN(sizeof(int) * (size_t)chunk);
        memcpy(CMSG_DATA(rights), &keeper->fds[sent], sizeof(int) * (size_t)chunk);
        ssize_t written;
        do {
            written = sendmsg(connection, &message, 0);
        } while (written < 0 && errno == EINTR);
        if (written != (ssize_t)sizeof(int32_t)) return written < 0 ? errno : EPIPE;
        error = write_all(connection, &body[1], sizeof(int32_t) * (size_t)chunk);
        if (error != 0) return error;
        sent += chunk;
    }
    return 0;
}

// Takes waiting connections and closes them: someone else is already taking the fds.
static void keeper_turn_away(int listener) {
    for (;;) {
        int extra = accept(listener, NULL, NULL);
        if (extra < 0) return;
        close(extra);
    }
}

static void keeper_orphaned(struct keeper *keeper) __attribute__((noreturn));
static void keeper_orphaned(struct keeper *keeper) {
    close(keeper->channel);
    keeper->channel = -1;
    uint64_t deadline = monotonic_ms() + keeper->orphan_timeout_ms;
    for (;;) {
        uint64_t now = monotonic_ms();
        if (now >= deadline) {
            keeper_say(keeper, "no belfry-host took the terminals in time; letting go (their shells get SIGHUP)", 0, NULL);
            keeper_exit(keeper, 0);
        }
        struct pollfd entry = {.fd = keeper->listener, .events = POLLIN, .revents = 0};
        uint64_t left = deadline - now;
        int ready = poll(&entry, 1, left > 60000 ? 60000 : (int)left);
        if (ready <= 0) continue;
        int connection = accept(keeper->listener, NULL, NULL);
        if (connection < 0) continue;
        uid_t uid = (uid_t)-1;
        pid_t taker = 0;
        if (peer_identity(connection, &uid, &taker) != 0 || uid != getuid()) {
            keeper_say(keeper, "refused a connection from uid ", (long long)uid, "");
            close(connection);
            continue;
        }
        int blocking = fcntl(connection, F_GETFL);
        if (blocking >= 0) fcntl(connection, F_SETFL, blocking & ~O_NONBLOCK);
        struct timeval limit = {5, 0};
        setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof(limit));
#if defined(SO_NOSIGPIPE)
        int on = 1;
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
        if (keeper_send(keeper, connection) != 0) {
            keeper_say(keeper, "couldn't hand the terminals to pid ", taker, "; still holding them");
            close(connection);
            continue;
        }
        keeper_say(keeper, "gave the terminals to pid ", taker, "; holding them until it serves");
        for (;;) {
            struct pollfd entries[2] = {
                {.fd = connection, .events = POLLIN, .revents = 0},
                {.fd = keeper->listener, .events = POLLIN, .revents = 0},
            };
            ready = poll(entries, 2, -1);
            if (ready < 0) continue;
            if (entries[1].revents != 0) keeper_turn_away(keeper->listener);
            if (entries[0].revents == 0) continue;
            char byte = 0;
            ssize_t got;
            do {
                got = read(connection, &byte, 1);
            } while (got < 0 && errno == EINTR);
            if (got == 1 && byte == 'R') {
                keeper_say(keeper, "pid ", taker, " serves the terminals; done");
                // The socket goes before the connection closes, which tells the taker it's done.
                keeper_exit(keeper, 0);
            }
            close(connection);
            keeper_say_holding(keeper, "the belfry-host that took the terminals ended before it served");
            deadline = monotonic_ms() + keeper->orphan_timeout_ms;
            break;
        }
    }
}

// Closes fds first..last (last -1: every fd from first up).
static void close_span(int first, int last, int max_fd) {
#if !defined(__APPLE__)
    if (syscall(SYS_close_range, (unsigned int)first, last < 0 ? ~0U : (unsigned int)last, 0) == 0) return;
#endif
    int end = last < 0 || last >= max_fd ? max_fd - 1 : last;
    for (int fd = first; fd <= end; fd++) close(fd);
}

static int keeper_kept[BELFRY_KEEPER_MAX_FDS + 3];

// Leaves stdio, the fds, the channel, the socket and the watch, and closes everything else: in
// fd order, so it costs one pass however many fds are kept.
static void keeper_close_others(const struct keeper *keeper, int max_fd) {
    int count = 0;
    for (int i = 0; i < keeper->count; i++) keeper_kept[count++] = keeper->fds[i];
    keeper_kept[count++] = keeper->channel;
    keeper_kept[count++] = keeper->listener;
    if (keeper->watch >= 0) keeper_kept[count++] = keeper->watch;
    for (int i = 1; i < count; i++) {
        int value = keeper_kept[i];
        int j = i - 1;
        while (j >= 0 && keeper_kept[j] > value) {
            keeper_kept[j + 1] = keeper_kept[j];
            j--;
        }
        keeper_kept[j + 1] = value;
    }
    int next = 3;
    for (int i = 0; i < count; i++) {
        if (keeper_kept[i] < next) continue;
        if (keeper_kept[i] > next) close_span(next, keeper_kept[i] - 1, max_fd);
        next = keeper_kept[i] + 1;
    }
    close_span(next, -1, max_fd);
}

static void keeper_run(struct keeper *keeper, int host_end, int max_fd, unsigned int serve_warning_ms)
    __attribute__((noreturn));
static void keeper_run(struct keeper *keeper, int host_end, int max_fd, unsigned int serve_warning_ms) {
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    sigemptyset(&action.sa_mask);
    for (int sig = 1; sig < NSIG; sig++) {
        if (sig == SIGKILL || sig == SIGSTOP) continue;
        action.sa_handler = sig == SIGPIPE ? SIG_IGN : SIG_DFL;
        sigaction(sig, &action, NULL);
    }
    sigset_t empty;
    sigemptyset(&empty);
    sigprocmask(SIG_SETMASK, &empty, NULL);
    close(host_end);
    umask(077);
    keeper->self = getpid();

    struct {
        char tag;
        int32_t value;
    } __attribute__((packed)) report = {'E', 0};
    int watch = open_exit_watch(keeper->host, &keeper->watch);
    if (watch != 0) {
        keeper->watch = -1;
        if (watch == ESRCH) {
            report.value = ESRCH;
            (void)write_all(keeper->channel, &report, sizeof(report));
            _exit(1);
        }
    }
    size_t used = 0;
    // keeper->path holds the folder on entry; the name is added here, with this process's pid.
    while (keeper->path[used] != '\0') used++;
    struct keeper_line name = {.used = 0};
    line_add(&name, KEEPER_NAME_PREFIX);
    line_number(&name, keeper->self);
    line_add(&name, KEEPER_NAME_SUFFIX);
    if (used + name.used >= sizeof(keeper->path)) {
        report.value = ENAMETOOLONG;
        (void)write_all(keeper->channel, &report, sizeof(report));
        _exit(1);
    }
    memcpy(keeper->path + used, name.text, name.used);
    keeper->path[used + name.used] = '\0';

    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, keeper->path, used + name.used + 1);
    keeper->listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (keeper->listener < 0 || bind(keeper->listener, (struct sockaddr *)&address, sizeof(address)) != 0 ||
        chmod(keeper->path, 0600) != 0 || listen(keeper->listener, 8) != 0) {
        report.value = errno;
        unlink(keeper->path);
        (void)write_all(keeper->channel, &report, sizeof(report));
        _exit(1);
    }
    fcntl(keeper->listener, F_SETFL, fcntl(keeper->listener, F_GETFL) | O_NONBLOCK);
    report.tag = 'K';
    report.value = keeper->self;
    if (write_all(keeper->channel, &report, sizeof(report)) != 0) keeper_exit(keeper, 1);

    keeper_close_others(keeper, max_fd);

    uint64_t warn_at = monotonic_ms() + serve_warning_ms;
    int warned = 0;
    for (;;) {
        int timeout = -1;
        if (!warned) {
            uint64_t now = monotonic_ms();
            timeout = now >= warn_at ? 0 : (int)(warn_at - now > 60000 ? 60000 : warn_at - now);
        }
        if (keeper->watch < 0 && (timeout < 0 || timeout > 1000)) timeout = 1000;
        struct pollfd entries[2] = {
            {.fd = keeper->channel, .events = POLLIN, .revents = 0},
            {.fd = keeper->watch, .events = POLLIN, .revents = 0},
        };
        int ready = poll(entries, keeper->watch >= 0 ? 2 : 1, timeout);
        if (ready < 0) continue;
        if (entries[0].revents != 0) {
            char byte = 0;
            ssize_t got;
            do {
                got = read(keeper->channel, &byte, 1);
            } while (got < 0 && errno == EINTR);
            if (got == 1 && byte == 'R') keeper_exit(keeper, 0);
            if (keeper_host_gone(keeper, 2000)) {
                keeper_say_holding(keeper, "belfry-host ended before the new image served");
                keeper_orphaned(keeper);
            }
            keeper_say(keeper, "belfry-host closed the channel without a release; letting go", 0, NULL);
            keeper_exit(keeper, 0);
        }
        if (keeper->watch >= 0 ? entries[1].revents != 0 && belfry_exit_watch_fired(keeper->watch)
                               : kill(keeper->host, 0) != 0 && errno == ESRCH) {
            keeper_say_holding(keeper, "belfry-host ended before the new image served");
            keeper_orphaned(keeper);
        }
        if (!warned && monotonic_ms() >= warn_at) {
            warned = 1;
            struct keeper_line line = {.used = 0};
            line_add(&line, "belfry-host hand-off keeper ");
            line_number(&line, keeper->self);
            line_add(&line, ": the new image (pid ");
            line_number(&line, keeper->host);
            line_add(&line, ") hasn't served after ");
            line_number(&line, serve_warning_ms / 1000);
            line_add(&line, " s; holding ");
            line_number(&line, keeper->count - 1);
            line_add(&line, " terminals until it serves or ends (restart it to take them back)");
            line.text[line.used++] = '\n';
            (void)write_all(STDERR_FILENO, line.text, line.used);
        }
    }
}

int belfry_keeper_spawn(const int *fds, int count, const char *folder, unsigned int orphan_timeout_ms,
                        unsigned int serve_warning_ms, int *out_channel, pid_t *out_keeper) {
    if (fds == NULL || count < 1 || count > BELFRY_KEEPER_MAX_FDS || folder == NULL || out_channel == NULL ||
        out_keeper == NULL) {
        return EINVAL;
    }
    struct keeper keeper;
    memset(&keeper, 0, sizeof(keeper));
    size_t folder_length = strlen(folder);
    // The pid has at most 10 digits.
    if (folder_length + strlen(KEEPER_NAME_PREFIX) + 10 + strlen(KEEPER_NAME_SUFFIX) + 1 > sizeof(keeper.path)) {
        return ENAMETOOLONG;
    }
    memcpy(keeper.path, folder, folder_length + 1);
    keeper.fds = fds;
    keeper.count = count;
    keeper.host = getpid();
    keeper.listener = -1;
    keeper.watch = -1;
    keeper.orphan_timeout_ms = orphan_timeout_ms;
    int channel[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, channel) != 0) return errno;
    fcntl(channel[0], F_SETFD, FD_CLOEXEC);
    fcntl(channel[1], F_SETFD, FD_CLOEXEC);
#if defined(SO_NOSIGPIPE)
    int on = 1;
    setsockopt(channel[0], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
    keeper.channel = channel[1];
    int max_fd = open_fd_limit();

    pid_t middle = fork();
    if (middle < 0) {
        int error = errno;
        close(channel[0]);
        close(channel[1]);
        return error;
    }
    if (middle == 0) {
        // A session of its own, so launchd's kill of the job's process group misses it; then the
        // keeper is a grandchild, so this process (and the image it becomes) never reaps it.
        setsid();
        pid_t grandchild = fork();
        if (grandchild != 0) _exit(grandchild < 0 ? 1 : 0);
        keeper_run(&keeper, channel[0], max_fd, serve_warning_ms);
    }
    close(channel[1]);
    int status;
    while (waitpid(middle, &status, 0) < 0 && errno == EINTR) {}
    struct {
        char tag;
        int32_t value;
    } __attribute__((packed)) report = {0, 0};
    int error = read_exactly(channel[0], &report, sizeof(report), 5000);
    if (error == 0 && report.tag != 'K') error = report.value != 0 ? report.value : EPROTO;
    if (error == ECONNRESET) error = ECHILD;
    if (error != 0) {
        // A keeper that is still starting sees its host alive and the channel closed, and goes.
        close(channel[0]);
        return error;
    }
    *out_channel = channel[0];
    *out_keeper = report.value;
    return 0;
}

int belfry_keeper_release(int channel, unsigned int timeout_ms) {
    char release = 'R';
    int error = write_all(channel, &release, 1);
    if (error == 0) {
        char byte;
        error = read_exactly(channel, &byte, 1, (int)timeout_ms);
        if (error == ECONNRESET) error = 0;
        else if (error == 0) error = EPROTO;
    }
    close(channel);
    return error;
}

int belfry_keeper_take(const char *path, pid_t pid, unsigned int timeout_ms, int *fds, int *old_numbers,
                       int capacity, int *out_count, pid_t *out_host, int *out_connection) {
    if (path == NULL || fds == NULL || old_numbers == NULL || capacity < 1 || out_count == NULL ||
        out_host == NULL || out_connection == NULL) {
        return EINVAL;
    }
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    size_t length = strlen(path);
    if (length >= sizeof(address.sun_path)) return ENAMETOOLONG;
    memcpy(address.sun_path, path, length + 1);
    int connection = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connection < 0) return errno;
    fcntl(connection, F_SETFD, FD_CLOEXEC);
#if defined(SO_NOSIGPIPE)
    int on = 1;
    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
#endif
    int result;
    do {
        result = connect(connection, (struct sockaddr *)&address, sizeof(address));
    } while (result != 0 && errno == EINTR);
    if (result != 0) {
        int error = errno;
        close(connection);
        return error;
    }
    // A listening socket's peer is whoever called listen(), whether or not it has accepted yet.
    uid_t uid = (uid_t)-1;
    pid_t peer = 0;
    int error = peer_identity(connection, &uid, &peer);
    if (error == 0 && (uid != getuid() || peer != pid)) error = EPERM;
    struct keeper_header header;
    memset(&header, 0, sizeof(header));
    if (error == 0) {
        error = read_exactly(connection, &header, sizeof(header), (int)timeout_ms);
        if (error == ETIMEDOUT) error = EBUSY;
    }
    if (error == 0 && (memcmp(header.magic, KEEPER_MAGIC, sizeof(header.magic)) != 0 ||
                       header.version != KEEPER_VERSION || header.keeper_pid != pid || header.count < 1 ||
                       header.count > (uint32_t)capacity)) {
        error = EPROTO;
    }
    int received = 0;
    while (error == 0 && received < (int)header.count) {
        struct pollfd entry = {.fd = connection, .events = POLLIN, .revents = 0};
        int ready = poll(&entry, 1, (int)timeout_ms);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) {
            error = ready == 0 ? ETIMEDOUT : errno;
            break;
        }
        int32_t chunk = 0;
        union {
            char buffer[CMSG_SPACE(sizeof(int) * KEEPER_CHUNK)];
            struct cmsghdr align;
        } control;
        struct iovec part = {.iov_base = &chunk, .iov_len = sizeof(chunk)};
        struct msghdr message;
        memset(&message, 0, sizeof(message));
        message.msg_iov = &part;
        message.msg_iovlen = 1;
        message.msg_control = control.buffer;
        message.msg_controllen = sizeof(control.buffer);
        ssize_t got;
#if defined(MSG_CMSG_CLOEXEC)
        int flags = MSG_CMSG_CLOEXEC;
#else
        int flags = 0;
#endif
        do {
            got = recvmsg(connection, &message, flags);
        } while (got < 0 && errno == EINTR);
        int arrived = 0;
        for (struct cmsghdr *rights = CMSG_FIRSTHDR(&message); rights != NULL; rights = CMSG_NXTHDR(&message, rights)) {
            if (rights->cmsg_level != SOL_SOCKET || rights->cmsg_type != SCM_RIGHTS) continue;
            int n = (int)((rights->cmsg_len - CMSG_LEN(0)) / sizeof(int));
            for (int i = 0; i < n; i++) {
                int fd;
                memcpy(&fd, CMSG_DATA(rights) + sizeof(int) * (size_t)i, sizeof(int));
                fcntl(fd, F_SETFD, FD_CLOEXEC);
                if (received + arrived < capacity) {
                    fds[received + arrived] = fd;
                    arrived++;
                } else {
                    close(fd);
                }
            }
        }
        received += arrived;
        if (got <= 0) {
            error = got == 0 ? ECONNRESET : errno;
            break;
        }
        if (got != (ssize_t)sizeof(chunk)) {
            error = read_exactly(connection, (char *)&chunk + got, sizeof(chunk) - (size_t)got, (int)timeout_ms);
            if (error != 0) break;
        }
        if ((message.msg_flags & MSG_CTRUNC) != 0 || chunk != arrived) {
            error = EPROTO;
            break;
        }
        error = read_exactly(connection, &old_numbers[received - arrived], sizeof(int32_t) * (size_t)arrived,
                             (int)timeout_ms);
    }
    if (error != 0) {
        for (int i = 0; i < received; i++) close(fds[i]);
        close(connection);
        return error;
    }
    *out_count = received;
    *out_host = header.host_pid;
    *out_connection = connection;
    return 0;
}

int belfry_pty_session_leader(int master, pid_t pid) {
    if (pid <= 0) return ESRCH;
#if defined(__APPLE__)
    char name[128];
    memset(name, 0, sizeof(name));
    if (ioctl(master, TIOCPTYGNAME, name) != 0) return errno;
    struct stat terminal;
    if (stat(name, &terminal) != 0) return errno;
    struct proc_bsdinfo info;
    errno = 0;
    int size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info));
    if (size != (int)sizeof(info)) {
        if (kill(pid, 0) != 0 && errno == ESRCH) return ESRCH;
        return errno != 0 ? errno : EPERM;
    }
    if (info.pbi_uid != getuid()) return EPERM;
    if ((info.pbi_flags & PROC_FLAG_SLEADER) == 0 || (dev_t)info.e_tdev != terminal.st_rdev) return EPERM;
    return 0;
#else
    pid_t session = 0;
    int asked = ioctl(master, TIOCGSID, &session) == 0 ? 0 : errno;
    int alive = kill(pid, 0) == 0;
    if (!alive && errno == ESRCH) return ESRCH;
    if (asked != 0) return asked == ENOTTY ? EPERM : asked;
    // A session id isn't given to another process while the session lasts, so a live `pid` that
    // leads this PTY's session is the shell that was spawned on it.
    return session == pid && alive ? 0 : EPERM;
#endif
}
