// SPDX-License-Identifier: BSL-1.0
// Stereo tracking of the PS VR2 Sense rings using the headset's LD endpoint.
#include "sense_tracking.h"
#include <math.h>
#include <string.h>

typedef struct sense_vec vec;

static inline vec add(vec a, vec b) { return (vec){a.x+b.x, a.y+b.y, a.z+b.z}; }
static inline vec sub(vec a, vec b) { return (vec){a.x-b.x, a.y-b.y, a.z-b.z}; }
static inline vec mul(vec a, float f) { return (vec){a.x*f, a.y*f, a.z*f}; }
static inline float dot(vec a, vec b) { return a.x*b.x + a.y*b.y + a.z*b.z; }
static inline float length2(vec v) { return dot(v,v); }
static inline vec unit(vec v) { return mul(v, 1.0f / sqrtf(fmaxf(length2(v), 1e-12f))); }
static inline unsigned u16(const uint8_t *b) { return b[0] | (unsigned)b[1] << 8; }
static inline uint32_t u32(const uint8_t *b) { return u16(b) | (uint32_t)u16(b + 2) << 16; }

// Nominal lower camera pair. The 508 x 508 detector is half the linear
// resolution of the 1016 x 1016 fisheye. See README for geometry sources.
static const struct camera {
    vec origin, right, up, back;
    float cx, cy, focal;
} cameras[2] = {
    {{-.0400f,-.0392f,-.0809f}, {.964895f,-.130462f,-.227942f},
     {-.000488f,.867008f,-.498294f}, {.262636f,.480913f,.836508f}, 254.17f,254.13f,189.42f},
    {{.0390f,-.0397f,-.0806f}, {.966355f,.122558f,.226138f},
     {.007422f,.865530f,-.500801f}, {-.257106f,.485630f,.835500f}, 253.80f,254.37f,190.47f},
};

static vec bearing(const struct camera *c, float u, float v)
{
    float x = u - c->cx, y = c->cy - v;
    float r = sqrtf(x*x + y*y);
    float theta = r / c->focal;
    // Invert the radial fisheye polynomial in radians.
    for (int i = 0; i < 4; ++i) {
        float a = theta * theta;
        float k = 1 + a * (.02659f + a * (-.01311f + a * (.00612f - a * .00190f)));
        theta = r / (c->focal * k);
    }
    vec xy = add(mul(c->right,x), mul(c->up,y));
    return unit(sub(mul(xy, sinf(theta) / fmaxf(r, 1e-6f)), mul(c->back,cosf(theta))));
}

static bool decode(const uint8_t *b, size_t len, struct sense_view *views)
{
    if (len != SENSE_LD_BYTES || b[0] != 'L' || b[1] != 'D' ||
        u32(b+4) != len || u16(b+16) != 508 || u16(b+18) != 508) {
        return false;
    }
    // Header, then four counts followed by 256 fixed-size records each.
    for (unsigned eye = 0; eye < 2; ++eye) {
        const uint8_t *p = b + 64 + eye * (4 + 256 * 36);
        unsigned n = u32(p);
        if (n > 256) return false;
        p += 4;
        for (unsigned i = 0; i < n && views[eye].count < SENSE_MAX_SPOTS; ++i, p += 36) {
            int x = u16(p+4), x1 = u16(p+6), y = u16(p+8), y1 = u16(p+10);
            int w = x1-x+1, h = y1-y+1;
            if (x1 >= 508 || y1 >= 508 || w < 2 || h < 2 || w > 24 || h > 24 ||
                w > 3*h || h > 3*w) continue;
            views[eye].ray[views[eye].count++] = bearing(&cameras[eye], (x+x1)*.5f, (y+y1)*.5f);
        }
    }
    return true;
}

// Each hand flashes on alternate frames. Subtract steady room lights and
// reflections before stereo matching. Never subtract the same hand after a drop.
static void foreground(struct sense_view *v, const struct sense_view *previous)
{
    unsigned count = 0;
    for (unsigned i = 0; i < v->count; ++i) {
        vec ray = v->ray[i];
        bool repeated = false;
        for (unsigned j = 0; j < previous->count; ++j) {
            if (length2(sub(ray, previous->ray[j])) < .00014f) {
                repeated = true;
                break;
            }
        }
        if (!repeated) v->ray[count++] = ray;
    }
    v->count = count;
}

