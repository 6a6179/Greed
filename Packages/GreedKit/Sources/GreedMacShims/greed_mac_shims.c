#include <TargetConditionals.h>

#if TARGET_OS_OSX

#include "GreedMacShims.h"

#include <errno.h>
#include <fcntl.h>
#include <launch.h>
#include <libproc.h>
#include <net/if.h>
#include <net/if_utun.h>
#include <netinet/in.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/proc_info.h>
#include <sys/socket.h>
#include <sys/sys_domain.h>
#include <sys/un.h>
#include <unistd.h>

int greed_utun_open(char *namebuf, size_t len) {
    if (namebuf == NULL || len < IFNAMSIZ) {
        errno = EINVAL;
        return -1;
    }

    int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (fd < 0) {
        return -1;
    }

    struct ctl_info info;
    memset(&info, 0, sizeof(info));
    strlcpy(info.ctl_name, UTUN_CONTROL_NAME, sizeof(info.ctl_name));
    if (ioctl(fd, CTLIOCGINFO, &info) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }

    struct sockaddr_ctl sc;
    memset(&sc, 0, sizeof(sc));
    sc.sc_len = sizeof(sc);
    sc.sc_family = AF_SYSTEM;
    sc.ss_sysaddr = AF_SYS_CONTROL;
    sc.sc_id = info.ctl_id;
    sc.sc_unit = 0; /* the kernel picks a free unit */
    if (connect(fd, (struct sockaddr *)&sc, sizeof(sc)) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }

    socklen_t optlen = (socklen_t)len;
    if (getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, namebuf, &optlen) < 0 || optlen == 0 || optlen > len) {
        int saved = errno != 0 ? errno : EPROTO;
        close(fd);
        errno = saved;
        return -1;
    }
    namebuf[len - 1] = '\0';

    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

/* Parent-side copies above 9 keep the child's fd 0..3 mappings from clobbering each other. */
static int dup_high(int fd) {
    return fcntl(fd, F_DUPFD_CLOEXEC, 10);
}

int greed_spawn_with_fd3(const char *path, int utun_fd, pid_t *out_pid, int *out_stdin_fd) {
    if (path == NULL || out_pid == NULL || out_stdin_fd == NULL || utun_fd < 0) {
        return EINVAL;
    }

    int pipefds[2] = {-1, -1};
    if (pipe(pipefds) < 0) {
        return errno;
    }
    int rc = 0;
    int read_hi = -1, write_hi = -1, utun_hi = -1;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    int have_actions = 0, have_attr = 0;

    read_hi = dup_high(pipefds[0]);
    write_hi = dup_high(pipefds[1]);
    utun_hi = dup_high(utun_fd);
    close(pipefds[0]);
    close(pipefds[1]);
    if (read_hi < 0 || write_hi < 0 || utun_hi < 0) {
        rc = errno != 0 ? errno : EMFILE;
        goto out;
    }
    /* A write after the engine has exited must fail with EPIPE, not deliver SIGPIPE to the root daemon. */
    if (fcntl(write_hi, F_SETNOSIGPIPE, 1) < 0) {
        rc = errno;
        goto out;
    }

    if ((rc = posix_spawn_file_actions_init(&actions)) != 0) goto out;
    have_actions = 1;
    if ((rc = posix_spawnattr_init(&attr)) != 0) goto out;
    have_attr = 1;

    if ((rc = posix_spawn_file_actions_adddup2(&actions, read_hi, 0)) != 0) goto out;
    if ((rc = posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)) != 0) goto out;
    if ((rc = posix_spawn_file_actions_addinherit_np(&actions, 2)) != 0) goto out;
    if ((rc = posix_spawn_file_actions_adddup2(&actions, utun_hi, 3)) != 0) goto out;

    sigset_t defaults, none;
    sigfillset(&defaults);
    sigemptyset(&none);
    if ((rc = posix_spawnattr_setsigdefault(&attr, &defaults)) != 0) goto out;
    if ((rc = posix_spawnattr_setsigmask(&attr, &none)) != 0) goto out;
    if ((rc = posix_spawnattr_setpgroup(&attr, 0)) != 0) goto out;
    short flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP;
    if ((rc = posix_spawnattr_setflags(&attr, flags)) != 0) goto out;

    char *argv[] = {(char *)path, NULL};
    char *envp[] = {NULL};
    pid_t pid = 0;
    if ((rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)) != 0) goto out;

    *out_pid = pid;
    *out_stdin_fd = write_hi;
    write_hi = -1;

