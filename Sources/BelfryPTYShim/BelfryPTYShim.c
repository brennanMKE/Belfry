// BelfryPTYShim.c

#include "BelfryPTYShim.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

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
    int exit_queue = kqueue();
    if (exit_queue < 0) {
        return errno;
    }
    fcntl(exit_queue, F_SETFD, FD_CLOEXEC);
    // [0] is the parent's, [1] the child's. The child waits for EOF on it before exec, and
    // reports an exec failure on it. A socket rather than a pipe, because shutdown() releases the
    // child even if a concurrent fork has inherited a copy of the parent's end.
    int handshake[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, handshake) != 0) {
        int error = errno;
        close(exit_queue);
        return error;
    }
    fcntl(handshake[0], F_SETFD, FD_CLOEXEC);
    fcntl(handshake[1], F_SETFD, FD_CLOEXEC);

    // Before fork: getdtablesize is not async-signal-safe.
    int max_fd = getdtablesize();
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
        close(exit_queue);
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
        for (int fd = 3; fd < max_fd; fd++) {
            if (fd != handshake[1]) close(fd);
        }
        // Wait until the parent watches for our exit, so it can never miss it.
        char go;
        ssize_t got;
        do {
            got = read(handshake[1], &go, 1);
        } while (got < 0 && errno == EINTR);
        if (cwd == NULL || chdir(cwd) != 0) {
            if (chdir("/") != 0) report_and_exit(handshake[1], errno);
        }
        execve(path, argv, envp);
        report_and_exit(handshake[1], errno);
    }

    close(handshake[1]);
    fcntl(master, F_SETFD, FD_CLOEXEC);
    struct kevent change;
    EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(exit_queue, &change, 1, NULL, 0, NULL) != 0) {
        // Only if the child is already gone, which it can't be by itself.
        int error = errno;
        kill(pid, SIGKILL);
        close(handshake[0]);
        reap(pid);
        close(master);
        close(exit_queue);
        return error;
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

int belfry_pty_watch_exit(pid_t pid, int *out_exit_queue) {
    if (out_exit_queue == NULL) return EINVAL;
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
    *out_exit_queue = exit_queue;
    return 0;
}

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
