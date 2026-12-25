/* Native CLI socket boundary. The compiler owns the request and response logic. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <netdb.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

int64_t tky_doc_listen(const char *host, int64_t port) {
    struct addrinfo hints = {0}, *addrs;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char service[16];
    snprintf(service, sizeof service, "%lld", (long long)port);
    if (getaddrinfo(host, service, &hints, &addrs) != 0) return -1;

    int fd = -1;
    for (struct addrinfo *a = addrs; a; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) continue;
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
        if (bind(fd, a->ai_addr, a->ai_addrlen) == 0 && listen(fd, 64) == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(addrs);
    return fd;
}

int64_t tky_doc_accept(int64_t listener) {
    int fd;
    do {
        fd = accept((int)listener, NULL, NULL);
    } while (fd < 0 && (errno == EINTR || errno == ECONNABORTED));
    if (fd < 0) {
        /* Wake the other acceptors before the parent closes the listener. */
        shutdown((int)listener, SHUT_RDWR);
        return -1;
    }
    struct timeval timeout = {.tv_sec = 30};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
#ifdef SO_NOSIGPIPE
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    return fd;
}

/* Read through the header terminator, including when it crosses TCP segments.
 * The foreign string ABI copies the line into the calling Fiber on return. */
const char *tky_doc_request_line(int64_t client) {
    static _Thread_local char buf[16385];
    size_t len = 0;
    while (len < sizeof buf - 1) {
        ssize_t n = recv((int)client, buf + len, sizeof buf - 1 - len, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || memchr(buf + len, 0, (size_t)n)) return "";
        size_t scan = len > 3 ? len - 3 : 0;
        len += (size_t)n;
        buf[len] = 0;
        if (strstr(buf + scan, "\r\n\r\n")) {
            *strstr(buf, "\r\n") = 0;
            return buf;
        }
    }
    return "";
}

void tky_doc_send(int64_t client, const char *data, int64_t len) {
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags = MSG_NOSIGNAL;
#endif
    while (len > 0) {
        ssize_t n = send((int)client, data, (size_t)len, flags);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        data += n;
        len -= n;
    }
}

void tky_doc_close(int64_t fd) {
    close((int)fd);
}
