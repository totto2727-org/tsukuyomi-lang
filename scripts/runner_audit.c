// macOS only. Observe native runner calls separately from compiler subprocesses.
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int audit_fd = -1;

static void record(const char *event) {
    if (audit_fd < 0) return;
    int saved = errno;
    char line[128];
    int n = snprintf(line, sizeof line, "%d %s\n", getpid(), event);
    if (n < 0 || n >= (int)sizeof line || write(audit_fd, line, n) != n) _exit(125);
    errno = saved;
}

__attribute__((constructor)) static void start(void) {
    const char *name = getprogname();
    if (!name || strncmp(name, "tky_test_runner", 15)) return;
    const char *path = getenv("TKY_RUNNER_AUDIT");
    if (!path || (audit_fd = open(path, O_WRONLY|O_CREAT|O_APPEND|O_CLOEXEC, 0600)) < 0)
        _exit(125);
    record("start");
}

#define WATCH(fn, params, args) \
    static int audit_##fn params { record(#fn); return fn args; } \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *hook, *original; } hook_##fn = {audit_##fn, fn}

#define SPAWN(fn) WATCH(fn, (pid_t *p, const char *file, const posix_spawn_file_actions_t *actions, \
    const posix_spawnattr_t *attrs, char *const argv[], char *const env[]), \
    (p, file, actions, attrs, argv, env))
SPAWN(posix_spawnp);
SPAWN(posix_spawn);
WATCH(execve, (const char *file, char *const argv[], char *const env[]), (file, argv, env));
WATCH(system, (const char *cmd), (cmd));
WATCH(socket, (int family, int type, int protocol), (family, type, protocol));
WATCH(connect, (int fd, const struct sockaddr *address, socklen_t len), (fd, address, len));
WATCH(getaddrinfo, (const char *host, const char *service, const struct addrinfo *hints,
                    struct addrinfo **result), (host, service, hints, result));
