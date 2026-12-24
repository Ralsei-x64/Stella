#include <CoreFoundation/CoreFoundation.h>
#include "CPSVR2.h"
#include "USBIP.h"
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

// Only the PS VR2 vendor interfaces. Never seize a device, reconfigure the
// host's USB bus, or detach macOS's audio and HID drivers.
typedef IOUSBDeviceInterface500 **Device;
typedef IOUSBInterfaceInterface550 **Interface;
enum { POSE = 3, STATUS = 7, MAX_IFACES = 32, MAX_PENDING = 128, MAX_BYTES = 32 << 20 };
struct transfer {
    struct session *session;
    struct request request;
    Interface iface;
    UInt8 pipe;
    bool cancelled;
};
struct session {
    int fd;
    bool closed;
    io_service_t service;
    Device device;
    UInt8 configuration;
    Interface ifaces[MAX_IFACES];
    CFRunLoopSourceRef sources[MAX_IFACES];
    struct reader reader;
    struct transfer pending[MAX_PENDING];
    size_t bytes;
    size_t poses, reports, received;
    bool transferError;
};
struct server { int fd; void (*status)(int); psvr2_rates rates; };

static void *plugin(io_service_t service, CFUUIDRef type, CFUUIDRef uuid) {
    IOCFPlugInInterface **factory = NULL;
    SInt32 score;
    if (IOCreatePlugInInterfaceForService(service, type, kIOCFPlugInInterfaceID,
                                         &factory, &score) != kIOReturnSuccess || !factory) return NULL;
    void *result = NULL;
    (*factory)->QueryInterface(factory, CFUUIDGetUUIDBytes(uuid), (LPVOID *)&result);
    (*factory)->Release(factory);
    return result;
}

static bool open_headset(struct session *s) {
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    if (!match) return false;
    int vid = 0x054c, pid = 0x0cde;
    CFNumberRef vendor = CFNumberCreate(NULL, kCFNumberIntType, &vid);
    CFNumberRef product = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    CFDictionarySetValue(match, CFSTR("idVendor"), vendor);
    CFDictionarySetValue(match, CFSTR("idProduct"), product);
    CFRelease(vendor);
    CFRelease(product);
    s->service = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!s->service) return false;
    Device d = s->device = plugin(s->service, kIOUSBDeviceUserClientTypeID, kIOUSBDeviceInterfaceID500);
    UInt16 v, p;
    UInt8 speed;
    if (!d || (*d)->GetDeviceVendor(d, &v) || (*d)->GetDeviceProduct(d, &p) ||
        v != vid || p != pid || (*d)->GetDeviceSpeed(d, &speed) || speed < kUSBDeviceSpeedSuper ||
        (*d)->GetConfiguration(d, &s->configuration) || !s->configuration) return false;
    IOUSBFindInterfaceRequest req = { kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare,
                                      kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare };
    io_iterator_t iterator;
    if ((*d)->CreateInterfaceIterator(d, &req, &iterator)) return false;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        Interface iface = plugin(service, kIOUSBInterfaceUserClientTypeID, kIOUSBInterfaceInterfaceID550);
        IOObjectRelease(service);
        if (!iface) continue;
        UInt8 number, cls;
        if ((*iface)->GetInterfaceNumber(iface, &number) || number >= MAX_IFACES ||
            (*iface)->GetInterfaceClass(iface, &cls) || cls != 0xff || s->ifaces[number] ||
            (*iface)->USBInterfaceOpen(iface)) {
            (*iface)->Release(iface);
            continue;
        }
        CFRunLoopSourceRef source;
        if ((*iface)->CreateInterfaceAsyncEventSource(iface, &source)) {
            (*iface)->USBInterfaceClose(iface);
            (*iface)->Release(iface);
            continue;
        }
        s->ifaces[number] = iface;
        s->sources[number] = source;
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);
    }
    IOObjectRelease(iterator);
    return s->ifaces[POSE] && s->ifaces[STATUS];
}

static void close_headset(struct session *s) {
    s->closed = true;
    for (int i = 0; i < MAX_PENDING; ++i) {
        struct transfer *t = &s->pending[i];
        if (t->iface) (*t->iface)->AbortPipe(t->iface, t->pipe);
    }
    for (int i = 0; i < MAX_IFACES; ++i) {
        Interface iface = s->ifaces[i];
        if (!iface) continue;
        CFRunLoopSourceInvalidate(s->sources[i]);
        CFRelease(s->sources[i]);
        (*iface)->USBInterfaceClose(iface);
        (*iface)->Release(iface);
    }
    for (int i = 0; i < MAX_PENDING; ++i) free(s->pending[i].request.data);
    free(s->reader.request.data);
    if (s->device) (*s->device)->Release(s->device);
    if (s->service) IOObjectRelease(s->service);
}