struct match {
    vec point;
    float error;
    unsigned left, right;
};

// Closest approach of two rays. Reject backwards, nearly parallel and
// poorly intersecting pairs before comparing their 3D neighbourhoods.
static bool intersect(vec a, vec b, struct match *m)
{
    vec baseline = sub(cameras[1].origin, cameras[0].origin);
    float c = dot(a,b), d = 1 - c*c;
    if (d < .0015f) return false;
    float da = dot(a,baseline), db = dot(b,baseline);
    float l = (da - c*db) / d, r = (c*da - db) / d;
    if (l < .09f || r < .09f || l > 1.40f || r > 1.40f) return false;
    vec p = add(cameras[0].origin,mul(a,l)), q = add(cameras[1].origin,mul(b,r));
    float tolerance = .002f + .009f * (l + r);
    m->error = length2(sub(p,q)) / (tolerance*tolerance);
    m->point = mul(add(p,q),.5f);
    return m->error < 1 && m->point.z < -.12f;
}

// Score one-to-one correspondences around a common centre. A single
// reflection or a single LED matched to several others cannot create a pose.
static unsigned locate(const struct sense_view *v, const vec *prior, vec *center)
{
    enum { MAX_PAIRS = 192 };
    struct match pairs[MAX_PAIRS];
    unsigned count = 0;
    for (unsigned i = 0; i < v[0].count; ++i) {
        for (unsigned j = 0; j < v[1].count; ++j) {
            struct match p = {.left=i, .right=j};
            if (!intersect(v[0].ray[i],v[1].ray[j],&p)) continue;
            if (count == MAX_PAIRS) return 0; // ambiguous scene
            unsigned k = count++;
            while (k && pairs[k-1].error > p.error) {
                pairs[k] = pairs[k-1];
                --k;
            }
            pairs[k] = p;
        }
    }
    float best = -1;
    unsigned inliers = 0;
    const float radius = .068f; // radius of the Sense LED constellation
    for (unsigned i = 0; i < count; ++i) {
        vec points[SENSE_MAX_SPOTS], mean = {0};
        uint64_t used_l = 0, used_r = 0;
        unsigned n = 0;
        float error = 0;
        for (unsigned j = 0; j < count; ++j) {
            struct match p = pairs[j];
            if (length2(sub(p.point,pairs[i].point)) > .142f*.142f) continue;
            uint64_t l = UINT64_C(1)<<p.left, r = UINT64_C(1)<<p.right;
            if ((used_l&l) || (used_r&r)) continue;
            used_l |= l;
            used_r |= r;
            points[n++] = p.point;
            mean = add(mean,p.point);
            error += p.error;
        }
        if (n < 4) continue;
        mean = mul(mean,1.0f/n);
        float variance = 0;
        for (unsigned j = 0; j < n; ++j) variance += length2(sub(points[j],mean));
        variance /= n;
        if (variance < .015f*.015f || variance > .082f*.082f) continue;

        // The visible LEDs lie on the near hemisphere. For points on a
        // sphere, variance + squared centroid offset = squared radius.
        vec away = unit(sub(mean,mul(add(cameras[0].origin,cameras[1].origin),.5f)));
        vec pos = add(mean, mul(away,sqrtf(fmaxf(0, radius*radius-variance))));
        // Refine the centre against the measured shell. Damping keeps
        // a partial arc from pulling the solution through the ring.
        for (int iteration = 0; iteration < 4; ++iteration) {
            vec correction = {0};
            for (unsigned j = 0; j < n; ++j) {
                vec d = sub(points[j],pos);
                float len = sqrtf(length2(d));
                float err = fminf(.022f, fmaxf(-.022f, len-radius));
                correction = add(correction,mul(d,err / fmaxf(len,1e-5f)));
            }
            pos = add(pos,mul(correction,1.5f/n));
        }
        float residual = 0;
        for (unsigned j = 0; j < n; ++j) {
            float e = sqrtf(length2(sub(points[j],pos))) - radius;
            residual += e*e;
        }
        residual = sqrtf(residual/n);
        if (residual > .029f) continue;
        float score = n - .4f*error - 44*residual;
        if (prior) score -= fminf(4, 22*sqrtf(length2(sub(*prior,pos))));
        if (score > best) {
            best = score;
            inliers = n;
            *center = pos;
        }
    }
    return inliers;
}

