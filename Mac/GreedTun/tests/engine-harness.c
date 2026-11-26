/*
 * Unprivileged harness for greed-tun. A SOCK_DGRAM socketpair stands in for the utun device: hev reads and
 * writes one IP packet per datagram, each prefixed with a 4-byte address-family word (hev-tunnel.h,
 * HEV_TUNNEL_GENERIC_HEAD on macOS). The SOCKS5 server is a fake on 127.0.0.1.
 *
 * usage: engine-harness <greed-tun> <engine-config-template>
 */

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static int failures;

static void
check(int ok, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    printf("%s - ", ok ? "ok" : "FAIL");
    vprintf(fmt, ap);
    printf("\n");
    fflush(stdout);
    va_end(ap);
    if (!ok)
        failures++;
}

static long
now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* ---------------------------------------------------------------- fake SOCKS5 server */

enum reply_mode { REPLY_OK, REPLY_NOT_SUPPORTED };

struct seen {
    int cmd;
    int atyp;
    char host[256];
    uint8_t ip[4];
    int port;
    int done;
};

static struct seen seen[8];
static int seen_count;
static enum reply_mode server_mode = REPLY_OK;
static pthread_mutex_t seen_lock = PTHREAD_MUTEX_INITIALIZER;
static int listen_fd = -1;

static int
read_full(int fd, void *buf, size_t n)
{
    uint8_t *p = buf;
    while (n > 0) {
        ssize_t got = read(fd, p, n);
        if (got < 0 && errno == EINTR)
            continue;
        if (got <= 0)
            return -1;
        p += got;
        n -= (size_t)got;
    }
    return 0;
}

static void *
serve_one(void *arg)
{
    int fd = (int)(intptr_t)arg;
    uint8_t b[300];
    struct seen s;
    memset(&s, 0, sizeof(s));

    /* greeting: VER NMETHODS METHODS... */
    if (read_full(fd, b, 2) != 0 || b[0] != 5 || read_full(fd, b + 2, b[1]) != 0)
        goto out;
    const uint8_t no_auth[2] = { 5, 0 };
    if (write(fd, no_auth, 2) != 2)
        goto out;

    /* request: VER CMD RSV ATYP ADDR PORT */
    if (read_full(fd, b, 4) != 0 || b[0] != 5)
        goto out;
    s.cmd = b[1];
    s.atyp = b[3];
    if (s.atyp == 3) {
        if (read_full(fd, b, 1) != 0 || read_full(fd, s.host, b[0]) != 0)
            goto out;
        s.host[b[0]] = 0;
    } else if (s.atyp == 1) {
        if (read_full(fd, s.ip, 4) != 0)
            goto out;
    } else if (s.atyp == 4) {
        uint8_t skip[16];
        if (read_full(fd, skip, 16) != 0)
            goto out;
    }
    uint8_t port[2];
    if (read_full(fd, port, 2) != 0)
        goto out;
    s.port = (port[0] << 8) | port[1];

    pthread_mutex_lock(&seen_lock);
    enum reply_mode mode = server_mode;
    s.done = 1;
    if (seen_count < 8)
        seen[seen_count++] = s;
    pthread_mutex_unlock(&seen_lock);

    if (mode == REPLY_NOT_SUPPORTED) {
        const uint8_t rep[10] = { 5, 7, 0, 1, 0, 0, 0, 0, 0, 0 };
        (void)!write(fd, rep, sizeof(rep));
        goto out;
    }
    const uint8_t rep[10] = { 5, 0, 0, 1, 0, 0, 0, 0, 0, 0 };
    if (write(fd, rep, sizeof(rep)) != sizeof(rep))
        goto out;
    (void)!write(fd, "pong", 4);
    /* hold the connection so the engine sees an established session, until the peer goes away */
    while (read(fd, b, sizeof(b)) > 0)
        ;
out:
    close(fd);
    return NULL;
}

static void *
accept_loop(void *unused)
{
    (void)unused;
    for (;;) {
        int fd = accept(listen_fd, NULL, NULL);
        if (fd < 0)
            return NULL;
        pthread_t t;
        if (pthread_create(&t, NULL, serve_one, (void *)(intptr_t)fd) == 0)
            pthread_detach(t);
        else
            close(fd);
    }
}