static Interface endpoint(struct session *s, unsigned address, UInt8 *pipe) {
    for (int i = 0; i < MAX_IFACES; ++i) {
        Interface iface = s->ifaces[i];
        UInt8 count;
        if (!iface || (*iface)->GetNumEndpoints(iface, &count)) continue;
        for (int n = 1; n <= count; ++n) {
            UInt8 dir, ep, type, interval;
            UInt16 size;
            if (!(*iface)->GetPipeProperties(iface, n, &dir, &ep, &type, &size, &interval) &&
                (type == kUSBBulk || type == kUSBInterrupt) && (unsigned)(ep | (dir << 7)) == address) {
                *pipe = n;
                return iface;
            }
        }
    }
    return NULL;
}

// USB/IP status codes are negative Linux errno values, independent of Darwin.
static int result(IOReturn r) {
    switch (r) {
        case kIOReturnSuccess: return 0;
        case kIOUSBPipeStalled: return -32;
        case kIOReturnNoDevice: return -19;
        case kIOReturnAborted: return -104;
        case kIOReturnTimeout: case kIOUSBTransactionTimeout: return -110;
        default: return -5;
    }
}

static int control(struct session *s, struct request *req, size_t *actual) {
    const uint8_t *p = req->h.setup;
    UInt16 value = p[2] | p[3] << 8, index = p[4] | p[5] << 8;
    unsigned code = p[0] << 8 | p[1];
    if (code == 0x0009) return value == s->configuration ? 0 : -32; // SET_CONFIGURATION
    if (code == 0x010b) { // SET_INTERFACE
        Interface iface = index < MAX_IFACES ? s->ifaces[index] : NULL;
        if (!iface || value > 255) return -32;
        UInt8 alt;
        if (!(*iface)->GetAlternateSetting(iface, &alt) && alt == value) return 0;
        return result((*iface)->SetAlternateInterface(iface, value));
    }
    if (code == 0x0201 && !value) { // CLEAR_FEATURE(ENDPOINT_HALT)
        UInt8 pipe;
        Interface iface = endpoint(s, index, &pipe);
        return iface ? result((*iface)->ClearPipeStallBothEnds(iface, pipe)) : -32;
    }
    // Link management belongs to the physical host controller.
    if (code == 0x0030 || code == 0x0031) { *actual = req->h.length; return 0; }
    // Allow standard reads and headset vendor reports, never host bus mutations.
    if ((p[0] & 0x60) != 0x40 && (p[0] & 0xe0) != 0x80) return -32;
    IOUSBDevRequestTO ctl = {
        .bmRequestType = p[0], .bRequest = p[1], .wValue = value, .wIndex = index,
        .wLength = req->h.length, .pData = req->data, .noDataTimeout = 1500, .completionTimeout = 3000,
    };
    IOReturn r = (*s->device)->DeviceRequestTO(s->device, &ctl);
    if (!r) *actual = ctl.wLenDone;
    return result(r);
}

static void completed(void *context, IOReturn r, void *count) {
    struct transfer *t = context;
    struct session *s = t->session;
    if (r && !s->closed && !t->cancelled && !s->transferError) {
        s->transferError = true;
        fprintf(stderr, "PS VR2: error 0x%08x on USB endpoint %u\n", (unsigned)r, t->request.h.endpoint);
    }
    if (!r && !t->cancelled && t->request.h.direction && count) {
        s->received += (uintptr_t)count;
        if (t->iface == s->ifaces[POSE]) ++s->poses;
        if (t->iface == s->ifaces[STATUS]) ++s->reports;
    }
    if (!s->closed && !t->cancelled &&
        !usbip_reply(s->fd, &t->request, result(r), r ? 0 : (uintptr_t)count)) s->closed = true;
    s->bytes -= t->request.h.length;
    free(t->request.data);
    memset(t, 0, sizeof(*t));
}

