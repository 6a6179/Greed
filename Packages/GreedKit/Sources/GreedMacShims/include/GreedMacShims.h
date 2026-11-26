#ifndef GREED_MAC_SHIMS_H
#define GREED_MAC_SHIMS_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opens a utun device with a kernel-chosen unit and writes its name ("utunN") into `namebuf`.
/// Returns the descriptor (close-on-exec set), or -1 with errno set. `len` must be at least 16.
int greed_utun_open(char *namebuf, size_t len);

/// Starts `path` (argv[0] = path, no other arguments, empty environment) with fd 3 = `utun_fd`, fd 0 = the read end of
/// a new pipe, fd 1 = /dev/null and fd 2 = this process's stderr. Every other descriptor is closed in the child and the
/// child gets default signal dispositions in a new process group. On success returns 0, stores the child's pid and the
/// pipe's write end (close-on-exec) and leaves `utun_fd` open in the caller. On failure returns an errno value.
int greed_spawn_with_fd3(const char *path, int utun_fd, pid_t *out_pid, int *out_stdin_fd);

/// Reads the credentials of the process on the other end of a connected unix socket.
/// Returns 0 on success, otherwise an errno value.
int greed_peer_credentials(int fd, uid_t *out_uid, gid_t *out_gid, pid_t *out_pid);

/// 1 when `pid` holds a TCP socket in LISTEN state bound to exactly 127.0.0.1:`port` (or its v4-mapped IPv6 form),
/// 0 when it does not, -1 with errno set when the descriptors of `pid` cannot be inspected.
int greed_pid_listens_on_loopback(pid_t pid, uint16_t port);

/// Takes the socket launchd advertises under `name` in the job's plist. Returns 0 and the descriptor, or an errno value
/// (ESRCH when the process is not managed by launchd).
int greed_launch_listener_fd(const char *name, int *out_fd);

#ifdef __cplusplus
}
#endif

#endif
