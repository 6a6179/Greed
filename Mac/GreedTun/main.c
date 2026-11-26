/*
 * greed-tun: runs the hev-socks5-tunnel engine on a tun file descriptor that
 * its parent (greedd) created and handed over as fd 3.
 *
 * Contract (BUILD-CONTRACT-2.md, "greed-tun contract"):
 *   argv   none. fd 3 is the tun device, stdin is a pipe from the parent.
 *   root   if started as root, drop to nobody BEFORE reading anything from stdin.
 *   stdin  4-byte big-endian length (1..65536), then that many bytes of YAML.
 *   EOF    on stdin stops the engine; _exit(0) if it has not returned after 2 s.
 *
 * Exit status: 0 engine stopped, 1 engine failed, 64 bad stdin or arguments,
 * 65 fd 3 is not a datagram socket, 70 privilege drop failed.
 */

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "hev-main.h"

enum {
    TUN_FD = 3,
    CONFIG_MAX = 64 * 1024,
    CONFIG_READ_TIMEOUT_MS = 10000,
    ENGINE_STOP_GRACE_S = 2,
    NOFILE_LIMIT = 16384,
    EXIT_BAD_INPUT = 64,
    EXIT_BAD_FD = 65,
    EXIT_PRIVDROP = 70,
};

#define NOBODY ((uid_t)-2)

static void
fail(int status, const char *what)
{
    fprintf(stderr, "greed-tun: %s\n", what);
    exit(status);
}

/* The parent may have leaked descriptors into us; the engine needs none of them. */
static void
close_stray_fds(void)
{
    int max = getdtablesize();
    if (max > 65536)
        max = 65536;
    for (int fd = TUN_FD + 1; fd < max; fd++)
        close(fd);
}

static void
drop_privileges(void)
{
    /* Lowering the hard limit sticks: an unprivileged process cannot raise it again. */
    struct rlimit nofile = { NOFILE_LIMIT, NOFILE_LIMIT };
    struct rlimit nocore = { 0, 0 };

    if (setrlimit(RLIMIT_NOFILE, &nofile) != 0 || setrlimit(RLIMIT_CORE, &nocore) != 0)
        fail(EXIT_PRIVDROP, "setrlimit failed");
    if (setgroups(0, NULL) != 0)
        fail(EXIT_PRIVDROP, "setgroups failed");
    if (setgid(NOBODY) != 0)
        fail(EXIT_PRIVDROP, "setgid failed");
    if (setuid(NOBODY) != 0)
        fail(EXIT_PRIVDROP, "setuid failed");

    if (geteuid() == 0 || getuid() == 0 || getegid() == 0 || getgid() == 0)
        fail(EXIT_PRIVDROP, "still root after privilege drop");
    if (setuid(0) == 0 || seteuid(0) == 0)
        fail(EXIT_PRIVDROP, "root can be regained after privilege drop");
}

static void
require_tun_fd(void)
{
    struct stat st;
    int type = 0;
    socklen_t len = sizeof(type);

    if (fstat(TUN_FD, &st) != 0 || !S_ISSOCK(st.st_mode))
        fail(EXIT_BAD_FD, "fd 3 is not a socket");
    if (getsockopt(TUN_FD, SOL_SOCKET, SO_TYPE, &type, &len) != 0 || type != SOCK_DGRAM)
        fail(EXIT_BAD_FD, "fd 3 is not a datagram socket");
}

/* Reads exactly n bytes from stdin within a shared deadline. */
static void
read_exact(void *buf, size_t n, struct timespec *deadline)
{
    uint8_t *p = buf;

    while (n > 0) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        long left_ms = (deadline->tv_sec - now.tv_sec) * 1000
                       + (deadline->tv_nsec - now.tv_nsec) / 1000000;
        if (left_ms <= 0)
            fail(EXIT_BAD_INPUT, "timed out reading config from stdin");

        struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN };
        int ready = poll(&pfd, 1, (int)left_ms);
        if (ready < 0 && errno == EINTR)
            continue;
        if (ready <= 0)
            fail(EXIT_BAD_INPUT, ready == 0 ? "timed out reading config from stdin"
                                            : "poll on stdin failed");

        ssize_t got = read(STDIN_FILENO, p, n);
        if (got < 0 && errno == EINTR)
            continue;
        if (got <= 0)
            fail(EXIT_BAD_INPUT, "stdin closed before the config was complete");
        p += got;
        n -= (size_t)got;
    }
}

/* Parent death or a deliberate close of the pipe must always stop the engine. */
static void *
watch_stdin(void *unused)
{
    char sink[256];
    (void)unused;

    for (;;) {
        ssize_t got = read(STDIN_FILENO, sink, sizeof(sink));
        if (got < 0 && errno == EINTR)
            continue;
        if (got <= 0)
            break;
    }

    hev_socks5_tunnel_quit();
    struct timespec grace = { ENGINE_STOP_GRACE_S, 0 };
    while (nanosleep(&grace, &grace) != 0 && errno == EINTR)
        ;
    _exit(0);
}

int
main(int argc, char **argv)
{
    (void)argv;
    if (argc != 1)
        fail(EXIT_BAD_INPUT, "takes no arguments: fd 3 is the tun, stdin carries the config");

    close_stray_fds();
    if (geteuid() == 0)
        drop_privileges();
    require_tun_fd();

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += CONFIG_READ_TIMEOUT_MS / 1000;

    uint8_t header[4];
    read_exact(header, sizeof(header), &deadline);
    uint32_t len = ((uint32_t)header[0] << 24) | ((uint32_t)header[1] << 16)
                   | ((uint32_t)header[2] << 8) | header[3];
    if (len == 0 || len > CONFIG_MAX)
        fail(EXIT_BAD_INPUT, "config length out of range");

    unsigned char *config = malloc(len);
    if (config == NULL)
        fail(EXIT_BAD_INPUT, "out of memory");
    read_exact(config, len, &deadline);

    pthread_t watcher;
    if (pthread_create(&watcher, NULL, watch_stdin, NULL) != 0)
        fail(EXIT_BAD_INPUT, "could not start the stdin watcher");
    pthread_detach(watcher);

    int result = hev_socks5_tunnel_main_from_str(config, len, TUN_FD);
    return result == 0 ? 0 : 1;
}