static bool submit(struct session *s, struct request *req) {
    struct header *h = &req->h;
    int status = -32;
    size_t actual = 0;
    if (h->command == UNLINK) {
        status = 0;
        for (int i = 0; i < MAX_PENDING; ++i) {
            struct transfer *t = &s->pending[i];
            if (t->iface && !t->cancelled && t->request.h.sequence == h->flags) {
                t->cancelled = true;
                // AbortPipe cancels every request on this endpoint. Only use it
                // when no live sibling would lose a frame.
                bool shared = false;
                for (int j = 0; j < MAX_PENDING; ++j) {
                    struct transfer *u = &s->pending[j];
                    if (!u->cancelled && u->iface == t->iface && u->pipe == t->pipe) shared = true;
                }
                if (!shared) (*t->iface)->AbortPipe(t->iface, t->pipe);
                status = -104;
                break;
            }
        }
    } else if (h->endpoint == 0) {
        status = control(s, req, &actual);
    } else {
        UInt8 pipe;
        Interface iface = endpoint(s, h->endpoint | (h->direction << 7), &pipe);
        if (iface) {
            status = -12;
            for (int i = 0; i < MAX_PENDING && s->bytes + h->length <= MAX_BYTES; ++i) {
                struct transfer *t = &s->pending[i];
                if (t->iface) continue;
                *t = (struct transfer){ .session = s, .request = *req, .iface = iface, .pipe = pipe };
                s->bytes += h->length;
                IOReturn r = h->direction
                    ? (*iface)->ReadPipeAsync(iface, pipe, req->data, h->length, completed, t)
                    : (*iface)->WritePipeAsync(iface, pipe, req->data, h->length, completed, t);
                if (r) completed(t, r, NULL);
                return !s->closed;
            }
        }
    }
    bool ok = usbip_reply(s->fd, req, status, actual);
    free(req->data);
    return ok;
}

static void readable(CFFileDescriptorRef ref, CFOptionFlags flags, void *context) {
    (void)flags;
    struct session *s = context;
    // Limit each batch so camera and IMU completions get a turn.
    for (int i = 0; i < 32 && !s->closed; ++i) {
        struct request req;
        int n = usbip_read(s->fd, &s->reader, &req);
        if (n == 0) break;
        if (n < 0 || !submit(s, &req)) s->closed = true;
    }
    if (!s->closed) CFFileDescriptorEnableCallBacks(ref, kCFFileDescriptorReadCallBack);
}

static void serve(struct session *s, psvr2_rates rates) {
    CFFileDescriptorContext ctx = { .info = s };
    CFFileDescriptorRef ref = CFFileDescriptorCreate(NULL, s->fd, false, readable, &ctx);
    if (!ref) return;
    CFRunLoopSourceRef source = CFFileDescriptorCreateRunLoopSource(NULL, ref, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);
    CFFileDescriptorEnableCallBacks(ref, kCFFileDescriptorReadCallBack);
    CFTimeInterval last = CFAbsoluteTimeGetCurrent();
    while (!s->closed) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
        CFTimeInterval now = CFAbsoluteTimeGetCurrent(), elapsed = now - last;
        if (rates && elapsed >= 3) {
            rates(s->poses / elapsed, s->reports / elapsed, s->received / (1048576.0 * elapsed));
            s->poses = s->reports = s->received = 0;
            last = now;
        }
        io_registry_entry_t parent;
        if (IORegistryEntryGetParentEntry(s->service, kIOServicePlane, &parent)) break;
        IOObjectRelease(parent);
    }
    CFFileDescriptorInvalidate(ref);
    CFRelease(source);
    CFRelease(ref);
}

static void *worker(void *context) {
    struct server server = *(struct server *)context;
    free(context);
    for (;;) {
        int fd = accept(server.fd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        int one = 1;
        struct timeval timeout = { .tv_sec = 2 };
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
        // Keep an idle guest connected. Repeated vsock handshakes when no
        // headset is attached otherwise wake the VM and flood the krun log.
        struct pollfd waiter = { .fd = fd, .events = POLLIN };
        do {
            struct session s = { .fd = fd };
            if (open_headset(&s)) {
                if (send(fd, "SVR2", 4, 0) == 4) {
                    server.status(PSVR2_CONNECTED);
                    serve(&s, server.rates);
                }
                close_headset(&s);
                server.status(PSVR2_WAITING);
                break;
            }
            server.status(s.service ? PSVR2_BUSY : PSVR2_WAITING);
            close_headset(&s);
        } while (poll(&waiter, 1, 1500) == 0);
        close(fd);
    }
    close(server.fd);
    return NULL;
}

int psvr2_start(const char *path, psvr2_rates rates, void (*status)(int)) {
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    if (strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) return ENAMETOOLONG;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) || listen(fd, 1)) {
        int err = errno;
        close(fd);
        return err;
    }
    struct server *server = malloc(sizeof(*server));
    if (!server) { close(fd); return ENOMEM; }
    *server = (struct server){ fd, status, rates };
    pthread_t thread;
    int err = pthread_create(&thread, NULL, worker, server);
    if (err) { free(server); close(fd); return err; }
    pthread_detach(thread);
    return 0;
}