static int
start_fake_socks(void)
{
    struct sockaddr_in sin = { .sin_len = sizeof(sin), .sin_family = AF_INET };
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0 || bind(listen_fd, (struct sockaddr *)&sin, sizeof(sin)) != 0
        || listen(listen_fd, 8) != 0)
        return -1;
    socklen_t len = sizeof(sin);
    getsockname(listen_fd, (struct sockaddr *)&sin, &len);
    pthread_t t;
    if (pthread_create(&t, NULL, accept_loop, NULL) != 0)
        return -1;
    pthread_detach(t);
    return ntohs(sin.sin_port);
}

static int
wait_seen(int index, int timeout_ms, struct seen *out)
{
    long deadline = now_ms() + timeout_ms;
    while (now_ms() < deadline) {
        pthread_mutex_lock(&seen_lock);
        int have = seen_count > index;
        if (have)
            *out = seen[index];
        pthread_mutex_unlock(&seen_lock);
        if (have)
            return 0;
        usleep(10000);
    }
    return -1;
}

/* ---------------------------------------------------------------- packet building and parsing */

static uint32_t
csum_add(uint32_t sum, const void *data, size_t len)
{
    const uint8_t *p = data;
    while (len > 1) {
        sum += (uint32_t)((p[0] << 8) | p[1]);
        p += 2;
        len -= 2;
    }
    if (len)
        sum += (uint32_t)(p[0] << 8);
    return sum;
}

static uint16_t
csum_fold(uint32_t sum)
{
    while (sum >> 16)
        sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)~sum;
}

static void
put16(uint8_t *p, uint16_t v)
{
    p[0] = v >> 8;
    p[1] = v;
}

static void
put32(uint8_t *p, uint32_t v)
{
    p[0] = v >> 24;
    p[1] = v >> 16;
    p[2] = v >> 8;
    p[3] = v;
}

static uint32_t
get32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static uint16_t
get16(const uint8_t *p)
{
    return (uint16_t)((p[0] << 8) | p[1]);
}

/* Builds [AF word][IPv4 header][payload] where payload already holds the transport header. */
static size_t
build_ipv4(uint8_t *out, uint8_t proto, uint32_t src, uint32_t dst, const uint8_t *transport, size_t tlen)
{
    static uint16_t ident = 1;
    uint8_t *ip = out + 4;
    put32(out, AF_INET);
    ip[0] = 0x45;
    ip[1] = 0;
    put16(ip + 2, (uint16_t)(20 + tlen));
    put16(ip + 4, ident++);
    put16(ip + 6, 0x4000);
    ip[8] = 64;
    ip[9] = proto;
    put16(ip + 10, 0);
    put32(ip + 12, src);
    put32(ip + 16, dst);
    put16(ip + 10, csum_fold(csum_add(0, ip, 20)));
    memcpy(ip + 20, transport, tlen);

    uint8_t pseudo[12];
    put32(pseudo, src);
    put32(pseudo + 4, dst);
    pseudo[8] = 0;
    pseudo[9] = proto;
    put16(pseudo + 10, (uint16_t)tlen);
    uint32_t sum = csum_add(csum_add(0, pseudo, 12), ip + 20, tlen);
    uint16_t cs = csum_fold(sum);
    if (proto == IPPROTO_UDP && cs == 0)
        cs = 0xffff;
    put16(ip + 20 + (proto == IPPROTO_TCP ? 16 : 6), cs);
    return 4 + 20 + tlen;
}

static size_t
build_tcp(uint8_t *out, uint32_t src, uint32_t dst, uint16_t sport, uint16_t dport, uint32_t seq, uint32_t ack,
          uint8_t flags, int mss_option, const void *payload, size_t plen)
{
    uint8_t t[1500];
    size_t hlen = mss_option ? 24 : 20;
    memset(t, 0, hlen);
    put16(t, sport);
    put16(t + 2, dport);
    put32(t + 4, seq);
    put32(t + 8, ack);
    t[12] = (uint8_t)((hlen / 4) << 4);
    t[13] = flags;
    put16(t + 14, 65535);
    if (mss_option) {
        t[20] = 2;
        t[21] = 4;
        put16(t + 22, 1400);
    }
    if (plen)
        memcpy(t + hlen, payload, plen);
    return build_ipv4(out, IPPROTO_TCP, src, dst, t, hlen + plen);
}

