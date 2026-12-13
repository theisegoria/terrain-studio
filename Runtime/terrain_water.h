#ifndef TERRAIN_WATER_H
#define TERRAIN_WATER_H
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Header-only C99. The caller owns the square ground grid (cm). Water uses mm.
   Rectangles are half-open. Pass hydro_water_auto() unless ground changed externally. */
typedef struct { int x0, z0, x1, z1; } hydro_region;
typedef struct { int32_t q[4]; } hydro_pipes; /* E, S, W, N. Low three bits carry fractions. */
typedef struct { uint16_t rain, spring, evaporation, inflow; } hydro_rates;
typedef struct {
    int side;
    hydro_region active;
    uint16_t *depth;
    hydro_pipes *flow;
    hydro_rates *rates;
    int32_t *delta;
    hydro_pipes *pending;
    uint64_t ticks, added, evaporated, removed;
} hydro_water_state;

static inline hydro_region hydro_water_auto(void) {
    hydro_region r = {0,0,0,0};
    return r;
}
static inline void hydro_mark(hydro_region *r, int x, int z) {
    if (r->x1 <= r->x0 || r->z1 <= r->z0) {
        r->x0=x; r->x1=x+1; r->z0=z; r->z1=z+1;
        return;
    }
    if (x < r->x0) r->x0=x;
    if (z < r->z0) r->z0=z;
    if (x >= r->x1) r->x1=x+1;
    if (z >= r->z1) r->z1=z+1;
}
static inline hydro_region hydro_expand(hydro_region r, int n) {
    if (r.x0 > 0) --r.x0;
    if (r.z0 > 0) --r.z0;
    if (r.x1 < n) ++r.x1;
    if (r.z1 < n) ++r.z1;
    return r;
}
static inline void hydro_water_destroy(hydro_water_state *s) {
    if (!s) return;
    free(s->depth); free(s->flow); free(s->rates); free(s->delta); free(s->pending);
    memset(s,0,sizeof(*s));
}
/* Initialise fresh storage only. A null depth gives a dry start. */
static inline int hydro_water_init(hydro_water_state *s, int n, const uint16_t *depth) {
    if (!s || n<2 || n>4097) return 0;
    memset(s,0,sizeof(*s));
    s->side=n;
    size_t count=(size_t)n*n;
    s->depth=(uint16_t*)calloc(count,sizeof(uint16_t));
    s->flow=(hydro_pipes*)calloc(count,sizeof(hydro_pipes));
    s->pending=(hydro_pipes*)calloc(count,sizeof(hydro_pipes));
    s->rates=(hydro_rates*)calloc(count,sizeof(hydro_rates));
    s->delta=(int32_t*)calloc(count,sizeof(int32_t));
    if (!s->depth || !s->flow || !s->pending || !s->rates || !s->delta) {
        hydro_water_destroy(s); return 0;
    }
    if (depth) for (int i=0;i<n*n;++i) if (depth[i]) {
        s->depth[i]=depth[i];
        hydro_mark(&s->active,i%n,i/n);
    }
    return 1;
}
static inline uint64_t hydro_water_total(const hydro_water_state *s) {
    uint64_t total=0;
    for (int i=0;i<s->side*s->side;++i) total+=s->depth[i];
    return total;
}
static inline int hydro_water_source(hydro_water_state *s, int i, hydro_rates r) {
    const int n=s->side;
    if (i<0 || i>=n*n) return 0;
    if (r.inflow && i%n && i%n!=n-1 && i/n && i/n!=n-1) return 0;
    s->rates[i]=r;
    hydro_mark(&s->active,i%n,i/n);
    return 1;
}
/* Return cut centimetres (10 litres per cm), -1 for an invalid index. */
static inline int hydro_water_dig(hydro_water_state *s, uint16_t *ground, int i, uint16_t cm) {
    if (!ground || i<0 || i>=s->side*s->side) return -1;
    int cut=ground[i]<cm ? ground[i] : cm;
    if (!cut) return 0;
    ground[i]=(uint16_t)(ground[i]-cut);
    s->removed+=s->depth[i];
    s->depth[i]=0;
    memset(&s->flow[i],0,sizeof(hydro_pipes));
    hydro_mark(&s->active,i%s->side,i/s->side);
    return cut;
}

