#include "ccurl.h"
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>
#include <fcntl.h>
#include <signal.h>

// Swift can't call fork, so starting a program on a terminal lives here.
int cc_spawn_pty(const char *path, char *const argv[], char *const envp[], int columns, int rows, int *pid) {
    struct winsize size = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)columns };
    int master = -1;
    pid_t child = forkpty(&master, NULL, NULL, &size);
    if (child < 0) return -1;
    if (child == 0) {
        for (int s = 1; s < 32; s++) signal(s, SIG_DFL);
        sigset_t none; sigemptyset(&none); sigprocmask(SIG_SETMASK, &none, NULL);
        for (int fd = 3; fd < 256; fd++) close(fd);
        execve(path, argv, envp);
        _exit(127);
    }
    fcntl(master, F_SETFD, FD_CLOEXEC);
    *pid = child;
    return master;
}
void cc_resize_pty(int fd, int columns, int rows) {
    struct winsize size = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)columns };
    ioctl(fd, TIOCSWINSZ, &size);
}