static size_t
build_dns_query(uint8_t *out, uint32_t src, uint32_t dst, const char *name, uint16_t qtype)
{
    uint8_t t[512];
    uint8_t *d = t + 8;
    put16(d, 0x1234);
    put16(d + 2, 0x0100);
    put16(d + 4, 1);
    put16(d + 6, 0);
    put16(d + 8, 0);
    put16(d + 10, 0);
    uint8_t *q = d + 12;
    const char *p = name;
    while (*p) {
        const char *dot = strchr(p, '.');
        size_t n = dot ? (size_t)(dot - p) : strlen(p);
        *q++ = (uint8_t)n;
        memcpy(q, p, n);
        q += n;
        p += n + (dot ? 1 : 0);
    }
    *q++ = 0;
    put16(q, qtype);
    put16(q + 2, 1);
    q += 4;
    size_t dlen = (size_t)(q - d);
    put16(t, 40000);
    put16(t + 2, 53);
    put16(t + 4, (uint16_t)(8 + dlen));
    put16(t + 6, 0);
    return build_ipv4(out, IPPROTO_UDP, src, dst, t, 8 + dlen);
}

struct pkt {
    uint8_t buf[2048];
    ssize_t len;
    const uint8_t *ip;
    int proto;
    uint32_t src, dst;
    const uint8_t *l4;
    size_t l4len;
};

/* Reads one datagram from the tun peer; returns 0 when it parses as IPv4. */
static int
recv_pkt(int fd, struct pkt *p, int timeout_ms)
{
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    if (poll(&pfd, 1, timeout_ms) <= 0)
        return -1;
    p->len = recv(fd, p->buf, sizeof(p->buf), 0);
    if (p->len < 24 || get32(p->buf) != AF_INET)
        return -2;
    p->ip = p->buf + 4;
    size_t ihl = (size_t)(p->ip[0] & 0xf) * 4;
    p->proto = p->ip[9];
    p->src = get32(p->ip + 12);
    p->dst = get32(p->ip + 16);
    p->l4 = p->ip + ihl;
    p->l4len = (size_t)p->len - 4 - ihl;
    return 0;
}

/* Waits for the first packet that satisfies `want`, discarding the rest. */
static int
recv_until(int fd, struct pkt *p, int timeout_ms, int (*want)(const struct pkt *, void *), void *ctx)
{
    long deadline = now_ms() + timeout_ms;
    for (;;) {
        long left = deadline - now_ms();
        if (left <= 0)
            return -1;
        if (recv_pkt(fd, p, (int)left) == 0 && want(p, ctx))
            return 0;
    }
}

/* ---------------------------------------------------------------- the engine process */

static pid_t child = -1;
static int tun_peer = -1;
static int child_stdin = -1;

static void
kill_child(void)
{
    if (child > 0) {
        kill(child, SIGKILL);
        waitpid(child, NULL, 0);
        child = -1;
    }
}