/* One 50 ms tick. A zero result leaves depth, flux, active bounds and totals intact.
   The optional dirty region grows the active set. Pass the full map for reference. */
static inline int hydro_water_step(hydro_water_state *s, const uint16_t *ground, hydro_region dirty) {
    if (!s || !s->depth || !ground) return 0;
    const int n=s->side;
    if (dirty.x0<0 || dirty.z0<0 || dirty.x1>n || dirty.z1>n ||
        dirty.x1<dirty.x0 || dirty.z1<dirty.z0) return 0;
    hydro_region work=s->active, next=hydro_water_auto();
    if (dirty.x1>dirty.x0 && dirty.z1>dirty.z0) {
        hydro_mark(&work,dirty.x0,dirty.z0);
        hydro_mark(&work,dirty.x1-1,dirty.z1-1);
    }
    if (work.x1<=work.x0) { ++s->ticks; return 1; }
    work=hydro_expand(work,n);
    const hydro_region affected=hydro_expand(work,n);
    for (int z=affected.z0;z<affected.z1;++z)
        memset(s->delta+z*n+affected.x0,0,(size_t)(affected.x1-affected.x0)*sizeof(int32_t));
    const int stride[4]={1,n,-1,-n};
    for (int z=work.z0;z<work.z1;++z) for (int x=work.x0;x<work.x1;++x) {
        const int i=z*n+x;
        hydro_pipes *p=s->pending+i;
        memset(p,0,sizeof(*p));
        if (!s->depth[i]) continue;
        const int32_t head=10*(int32_t)ground[i]+s->depth[i];
        const int valid[4]={x+1<n,z+1<n,x>0,z>0};
        int32_t sum=0;
        for (int k=0;k<4;++k) if (valid[k]) {
            const int j=i+stride[k];
            const int32_t drop=head-10*(int32_t)ground[j]-s->depth[j];
            if (drop>1) {
                p->q[k]=drop+(s->flow[i].q[k]&7);
                sum+=p->q[k];
            }
        }
        if (!sum) continue;
        hydro_mark(&next,x,z);
        const int32_t budget=8*(int32_t)s->depth[i];
        for (int k=0;k<4;++k) if (p->q[k]) {
            if (sum>budget) p->q[k]=(int32_t)((int64_t)p->q[k]*budget/sum);
            const int32_t amount=p->q[k]/8;
            s->delta[i]-=amount;
            s->delta[i+stride[k]]+=amount;
        }
    }
    uint64_t added=0, evaporated=0;
    for (int z=affected.z0;z<affected.z1;++z) for (int x=affected.x0;x<affected.x1;++x) {
        const int i=z*n+x;
        hydro_rates r=s->rates[i];
        const int32_t supply=(int32_t)r.rain+r.spring+r.inflow;
        int32_t water=s->depth[i]+s->delta[i]+supply;
        const int32_t loss=water<r.evaporation ? water : r.evaporation;
        water-=loss;
        if (water<0 || water>65535) return 0;
        added+=(uint64_t)supply; evaporated+=(uint64_t)loss;
        if (supply || r.evaporation || water!=s->depth[i]) hydro_mark(&next,x,z);
        s->delta[i]=water;
    }
    for (int z=work.z0;z<work.z1;++z)
        memcpy(s->flow+z*n+work.x0,s->pending+z*n+work.x0,(size_t)(work.x1-work.x0)*sizeof(hydro_pipes));
    for (int z=affected.z0;z<affected.z1;++z) for (int x=affected.x0;x<affected.x1;++x)
        s->depth[z*n+x]=(uint16_t)s->delta[z*n+x];
    s->active=next; s->added+=added; s->evaporated+=evaporated; ++s->ticks;
    return 1;
}

static inline uint32_t hydro_water_crc32(const uint8_t *data, size_t count) {
    uint32_t crc=UINT32_MAX;
    for (size_t i=0;i<count;++i) {
        crc^=data[i];
        for (int k=0;k<8;++k) crc=(crc>>1)^((crc&1) ? 0xedb88320u : 0u);
    }
    return ~crc;
}
#endif
