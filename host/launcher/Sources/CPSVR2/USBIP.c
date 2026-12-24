#include "USBIP.h"
#include <arpa/inet.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

static bool decode(struct header *h) {
    h->command = ntohl(h->command);
    h->sequence = ntohl(h->sequence);
    h->device = ntohl(h->device);
    h->direction = ntohl(h->direction);
    h->endpoint = ntohl(h->endpoint);
    h->flags = ntohl(h->flags);
    h->length = ntohl(h->length);
    if (h->device != USBIP_DEVICE) return false;
    if (h->command == UNLINK) return h->length == 0;
    // Isochronous audio stays on the Mac. Never mistake packet descriptors for a new request.
    if (h->command != SUBMIT || h->direction > 1 || h->endpoint > 15 ||
        h->length > USBIP_MAX_TRANSFER || (h->packets && h->packets != UINT32_MAX)) return false;
    if (!h->endpoint) {
        if (h->length != (unsigned)(h->setup[6] | h->setup[7] << 8)) return false;
        if (h->length && h->direction != h->setup[0] >> 7) return false;
    }
    return true;
}

int usbip_read(int fd, struct reader *r, struct request *out) {
    struct header *h = &r->request.h;
    for (;;) {
        bool header = r->used < sizeof(*h);
        size_t offset = header ? r->used : r->used - sizeof(*h);
        size_t size = header ? sizeof(*h) : h->direction ? 0 : h->length;
        if (!header && offset == size) {
            *out = r->request;
            memset(r, 0, sizeof(*r));
            return 1;
        }
        uint8_t *p = header ? (uint8_t *)h : r->request.data;
        ssize_t n = recv(fd, p + offset, size - offset, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
        if (n <= 0) return -1;
        r->used += n;
        if (header && r->used == sizeof(*h)) {
            if (!decode(h)) return -1;
            r->request.data = calloc(1, h->length ? h->length : 1);
            if (!r->request.data) return -1;
        }
    }
}

static bool send_all(int fd, const void *p, size_t len) {
    while (len) {
        ssize_t n = send(fd, p, len, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p = (const uint8_t *)p + n;
        len -= n;
    }
    return true;
}

bool usbip_reply(int fd, const struct request *req, int status, size_t actual) {
    if (actual > req->h.length) return false;
    struct header reply = {
        .command = htonl(req->h.command == SUBMIT ? RET_SUBMIT : RET_UNLINK),
        .sequence = htonl(req->h.sequence),
        .flags = htonl((uint32_t)status),
        .length = htonl((uint32_t)actual),
    };
    return send_all(fd, &reply, sizeof(reply)) &&
        (!req->h.direction || send_all(fd, req->data, actual));
}
