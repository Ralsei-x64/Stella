// SPDX-License-Identifier: BSL-1.0
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct xrt_device;

struct sense_vec {
    float x, y, z;
};

struct sense_observation {
    struct sense_vec center; // metres from the headset, +X right, +Y up, -Z forward
    int64_t sample_ns;
    int64_t flash_ns; // first pulse centre, in host monotonic time. Zero disables the ring.
    unsigned inliers;
    bool detector_live;
};

struct sense_track {
    struct sense_observation out;
    int64_t requested_ns;
    uint32_t started;
    uint32_t last_hit;
    unsigned hits;
    int step;
    int phase_us;
    bool locked;
};

enum { SENSE_MAX_SPOTS = 48, SENSE_LD_BYTES = 36944 };

struct sense_view {
    struct sense_vec ray[SENSE_MAX_SPOTS];
    unsigned count;
};

struct sense_tracker {
    struct sense_track hands[2];
    struct sense_view previous[2];
    uint32_t last_frame;
    int64_t last_time;
    int search; // 0 idle, 1 left, 2 right
    unsigned next;
};

// One LD packet contains bounding boxes only. No image buffer is needed.
bool sense_process(struct sense_tracker *t, const uint8_t *packet, size_t len, int64_t exposure_ns);
bool sense_query(struct sense_tracker *t, unsigned hand, int64_t now, struct sense_observation *out);

// Monado entry points. Only the SteamVR pose threads call these.
bool stella_sense_query(struct xrt_device *hmd, unsigned hand, int64_t now, struct sense_observation *out);
void stella_sense_flash(struct xrt_device *controller, int64_t center_ns, int64_t now);

#ifdef __cplusplus
}
#endif

