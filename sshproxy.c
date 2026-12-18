/* sshproxy: tiny SOCKS5 / HTTP CONNECT connector for OpenSSH ProxyCommand.
 *
 * Why: direct SSH from a phone on mobile data to a far server often loses
 * packets and times out during banner exchange, while the phone's local
 * proxy (e.g. Mihomo mixed port 7890) already has a stable route.
 * OpenSSH itself cannot speak SOCKS/HTTP proxy, so sshfind.sh points
 * ProxyCommand at this helper when a local proxy is detected and a probe
 * connection through it to the target succeeds.
 *
 * Usage:
 *   sshproxy <proxy-host> <proxy-port> <target-host> <target-port>
 *       Relay stdin/stdout through the proxy (SOCKS5 first, then HTTP
 *       CONNECT). Used as ssh ProxyCommand with %h %p.
 *   sshproxy --probe <proxy-host> <proxy-port> <target-host> <target-port>
 *       Only establish the tunnel, then close. Exit 0 on success.
 *   sshproxy --check <host> <port>
 *       Only TCP-connect. Exit 0 if something is listening.
 *
 * No credentials are handled; local proxies are expected to need no auth.
 * Source is shipped in the repo; the module zip carries a static aarch64
 * build (like frpc). Build: aarch64-linux-gnu-gcc -O2 -static -s
 */
#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