out:
    if (have_actions) posix_spawn_file_actions_destroy(&actions);
    if (have_attr) posix_spawnattr_destroy(&attr);
    if (read_hi >= 0) close(read_hi);
    if (write_hi >= 0) close(write_hi);
    if (utun_hi >= 0) close(utun_hi);
    return rc;
}

int greed_peer_credentials(int fd, uid_t *out_uid, gid_t *out_gid, pid_t *out_pid) {
    if (out_uid == NULL || out_gid == NULL || out_pid == NULL) {
        return EINVAL;
    }
    uid_t uid = 0;
    gid_t gid = 0;
    if (getpeereid(fd, &uid, &gid) != 0) {
        return errno;
    }
    pid_t pid = 0;
    socklen_t len = sizeof(pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) != 0) {
        return errno;
    }
    *out_uid = uid;
    *out_gid = gid;
    *out_pid = pid;
    return 0;
}

int greed_pid_listens_on_loopback(pid_t pid, uint16_t port) {
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0) {
        if (errno == 0) errno = ESRCH;
        return -1;
    }
    /* The table can grow between the size query and the read; leave room. */
    size_t capacity = (size_t)bytes + 32 * sizeof(struct proc_fdinfo);
    struct proc_fdinfo *fds = malloc(capacity);
    if (fds == NULL) {
        errno = ENOMEM;
        return -1;
    }
    bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, (int)capacity);
    if (bytes <= 0) {
        int saved = errno != 0 ? errno : ESRCH;
        free(fds);
        errno = saved;
        return -1;
    }

    int found = 0;
    size_t count = (size_t)bytes / sizeof(struct proc_fdinfo);
    uint16_t want_port = htons(port);
    for (size_t i = 0; i < count && !found; i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        struct socket_fdinfo info;
        int got = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &info, (int)sizeof(info));
        if (got != (int)sizeof(info)) continue;
        if (info.psi.soi_kind != SOCKINFO_TCP) continue;
        const struct tcp_sockinfo *tcp = &info.psi.soi_proto.pri_tcp;
        if (tcp->tcpsi_state != TSI_S_LISTEN) continue;
        const struct in_sockinfo *in = &tcp->tcpsi_ini;
        if ((uint16_t)in->insi_lport != want_port) continue;

        if (in->insi_vflag & INI_IPV4) {
            if (in->insi_laddr.ina_46.i46a_addr4.s_addr == htonl(INADDR_LOOPBACK)) found = 1;
        } else if (in->insi_vflag & INI_IPV6) {
            const uint8_t *a = (const uint8_t *)&in->insi_laddr.ina_6;
            static const uint8_t mapped_loopback[16] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1};
            if (memcmp(a, mapped_loopback, 16) == 0) found = 1;
        }
    }
    free(fds);
    return found;
}

int greed_launch_listener_fd(const char *name, int *out_fd) {
    if (name == NULL || out_fd == NULL) {
        return EINVAL;
    }
    int *fds = NULL;
    size_t count = 0;
    int rc = launch_activate_socket(name, &fds, &count);
    if (rc != 0) {
        return rc;
    }
    if (count == 0 || fds == NULL) {
        free(fds);
        return ENOENT;
    }
    for (size_t i = 1; i < count; i++) {
        close(fds[i]);
    }
    *out_fd = fds[0];
    free(fds);
    return 0;
}

#endif