// Alternating detector frames give each hand its own 29.97 Hz optical
// measurements. Controller time is independent of the USB video clock.
// Start one ring at a time and search phase until two matching exposures
// confirm the slot. The controller then repeats the pulse in hardware.
static void schedule(struct sense_track *h, unsigned hand, uint32_t frame, int64_t now)
{
    int offset = h->step == 0 ? 0 : (h->step+1)/2 * ((h->step&1) ? 1 : -1);
    int phase = h->phase_us + offset * 1450;
    if (phase > 16683) phase -= 33367;
    if (phase < -16683) phase += 33367;
    h->out.flash_ns = now + (4 + ((frame ^ hand) & 1)) * INT64_C(16683333) + phase*1000;
    h->started = frame;
    h->hits = 0;
}

bool sense_process(struct sense_tracker *t, const uint8_t *packet, size_t len, int64_t now)
{
    struct sense_view v[2] = {0};
    if (!decode(packet,len,v)) return false;
    uint32_t frame = u32(packet+20);
    if (t->last_time && (now <= t->last_time || frame == t->last_frame)) return false;
    bool fresh = !t->last_time || now-t->last_time > 250000000 || frame-t->last_frame > 16;
    if (fresh) {
        t->search = 0;
        for (int i=0; i<2; ++i) {
            int64_t requested = t->hands[i].requested_ns;
            t->hands[i] = (struct sense_track){.requested_ns=requested};
        }
    }
    for (unsigned i=0; i<2; ++i) {
        struct sense_view raw = v[i];
        if (!fresh && frame-t->last_frame == 1) foreground(&v[i], &t->previous[i]);
        t->previous[i] = raw;
    }
    t->last_time = now;
    t->last_frame = frame;

    for (int i=0; i<2; ++i) {
        struct sense_track *h = &t->hands[i];
        if (!h->requested_ns || now - h->requested_ns > 250000000) {
            if (t->search == i+1) t->search = 0;
            *h = (struct sense_track){0};
        } else if (h->locked && frame-h->last_hit > 18) {
            h->locked = false;
            h->step = 0;
            h->out.flash_ns = 0;
        }
    }

    unsigned slot = frame&1;
    struct sense_track *h = &t->hands[slot];
    if (h->out.flash_ns && now >= h->out.flash_ns - 18000000) {
        vec point = {0};
        const vec *prior = h->locked ? &h->out.center : NULL;
        unsigned n = locate(v, prior, &point);
        if (n >= 4) {
            if (frame-h->last_hit > 4 || length2(sub(point,h->out.center)) > .22f*.22f) h->hits = 0;
            h->last_hit = frame;
            h->hits++;
            h->out.center = point;
            if (!h->locked && h->hits >= 2) {
                h->locked = true;
                h->phase_us = (int)((h->out.flash_ns - now) % INT64_C(33366666) / 1000);
                if (h->phase_us < -16683) h->phase_us += 33367;
                if (h->phase_us > 16683) h->phase_us -= 33367;
                t->search = 0;
            }
            if (h->locked) {
                h->out.sample_ns = now;
                h->out.inliers = n;
            }
        }
    }

    if (t->search) {
        unsigned hand = t->search-1;
        struct sense_track *s = &t->hands[hand];
        if (frame - s->started >= 11) {
            s->out.flash_ns = 0;
            s->step = (s->step+1) % 23;
            // Give an unseen hand another chance without starving its partner.
            if (s->step % 4 == 0) t->search = 0;
            else schedule(s,hand,frame,now);
        }
    }
    if (!t->search) {
        for (unsigned j=0; j<2; ++j) {
            unsigned hand = (t->next+j)&1;
            struct sense_track *s = &t->hands[hand];
            if (!s->requested_ns || s->locked) continue;
            t->search = hand+1;
            t->next = hand^1;
            schedule(s,hand,frame,now);
            break;
        }
    }
    return true;
}

bool sense_query(struct sense_tracker *t, unsigned hand, int64_t now, struct sense_observation *out)
{
    *out = (struct sense_observation){0};
    if (hand > 1) return false;
    struct sense_track *s = &t->hands[hand];
    s->requested_ns = now;
    if (!t->last_time || now - t->last_time > 150000000) return false;
    *out = s->out;
    out->detector_live = true;
    return s->locked && out->sample_ns && now-out->sample_ns <= 130000000;
}