static int write_all(int fd, const void *buf, size_t len) {
    const char *p = (const char *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

/* Read exactly len bytes before deadline (poll timeout per read). */
static int read_exact(int fd, void *buf, size_t len, int timeout_ms) {
    char *p = (char *)buf;
    size_t got = 0;
    while (got < len) {
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        int r = poll(&pfd, 1, timeout_ms);
        if (r <= 0) return -1;
        ssize_t n = read(fd, p + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        got += (size_t)n;
    }
    return 0;
}

static int tcp_connect(const char *host, const char *port, int timeout_ms) {
    /* Numeric fast path: static glibc getaddrinfo needs NSS shared libs
     * that Android does not have; our proxy host is normally 127.0.0.1. */
    struct sockaddr_in a4;
    struct sockaddr_in6 a6;
    struct sockaddr *sa = NULL;
    socklen_t salen = 0;
    int family = AF_INET;
    memset(&a4, 0, sizeof(a4));
    memset(&a6, 0, sizeof(a6));
    if (inet_pton(AF_INET, host, &a4.sin_addr) == 1) {
        a4.sin_family = AF_INET;
        a4.sin_port = htons((unsigned short)atoi(port));
        sa = (struct sockaddr *)&a4;
        salen = sizeof(a4);
        family = AF_INET;
    } else if (inet_pton(AF_INET6, host, &a6.sin6_addr) == 1) {
        a6.sin6_family = AF_INET6;
        a6.sin6_port = htons((unsigned short)atoi(port));
        sa = (struct sockaddr *)&a6;
        salen = sizeof(a6);
        family = AF_INET6;
    }
    if (sa) {
        int fd = socket(family, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int r = connect(fd, sa, salen);
        if (r < 0 && errno == EINPROGRESS) {
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            r = poll(&pfd, 1, timeout_ms);
            if (r > 0) {
                int err = 0;
                socklen_t elen = sizeof(err);
                r = (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) == 0 && err == 0) ? 0 : -1;
            } else {
                r = -1;
            }
        }
        fcntl(fd, F_SETFL, flags);
        if (r != 0) { close(fd); return -1; }
        return fd;
    }
    struct addrinfo hints, *res = NULL, *ai;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port, &hints, &res) != 0) return -1;
    int fd = -1;
    for (ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int r = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (r < 0 && errno == EINPROGRESS) {
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            r = poll(&pfd, 1, timeout_ms);
            if (r > 0) {
                int err = 0;
                socklen_t elen = sizeof(err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) == 0 && err == 0)
                    r = 0;
                else
                    r = -1;
            } else {
                r = -1;
            }
        }
        fcntl(fd, F_SETFL, flags);
        if (r == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

/* SOCKS5 CONNECT (no auth). Target sent as IPv4 literal or domain name so
 * the proxy resolves it. Returns 0 on success. */
static int socks5_connect(int fd, const char *host, int port) {
    unsigned char greet[3] = { 0x05, 0x01, 0x00 };
    if (write_all(fd, greet, 3) < 0) return -1;
    unsigned char resp[2];
    if (read_exact(fd, resp, 2, 5000) < 0) return -1;
    if (resp[0] != 0x05 || resp[1] != 0x00) return -1;

    unsigned char req[4 + 1 + 255 + 2];
    size_t n = 0;
    req[n++] = 0x05; /* ver */
    req[n++] = 0x01; /* connect */
    req[n++] = 0x00; /* rsv */
    struct in_addr a4;
    if (inet_pton(AF_INET, host, &a4) == 1) {
        req[n++] = 0x01;
        memcpy(req + n, &a4, 4);
        n += 4;
    } else {
        size_t hl = strlen(host);
        if (hl == 0 || hl > 255) return -1;
        req[n++] = 0x03;
        req[n++] = (unsigned char)hl;
        memcpy(req + n, host, hl);
        n += hl;
    }
    req[n++] = (unsigned char)((port >> 8) & 0xff);
    req[n++] = (unsigned char)(port & 0xff);
    if (write_all(fd, req, n) < 0) return -1;

    unsigned char head[4];
    if (read_exact(fd, head, 4, 8000) < 0) return -1;
    if (head[0] != 0x05 || head[1] != 0x00) return -1;
    size_t skip;
    switch (head[3]) {
        case 0x01: skip = 4 + 2; break;
        case 0x04: skip = 16 + 2; break;
        case 0x03: {
            unsigned char l;
            if (read_exact(fd, &l, 1, 5000) < 0) return -1;
            skip = (size_t)l + 2;
            break;
        }
        default: return -1;
    }
    unsigned char buf[262];
    if (skip > sizeof(buf)) return -1;
    if (read_exact(fd, buf, skip, 5000) < 0) return -1;
    return 0;
}

/* HTTP CONNECT. Bytes read past the response headers (e.g. the SSH banner
 * arriving in the same packet) are returned via leftover/leftover_len and
 * must be forwarded to stdout before relaying. */
static int http_connect(int fd, const char *host, int port,
                        char **leftover, size_t *leftover_len) {
    char req[640];
    int rn = snprintf(req, sizeof(req),
                      "CONNECT %s:%d HTTP/1.1\r\nHost: %s:%d\r\n"
                      "Proxy-Connection: keep-alive\r\n\r\n",
                      host, port, host, port);
    if (rn < 0 || (size_t)rn >= sizeof(req)) return -1;
    if (write_all(fd, req, (size_t)rn) < 0) return -1;

    size_t cap = 8192, len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) return -1;
    for (;;) {
        /* look for header terminator */
        if (len >= 4) {
            for (size_t i = 0; i + 3 < len; i++) {
                if (buf[i] == '\r' && buf[i + 1] == '\n' &&
                    buf[i + 2] == '\r' && buf[i + 3] == '\n') {
                    int ok = (len >= 12 && memcmp(buf, "HTTP/", 5) == 0 &&
                              strstr(buf, " 200") != NULL &&
                              strstr(buf, " 200") < buf + i);
                    if (!ok) { free(buf); return -1; }
                    size_t rest = len - (i + 4);
                    if (rest > 0) {
                        memmove(buf, buf + i + 4, rest);
                        *leftover = buf;
                        *leftover_len = rest;
                    } else {
                        free(buf);
                        *leftover = NULL;
                        *leftover_len = 0;
                    }
                    return 0;
                }
            }
        }
        if (len == cap) { free(buf); return -1; }
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        if (poll(&pfd, 1, 8000) <= 0) { free(buf); return -1; }
        ssize_t n = read(fd, buf + len, cap - len);
        if (n <= 0) { free(buf); return -1; }
        len += (size_t)n;
    }
}

/* Establish tunnel via proxy: SOCKS5 first, HTTP CONNECT fallback.
 * On success returns connected fd; leftover bytes (HTTP path) are set. */
static int tunnel(const char *phost, const char *pport,
                  const char *thost, int tport,
                  char **leftover, size_t *leftover_len) {
    *leftover = NULL;
    *leftover_len = 0;
    int fd = tcp_connect(phost, pport, 4000);
    if (fd >= 0) {
        if (socks5_connect(fd, thost, tport) == 0) return fd;
        close(fd);
    }
    fd = tcp_connect(phost, pport, 4000);
    if (fd >= 0) {
        if (http_connect(fd, thost, tport, leftover, leftover_len) == 0)
            return fd;
        close(fd);
    }
    return -1;
}

static int relay(int sock) {
    char buf[16384];
    int stdin_open = 1;
    for (;;) {
        struct pollfd pfds[2];
        pfds[0].fd = STDIN_FILENO;
        pfds[0].events = stdin_open ? POLLIN : 0;
        pfds[1].fd = sock;
        pfds[1].events = POLLIN;
        int r = poll(pfds, 2, -1);
        if (r < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        if (stdin_open && (pfds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n > 0) {
                if (write_all(sock, buf, (size_t)n) < 0) return 1;
            } else {
                stdin_open = 0;
                shutdown(sock, SHUT_WR);
            }
        }
        if (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(sock, buf, sizeof(buf));
            if (n > 0) {
                if (write_all(STDOUT_FILENO, buf, (size_t)n) < 0) return 1;
            } else {
                return 0;
            }
        }
    }
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (argc >= 2 && strcmp(argv[1], "--check") == 0) {
        if (argc != 4) return 2;
        int fd = tcp_connect(argv[2], argv[3], 800);
        if (fd < 0) return 1;
        close(fd);
        return 0;
    }
    int probe = 0;
    int base = 1;
    if (argc >= 2 && strcmp(argv[1], "--probe") == 0) {
        probe = 1;
        base = 2;
    }
    /* Forms:
     *   sshproxy <proxy-host> <proxy-port> <target-host> <target-port>
     *   sshproxy <target-host> <target-port>  (proxy from env
     *     MUSE_SSH_PROXY_ADDR=host:port)
     *   sshproxy                              (proxy and target both from
     *     env MUSE_SSH_PROXY_ADDR / MUSE_SSH_TARGET_ADDR; this is the
     *     ProxyCommand form because callers expand $SSH_OPTS unquoted,
     *     so the option value must be a single word with no spaces) */
    static char env_host[256], env_port[16], env_thost[256];
    const char *phost, *pport, *thost;
    int tport;
    if (argc - base == 0 || argc - base == 2) {
        const char *addr = getenv("MUSE_SSH_PROXY_ADDR");
        if (!addr) return 2;
        const char *colon = strrchr(addr, ':');
        if (!colon || colon == addr || strlen(addr) >= sizeof(env_host)) return 2;
        size_t hl = (size_t)(colon - addr);
        memcpy(env_host, addr, hl);
        env_host[hl] = '\0';
        snprintf(env_port, sizeof(env_port), "%s", colon + 1);
        phost = env_host;
        pport = env_port;
        if (argc - base == 2) {
            thost = argv[base];
            tport = atoi(argv[base + 1]);
        } else {
            const char *taddr = getenv("MUSE_SSH_TARGET_ADDR");
            if (!taddr) return 2;
            const char *tcolon = strrchr(taddr, ':');
            if (!tcolon || tcolon == taddr || strlen(taddr) >= sizeof(env_thost)) return 2;
            size_t thl = (size_t)(tcolon - taddr);
            memcpy(env_thost, taddr, thl);
            env_thost[thl] = '\0';
            thost = env_thost;
            tport = atoi(tcolon + 1);
        }
    } else if (argc - base == 4) {
        phost = argv[base];
        pport = argv[base + 1];
        thost = argv[base + 2];
        tport = atoi(argv[base + 3]);
    } else {
        fprintf(stderr, "usage: sshproxy [--probe] <proxy-host> <proxy-port> <target-host> <target-port>\n");
        return 2;
    }
    if (tport < 1 || tport > 65535) return 2;

    char *leftover = NULL;
    size_t leftover_len = 0;
    int fd = tunnel(phost, pport, thost, tport, &leftover, &leftover_len);
    if (fd < 0) {
        fprintf(stderr, "sshproxy: cannot tunnel via %s:%s to %s:%d\n",
                phost, pport, thost, tport);
        return 1;
    }
    if (probe) {
        close(fd);
        free(leftover);
        return 0;
    }
    if (leftover_len > 0) {
        if (write_all(STDOUT_FILENO, leftover, leftover_len) < 0) return 1;
    }
    free(leftover);
    int rc = relay(fd);
    close(fd);
    return rc;
}
