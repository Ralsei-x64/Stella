// Socket-only test for the production USB/IP reader and writer.
#include "USBIP.h"
#include <arpa/inet.h>
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void invalid(int pair[2], struct header h) {
    struct reader r = {0};
    struct request q;
    assert(write(pair[0], &h, sizeof(h)) == sizeof(h));
    assert(usbip_read(pair[1], &r, &q) == -1);
    assert(!r.request.data);
}

int main(void) {
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    struct reader r = {0};
    struct header h = {
        .command = htonl(SUBMIT), .sequence = htonl(42), .device = htonl(USBIP_DEVICE),
        .direction = htonl(1), .length = htonl(18), .setup = {0x80, 6, 0, 1, 0, 0, 18, 0},
    };
    struct request q;
    for (size_t i = 0; i < sizeof(h); ++i) {
        assert(write(pair[0], (char *)&h + i, 1) == 1);
        assert(usbip_read(pair[1], &r, &q) == (i == sizeof(h) - 1));
    }
    assert(q.h.sequence == 42 && q.h.direction == 1 && q.h.length == 18 && q.h.setup[3] == 1);
    memcpy(q.data, "test", 4);
    assert(!usbip_reply(pair[1], &q, 0, 19));
    assert(usbip_reply(pair[1], &q, 0, 4));
    free(q.data);
    struct header reply;
    assert(read(pair[0], &reply, sizeof(reply)) == sizeof(reply));
    assert(ntohl(reply.command) == RET_SUBMIT && reply.sequence == h.sequence && ntohl(reply.length) == 4);
    char buf[4];
    assert(read(pair[0], buf, 4) == 4 && !memcmp(buf, "test", 4));

    h.direction = 0;
    invalid(pair, h); // mismatch between USB/IP and the control setup packet
    h.endpoint = htonl(3);
    h.length = htonl(4);
    assert(write(pair[0], &h, sizeof(h)) == sizeof(h));
    assert(write(pair[0], "da", 2) == 2 && usbip_read(pair[1], &r, &q) == 0);
    assert(write(pair[0], "ta", 2) == 2 && usbip_read(pair[1], &r, &q) == 1);
    assert(!memcmp(q.data, "data", 4));
    assert(usbip_reply(pair[1], &q, 0, 4));
    free(q.data);
    assert(read(pair[0], &reply, sizeof(reply)) == sizeof(reply));
    assert(ntohl(reply.length) == 4 && recv(pair[0], buf, 4, MSG_DONTWAIT) == -1); // no OUT payload
    h.length = htonl(USBIP_MAX_TRANSFER + 1);
    invalid(pair, h);
    h.length = 0;
    h.packets = htonl(3);
    invalid(pair, h);
    h.packets = 0;
    h.device = htonl(0x10002);
    invalid(pair, h);
    h.device = htonl(USBIP_DEVICE);
    h.command = htonl(UNLINK);
    h.flags = htonl(42);
    assert(write(pair[0], &h, sizeof(h)) == sizeof(h));
    assert(usbip_read(pair[1], &r, &q) == 1 && q.h.flags == 42);
    assert(usbip_reply(pair[1], &q, -104, 0));
    free(q.data);
    assert(read(pair[0], &reply, sizeof(reply)) == sizeof(reply));
    assert(ntohl(reply.command) == RET_UNLINK && (int32_t)ntohl(reply.flags) == -104);
    close(pair[0]);
    assert(usbip_read(pair[1], &r, &q) == -1);
    close(pair[1]);
}