static int
spawn_engine(const char *path, int tun_end, int with_stdin_pipe, pid_t *pid, int *stdin_write)
{
    int pipefd[2] = { -1, -1 };
    if (with_stdin_pipe && pipe(pipefd) != 0)
        return -1;

    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    if (with_stdin_pipe)
        posix_spawn_file_actions_adddup2(&fa, pipefd[0], 0);
    else
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", 0, 0);
    posix_spawn_file_actions_addinherit_np(&fa, 1);
    posix_spawn_file_actions_addinherit_np(&fa, 2);
    if (tun_end >= 0)
        posix_spawn_file_actions_adddup2(&fa, tun_end, 3);

    char *argv[] = { (char *)path, NULL };
    int rc = posix_spawn(pid, path, &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    if (with_stdin_pipe) {
        close(pipefd[0]);
        *stdin_write = pipefd[1];
    }
    return rc;
}

static int
send_config(int fd, const char *config, size_t len)
{
    uint8_t hdr[4];
    put32(hdr, (uint32_t)len);
    if (write(fd, hdr, 4) != 4)
        return -1;
    return write(fd, config, len) == (ssize_t)len ? 0 : -1;
}

static int
wait_exit(pid_t pid, int timeout_ms, int *status)
{
    long deadline = now_ms() + timeout_ms;
    while (now_ms() < deadline) {
        pid_t r = waitpid(pid, status, WNOHANG);
        if (r == pid)
            return 0;
        usleep(10000);
    }
    return -1;
}

static char *
render_config(const char *template_path, int port)
{
    FILE *f = fopen(template_path, "r");
    if (!f)
        return NULL;
    char tmpl[4096];
    size_t n = fread(tmpl, 1, sizeof(tmpl) - 1, f);
    fclose(f);
    tmpl[n] = 0;
    char *marker = strstr(tmpl, "@SOCKS_PORT@");
    if (!marker)
        return NULL;
    char *out = malloc(n + 16);
    *marker = 0;
    snprintf(out, n + 16, "%s%d%s", tmpl, port, marker + strlen("@SOCKS_PORT@"));
    return out;
}

/* ---------------------------------------------------------------- scenarios */

static const uint32_t CLIENT = 0xC6120001; /* 198.18.0.1 */
static const uint32_t DNS_ADDR = 0xC6120002; /* 198.18.0.2 */


static int
is_dns_reply(const struct pkt *p, void *ctx)
{
    (void)ctx;
    return p->proto == IPPROTO_UDP && p->l4len >= 8 + 12 && get16(p->l4) == 53 && get16(p->l4 + 8) == 0x1234;
}

/* Returns the A record's address, or 0; fills answers and rcode. */
static uint32_t
dns_lookup(const char *name, uint16_t qtype, int *answers, int *rcode, int *got_reply)
{
    uint8_t out[1500];
    size_t n = build_dns_query(out, CLIENT, DNS_ADDR, name, qtype);
    *got_reply = 0;
    if (send(tun_peer, out, n, 0) != (ssize_t)n)
        return 0;
    struct pkt p;
    if (recv_until(tun_peer, &p, 3000, is_dns_reply, NULL) != 0)
        return 0;
    *got_reply = 1;
    const uint8_t *d = p.l4 + 8;
    *rcode = get16(d + 2) & 0xf;
    *answers = get16(d + 6);
    if (*answers < 1)
        return 0;
    /* the answer is the last 16 bytes of the datagram: name ptr, type, class, ttl, rdlen, rdata */
    const uint8_t *rr = p.l4 + p.l4len - 16;
    if (get16(rr + 2) != 1 || get16(rr + 10) != 4)
        return 0;
    return get32(rr + 12);
}

struct tcp_want { uint16_t dport; uint8_t flags_all; uint8_t flags_none; };

static int
is_tcp_to(const struct pkt *p, void *ctx)
{
    const struct tcp_want *w = ctx;
    if (p->proto != IPPROTO_TCP || p->l4len < 20 || get16(p->l4 + 2) != w->dport)
        return 0;
    uint8_t flags = p->l4[13];
    return (flags & w->flags_all) == w->flags_all && (flags & w->flags_none) == 0;
}

/* Completes a handshake to dst:dport from sport; returns our next seq and the engine's next seq. */
static int
tcp_connect(uint32_t dst, uint16_t dport, uint16_t sport, uint32_t *our_seq, uint32_t *their_seq)
{
    uint8_t out[1500];
    uint32_t isn = 1000;
    size_t n = build_tcp(out, CLIENT, dst, sport, dport, isn, 0, 0x02, 1, NULL, 0);
    if (send(tun_peer, out, n, 0) != (ssize_t)n)
        return -1;
    struct pkt p;
    struct tcp_want w = { sport, 0x12, 0 };
    if (recv_until(tun_peer, &p, 3000, is_tcp_to, &w) != 0)
        return -2;
    uint32_t engine_isn = get32(p.l4 + 4);
    if (get32(p.l4 + 8) != isn + 1)
        return -3;
    n = build_tcp(out, CLIENT, dst, sport, dport, isn + 1, engine_isn + 1, 0x10, 0, NULL, 0);
    if (send(tun_peer, out, n, 0) != (ssize_t)n)
        return -1;
    *our_seq = isn + 1;
    *their_seq = engine_isn + 1;
    return 0;
}

int
main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s <greed-tun> <engine-config-template>\n", argv[0]);
        return 2;
    }
    const char *engine = argv[1];
    signal(SIGPIPE, SIG_IGN);
    alarm(90);
    atexit(kill_child);

    /* 0: engine refuses to start without a datagram socket on fd 3 */
    {
        pid_t pid;
        int w, st = 0;
        if (spawn_engine(engine, -1, 1, &pid, &w) == 0) {
            send_config(w, "tunnel: {}\n", 11);
            int done = wait_exit(pid, 3000, &st) == 0;
            check(done && WIFEXITED(st) && WEXITSTATUS(st) == 65, "no fd 3: exits 65 (got %s %d)",
                  done ? "exit" : "timeout", done && WIFEXITED(st) ? WEXITSTATUS(st) : -1);
            if (!done) {
                kill(pid, SIGKILL);
                waitpid(pid, NULL, 0);
            }
            close(w);
        } else {
            check(0, "spawn engine without fd 3");
        }
    }

    /* 0b: stdin closed before the config is complete */
    {
        int sv[2];
        socketpair(AF_UNIX, SOCK_DGRAM, 0, sv);
        pid_t pid;
        int w, st = 0;
        if (spawn_engine(engine, sv[1], 1, &pid, &w) == 0) {
            uint8_t partial[3] = { 0, 0, 0 };
            (void)!write(w, partial, 3);
            close(w);
            int done = wait_exit(pid, 3000, &st) == 0;
            check(done && WIFEXITED(st) && WEXITSTATUS(st) == 64, "stdin EOF mid-header: exits 64 (got %s %d)",
                  done ? "exit" : "timeout", done && WIFEXITED(st) ? WEXITSTATUS(st) : -1);
            if (!done) {
                kill(pid, SIGKILL);
                waitpid(pid, NULL, 0);
            }
        }
        close(sv[0]);
        close(sv[1]);
    }

    /* 0c: oversized length is refused */
    {
        int sv[2];
        socketpair(AF_UNIX, SOCK_DGRAM, 0, sv);
        pid_t pid;
        int w, st = 0;
        if (spawn_engine(engine, sv[1], 1, &pid, &w) == 0) {
            uint8_t hdr[4] = { 0, 1, 0, 1 };
            (void)!write(w, hdr, 4);
            int done = wait_exit(pid, 3000, &st) == 0;
            check(done && WIFEXITED(st) && WEXITSTATUS(st) == 64, "length 65537: exits 64 (got %s %d)",
                  done ? "exit" : "timeout", done && WIFEXITED(st) ? WEXITSTATUS(st) : -1);
            if (!done) {
                kill(pid, SIGKILL);
                waitpid(pid, NULL, 0);
            }
            close(w);
        }
        close(sv[0]);
        close(sv[1]);
    }

    int port = start_fake_socks();
    if (port <= 0) {
        fprintf(stderr, "could not start the fake SOCKS server\n");
        return 2;
    }
    char *config = render_config(argv[2], port);
    if (!config) {
        fprintf(stderr, "could not read %s\n", argv[2]);
        return 2;
    }

    int sv[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) != 0) {
        perror("socketpair");
        return 2;
    }
    int bufsz = 1 << 20;
    setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
    setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof(bufsz));
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
    setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof(bufsz));
    tun_peer = sv[0];

    if (spawn_engine(engine, sv[1], 1, &child, &child_stdin) != 0 || send_config(child_stdin, config, strlen(config)) != 0) {
        check(0, "start greed-tun");
        return 1;
    }
    close(sv[1]);
    usleep(300000);
    {
        int st;
        check(waitpid(child, &st, WNOHANG) == 0, "greed-tun is running after config");
    }

    /* (a) DNS */
    int answers = 0, rcode = -1, got = 0;
    uint32_t fake = dns_lookup("Example.Test", 1, &answers, &rcode, &got);
    check(got && rcode == 0 && answers == 1 && (fake >> 16) == 0xC613,
          "A query answered with a 198.19.x.y fake IP (reply=%d rcode=%d answers=%d ip=%u.%u.%u.%u)", got, rcode,
          answers, fake >> 24, (fake >> 16) & 255, (fake >> 8) & 255, fake & 255);
    int a2 = 0, r2 = -1, g2 = 0;
    uint32_t fake_again = dns_lookup("example.test", 1, &a2, &r2, &g2);
    check(fake_again == fake, "same name (case-folded) maps to the same fake IP");
    uint32_t other = dns_lookup("second.test", 1, &a2, &r2, &g2);
    check(other != 0 && other != fake && (other >> 16) == 0xC613, "a different name maps to a different fake IP");
    int a6 = -1, r6 = -1, g6 = 0;
    dns_lookup("example.test", 28, &a6, &r6, &g6);
    check(g6 && r6 == 0 && a6 == 0, "AAAA query: NOERROR with zero answers (reply=%d rcode=%d answers=%d)", g6, r6, a6);
    int at = -1, rt = -1, gt = 0;
    dns_lookup("example.test", 16, &at, &rt, &gt);
    check(gt && rt == 0 && at == 0, "TXT query: NOERROR with zero answers (reply=%d rcode=%d answers=%d)", gt, rt, at);

    /* (b) TCP SYN to the fake IP: SOCKS5 CONNECT carries the domain */
    uint32_t oseq, tseq;
    int rc = tcp_connect(fake, 443, 41000, &oseq, &tseq);
    check(rc == 0, "TCP handshake to the fake IP completes inside the engine (rc=%d)", rc);
    struct seen s0;
    int have = wait_seen(0, 3000, &s0) == 0;
    check(have && s0.cmd == 1 && s0.atyp == 3 && strcmp(s0.host, "example.test") == 0 && s0.port == 443,
          "SOCKS5 CONNECT with ATYP=DOMAIN \"%s\" port %d arrived (cmd=%d atyp=%d)", have ? s0.host : "-",
          have ? s0.port : 0, have ? s0.cmd : -1, have ? s0.atyp : -1);
    {
        struct pkt p;
        struct tcp_want w = { 41000, 0x10, 0x07 };
        int data = 0;
        long deadline = now_ms() + 3000;
        while (now_ms() < deadline && !data) {
            if (recv_until(tun_peer, &p, 500, is_tcp_to, &w) != 0)
                continue;
            size_t hl = (size_t)(p.l4[12] >> 4) * 4;
            data = p.l4len >= hl + 4 && memcmp(p.l4 + hl, "pong", 4) == 0;
        }
        check(data, "bytes from the SOCKS server come back as a TCP data segment");
    }

    /* literal IPv4 destination stays an IPv4 literal */
    rc = tcp_connect(0xCB007109, 80, 41001, &oseq, &tseq); /* 203.0.113.9 */
    struct seen s1;
    have = rc == 0 && wait_seen(1, 3000, &s1) == 0;
    check(have && s1.cmd == 1 && s1.atyp == 1 && s1.port == 80 && s1.ip[0] == 203 && s1.ip[3] == 9,
          "unmapped destination goes out as ATYP=IPV4 203.0.113.9:80");

    /* REP 0x07 from the SOCKS server: the engine resets the client connection */
    pthread_mutex_lock(&seen_lock);
    server_mode = REPLY_NOT_SUPPORTED;
    pthread_mutex_unlock(&seen_lock);
    rc = tcp_connect(other, 8443, 41002, &oseq, &tseq);
    struct seen s2;
    have = rc == 0 && wait_seen(2, 3000, &s2) == 0;
    check(have && strcmp(s2.host, "second.test") == 0, "second CONNECT carried the second domain");
    {
        struct pkt p;
        struct tcp_want w = { 41002, 0x04, 0 };
        int rst = recv_until(tun_peer, &p, 3000, is_tcp_to, &w) == 0;
        check(rst, "REP 0x07 from the SOCKS server makes the engine send RST to the client");
    }

    /* (c) stdin EOF stops the engine */
    close(child_stdin);
    child_stdin = -1;
    long t0 = now_ms();
    int st = 0;
    int stopped = wait_exit(child, 3000, &st) == 0;
    long took = now_ms() - t0;
    check(stopped && WIFEXITED(st) && WEXITSTATUS(st) == 0, "stdin EOF: engine exits 0 within 3 s (%ld ms, %s)", took,
          stopped ? (WIFEXITED(st) ? "exited" : "signalled") : "still running");
    if (stopped)
        child = -1;

    printf("%s\n", failures ? "engine harness: FAILED" : "engine harness: all checks passed");
    return failures ? 1 : 0;
}
