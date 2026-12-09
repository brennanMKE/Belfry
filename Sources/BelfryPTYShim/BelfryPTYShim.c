// BelfryPTYShim.c

#include "BelfryPTYShim.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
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
