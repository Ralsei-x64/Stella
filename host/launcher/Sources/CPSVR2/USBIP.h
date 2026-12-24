#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

// One fixed device. The guest hands the stream straight to vhci_hcd after
// the SVR2 greeting. All subsequent frames follow Linux usbip_protocol.rst.
enum { USBIP_DEVICE = 0x10001, USBIP_MAX_TRANSFER = 4 << 20 };
enum { SUBMIT = 1, UNLINK, RET_SUBMIT, RET_UNLINK };
struct header {
    uint32_t command, sequence, device, direction, endpoint;
    uint32_t flags, length, start_frame, packets, interval;
    uint8_t setup[8];
};
_Static_assert(sizeof(struct header) == 48, "USB/IP wire header");

struct request {
    struct header h;
    uint8_t *data;
};
struct reader {
    struct request request;
    size_t used;
};

// 1 = one complete request, 0 = need more data, -1 = disconnect.
// A complete request transfers ownership of data to the caller.
int usbip_read(int fd, struct reader *reader, struct request *out);
bool usbip_reply(int fd, const struct request *request, int status, size_t actual);
