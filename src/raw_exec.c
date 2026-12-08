#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

/*
 * Calls raw execve() directly (no /bin/sh fallback!) in a child process and
 * prints the exact kernel errno or exit/signal status.
 */
int main(int argc, char *argv[]) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <path> [args...]\n", argv[0]);
        return 2;
    }
    extern char **environ;
    pid_t pid = fork();
    if (pid == 0) {
        execve(argv[1], &argv[1], environ);
        int e = errno;
        fprintf(stderr, "execve(%s) failed: errno=%d (%s)\n", argv[1], e, strerror(e));
        _exit(100 + (e % 100));
    }
    int st = 0;
    waitpid(pid, &st, 0);
    if (WIFEXITED(st)) {
        printf("result: exited=%d\n", WEXITSTATUS(st));
        return WEXITSTATUS(st);
    }
    if (WIFSIGNALED(st)) {
        printf("result: signaled=%d (%s)\n", WTERMSIG(st), strsignal(WTERMSIG(st)));
        return 128 + WTERMSIG(st);
    }
    return 1;
}
