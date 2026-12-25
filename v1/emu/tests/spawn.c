/* SPDX-License-Identifier: Apache-2.0 */
/* Starting other programs: posix_spawn, system, popen, fork + exit, fork + exec. */
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    pid_t pid;
    char *av[] = { "echo", "spawned", NULL };
    int st = 0;
    int e = posix_spawn(&pid, "/bin/echo", NULL, NULL, av, environ);
    if (e == 0) waitpid(pid, &st, 0);
    printf("posix_spawn: %d, exit %d\n", e, WEXITSTATUS(st));
    int r = system("echo from system; exit 3");
    printf("system: %d\n", WEXITSTATUS(r));
    FILE *p = popen("echo from popen", "r");
    char line[64] = "";
    if (p) { fgets(line, sizeof line, p); printf("popen: %s", line); printf("pclose: %d\n", pclose(p)); }
    pid = fork();
    if (pid == 0) _exit(7);
    waitpid(pid, &st, 0);
    printf("fork: child exit %d\n", WEXITSTATUS(st));
    pid = fork();
    if (pid == 0) { execl("/bin/echo", "echo", "exec in a child", (char *)NULL); _exit(99); }
    waitpid(pid, &st, 0);
    printf("fork+exec: exit %d\n", WEXITSTATUS(st));
    return 0;
}
