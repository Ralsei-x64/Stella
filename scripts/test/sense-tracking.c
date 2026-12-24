// Synthetic calibrated stereo observations. No camera, headset or SDK required.
#include "sense_tracking.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct sense_vec vec;
static uint8_t ld[SENSE_LD_BYTES];

static void put(uint8_t *p, uint32_t v)
{
    p[0]=v; p[1]=v>>8; p[2]=v>>16; p[3]=v>>24;
}

static void begin(uint32_t frame)
{
    memset(ld, 0, sizeof(ld));
    ld[0]='L'; ld[1]='D';
    put(ld+4,sizeof(ld));
    put(ld+16,508u | 508u<<16);
    put(ld+20,frame);
}

static void add_spot(unsigned cam, int u, int v)
{
    if (u < 3 || u > 504 || v < 3 || v > 504) return;
    uint8_t *count = ld + 64 + cam*9220;
    unsigned n = (*count)++;
    assert(n < 250);
    uint8_t *r = count + 4 + 36*n;
    put(r,1);
    put(r+4,(uint32_t)(u-2) | ((uint32_t)(u+2)<<16));
    put(r+8,(uint32_t)(v-2) | ((uint32_t)(v+2)<<16));
}

// Independently project a point through a nominal pair tilted down 30
// degrees and splayed by 15 degrees. Round to the nearest sensor bin.
static void project(unsigned cam, vec p)
{
    double sign = cam ? 1 : -1;
    double x=p.x-sign*.0395, y=p.y+.0395, z=p.z+.081;
    double a=.8660254*y-.5*z, b=.5*y+.8660254*z;
    double u=.9659258*x+sign*.258819*b, v=a, w=sign*.258819*x-.9659258*b;
    double r=hypot(u,v), angle=atan2(r,w), t=angle*angle;
    double scale=190*angle*(1+t*(.0266+t*(-.0131+t*(.0061-.0019*t)))) / fmax(r,1e-9);
    add_spot(cam, lround(254+scale*u), lround(254-scale*v));
}

static void ring(vec p, unsigned eyes)
{
    for (unsigned i=0; i<9; i++) {
        float t=i*6.2831853f/9;
        vec q={p.x+.058f*cosf(t), p.y+.058f*sinf(t), p.z+.035f};
        for (unsigned cam=0;cam<eyes;cam++) project(cam,q);
    }
}

static float dist(vec a, vec b)
{
    return hypotf(hypotf(a.x-b.x,a.y-b.y),a.z-b.z);
}

static double error_sum;
static int samples;
static void test_motion(void)
{
    struct sense_tracker tracker = {0};
    struct sense_observation o[2] = {0};
    int64_t now = INT64_C(10000000000);
    // The simulated clocks have different transport delays. Start near
    // the frame counter rollover, lock, then cross both hands in view.
    const int delays[2]={2850000,-1500000};
    unsigned hits[2]={0};
    for (unsigned i=0; i<300; ++i,now+=16683333) {
        uint32_t frame = UINT32_MAX - 55 + i;
        begin(frame);
        for (unsigned c=0; c<2; c++) {
            add_spot(c,50,160);
            add_spot(c,70,180);
        }
        float t=fminf(1,fmaxf(0,((int)i-110)/120.0f));
        vec actual[2]={{-.16f+.32f*t,-.22f+.1f*t,-.57f+.13f*t},
                       {.17f-.34f*t,-.16f-.12f*t,-.48f-.18f*t}};
        for (int hand=0;hand<2;++hand) {
            int64_t flash=o[hand].flash_ns;
            int64_t dt=now-flash-delays[hand];
            if (flash && dt >= -1050000 && llabs((int64_t)remainder((double)dt,33366666)) <= 1050000)
                ring(actual[hand],2);
        }
        assert(sense_process(&tracker,ld,sizeof(ld),now));
        for (int hand=0;hand<2;++hand) {
            bool active=sense_query(&tracker,hand,now+2000000,&o[hand]);
            if (active && o[hand].sample_ns==now) {
                float err=dist(o[hand].center,actual[hand]);
                assert((frame&1u)==(unsigned)hand);
                assert(err < .068f);
                error_sum += err;
                ++samples;
                ++hits[hand];
            }
        }
    }
    printf("Measured %d synthetic positions, L %u, R %u\n",samples,hits[0],hits[1]);
    assert(hits[0] > 96 && hits[1] > 96);
    assert(error_sum/samples < .030);
    printf("Mean error on synthetic ring centres %.1f mm\n",1000*error_sum/samples);
    assert(!sense_query(&tracker,0,now+200000000,&o[0]));
    assert(!o[0].flash_ns && !o[0].detector_live);
    assert(!sense_query(&tracker,1,now+200000000,&o[1]));
    assert(!sense_query(&tracker,2,now+200000000,&o[0]));
}

static void test_loss_and_recovery(void)
{
    // No second controller is required to acquire the first. Sweep a
    // complete clock cycle including offsets near the other hand's slot.
    for (int delay = -16; delay <= 16; delay += 2) {
        struct sense_tracker t = {0};
        struct sense_observation o = {0};
        int64_t now = INT64_C(10000000000);
        bool acquired = false, recovered = false;
        for (int i=0; i<675; ++i, now+=16683333) {
            begin(i);
            double dt = (double)(now - o.flash_ns) - delay*1e6;
            bool covered = i >= 300 && i < 350;
            if (o.flash_ns && dt >= -1050000 && fabs(remainder(dt,33366666)) <= 1050000)
                ring((vec){.12f,-.23f,-.50f}, covered ? 1 : 2);
            assert(sense_process(&t,ld,sizeof(ld),now));
            bool ok = sense_query(&t,1,now,&o);
            if (ok) {
                assert(o.sample_ns > 0 && o.inliers >= 4);
                if (i < 300) acquired = true;
                if (i > 350) recovered = true;
            }
            if (i > 310 && i < 350) assert(!ok);
        }
        assert(acquired && recovered);
    }
}

static void test_rejection(void)
{
    struct sense_tracker t = {0};
    struct sense_observation o;
    begin(0);
    assert(!sense_process(&t,ld,32,1000));
    ld[0]='X';
    assert(!sense_process(&t,ld,sizeof(ld),1000));
    begin(1);
    put(ld+64,257);
    assert(!sense_process(&t,ld,sizeof(ld),1000));
    begin(2);
    put(ld+64+9220,0xffffffff);
    assert(!sense_process(&t,ld,sizeof(ld),1000));
    for (int i=0; i<160; i++) {
        int64_t now=INT64_C(2000000000)+i*INT64_C(16683333);
        begin(i+3);
        // Fixed ring-shaped room lights on both cameras. Moving spots
        // visible in only one camera must not turn them into a hand.
        ring((vec){.15f,-.19f,-.58f},2);
        if (i%2 == 0) ring((vec){-.18f,-.21f,-.58f},1);
        assert(sense_process(&t,ld,sizeof(ld),now));
        assert(!sense_process(&t,ld,sizeof(ld),now));
        assert(!sense_query(&t,0,now,&o));
        assert(o.detector_live);
    }
}

int main(void)
{
    test_motion();
    test_rejection();
    test_loss_and_recovery();
    return 0;
}

