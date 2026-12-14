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

typedef struct {
    uint32_t leveled, already_level, moving, constrained, changed_cells;
    uint32_t spread_before_mm, spread_after_mm; /* Max across leveled pools only. */
    uint64_t moved_litres; /* Sum of positive depth changes on 1 m² cells. */
} hydro_level_report;

/* Optional, explicit operation between ticks. All rates must be zero.
   Keep the wet footprint fixed. Do not pass aliased state, ground or report.
   A zero return leaves the simulation intact. See DEFORMATION_CONTRACT.md. */
static inline int hydro_water_level_pools(hydro_water_state *s, const uint16_t *ground,
                                          hydro_level_report *report) {
    if (!s || !ground || !report || s->side<2 || s->side>4097 || !s->depth ||
        !s->flow || !s->rates || !s->delta || !s->pending) return 0;
    const int n=s->side, cells=n*n, stride[4]={1,n,-1,-n};
    for (int i=0;i<cells;++i) {
        const hydro_rates r=s->rates[i];
        if (r.rain || r.spring || r.inflow || r.evaporation) return 0;
    }
    memset(report,0,sizeof(*report));
    /* Reuse the two per-tick scratch arrays. pending is a FIFO of cell
       indices and safe head ceilings. delta marks cells at enqueue time. */
    memset(s->delta,0,(size_t)cells*sizeof(int32_t));
    for (int start=0;start<cells;++start) {
        if (!s->depth[start] || s->delta[start]) continue;
        int count=1, moving=0;
        uint64_t total=0;
        int32_t low=INT32_MAX, high=0;
        s->pending[0].q[0]=start;
        s->delta[start]=1;
        for (int pos=0;pos<count;++pos) {
            const int i=s->pending[pos].q[0], x=i%n, z=i/n;
            const int valid[4]={x+1<n,z+1<n,x>0,z>0};
            const int32_t floor=10*(int32_t)ground[i], head=floor+s->depth[i];
            int32_t ceiling=floor+65535;
            total+=(uint64_t)head;
            if (head<low) low=head;
            if (head>high) high=head;
            for (int k=0;k<4;++k) if (valid[k]) {
                const int j=i+stride[k];
                const int32_t adjacent=10*(int32_t)ground[j]+s->depth[j];
                if (head>adjacent+1) moving=1;
                if (!s->depth[j]) {
                    if (ceiling>adjacent+1) ceiling=adjacent+1;
                } else if (!s->delta[j]) {
                    s->pending[count++].q[0]=j;
                    s->delta[j]=1;
                }
            }
            s->pending[pos].q[1]=ceiling;
        }
        if (moving) { ++report->moving; continue; }
        if (high-low<=1) { ++report->already_level; continue; }
        const int32_t target=(int32_t)(total/(uint64_t)count);
        int remainder=(int)(total%(uint64_t)count);
        int capacity=0, blocked=0;
        for (int pos=0;pos<count;++pos) {
            const int i=s->pending[pos].q[0];
            const int32_t limit=s->pending[pos].q[1];
            if (target<=10*(int32_t)ground[i] || target>limit) { blocked=1; break; }
            if (target<limit) ++capacity;
        }
        if (blocked || capacity<remainder) { ++report->constrained; continue; }
        ++report->leveled;
        if ((uint32_t)(high-low)>report->spread_before_mm) report->spread_before_mm=(uint32_t)(high-low);
        if (remainder) report->spread_after_mm=1;
        for (int pos=0;pos<count;++pos) {
            const int i=s->pending[pos].q[0];
            int32_t depth=target-10*(int32_t)ground[i];
            if (remainder && target<s->pending[pos].q[1]) { ++depth; --remainder; }
            if (depth!=s->depth[i]) ++report->changed_cells;
            if (depth>s->depth[i]) report->moved_litres+=(uint64_t)(depth-s->depth[i]);
            s->depth[i]=(uint16_t)depth;
            memset(&s->flow[i],0,sizeof(hydro_pipes));
        }
    }
    return 1;
}

typedef struct {
    uint64_t leveled_litres, edge_litres, relay_litres;
    uint32_t cycles, quiet, blocked_edges;
} hydro_settle_report;

static inline uint32_t hydro_water_settle_limit(int side) {
    if (side<2 || side>4097) return 0;
    const uint32_t budget=8388608u/(uint32_t)(side*side);
    return budget>64 ? 64 : (budget ? budget:1);
}

static inline int32_t hydro_settle_head(const hydro_water_state *s, const uint16_t *ground, int i) {
    return 10*(int32_t)ground[i]+s->depth[i];
}

/* Both endpoints have been checked. Intermediate relay cells have zero
   net flux. Only the endpoints need to wake the normal tick solver. */
static inline uint32_t hydro_settle_transfer(hydro_water_state *s, int from, int to, int32_t amount) {
    if (amount>s->depth[from]) amount=s->depth[from];
    if (amount>65535-s->depth[to]) amount=65535-s->depth[to];
    if (amount<=0) return 0;
    s->depth[from]=(uint16_t)(s->depth[from]-amount);
    s->depth[to]=(uint16_t)(s->depth[to]+amount);
    memset(&s->flow[from],0,sizeof(hydro_pipes));
    memset(&s->flow[to],0,sizeof(hydro_pipes));
    hydro_mark(&s->active,from%s->side,from/s->side);
    hydro_mark(&s->active,to%s->side,to/s->side);
    return (uint32_t)amount;
}

static inline void hydro_settle_sweep(hydro_water_state *s, const uint16_t *ground,
                                      int reverse, hydro_settle_report *result) {
    const int n=s->side, cells=n*n, offset[4]={1,n,-1,-n};
    for (int k=0;k<cells;++k) {
        const int i=reverse ? cells-1-k:k;
        for (int dir=0;dir<2;++dir) {
            const int axis=reverse ? 1-dir:dir;
            if (axis==0 ? i%n==n-1:i>=cells-n) continue;
            const int j=i+offset[axis];
            const int32_t drop=hydro_settle_head(s,ground,i)-hydro_settle_head(s,ground,j);
            if (drop>=-1 && drop<=1) continue;
            const int from=drop>0 ? i:j, to=drop>0 ? j:i;
            if (!s->depth[from]) continue;
            if (s->depth[to]==65535) { ++result->blocked_edges; continue; }
            result->edge_litres+=hydro_settle_transfer(s,from,to,(drop>0 ? drop:-drop)/2);
        }
    }
    /* A high cell can supply a lower neighbour across an exactly level
       connected sheet even when every adjacent difference is only 1 mm. */
    memset(s->delta,0,(size_t)cells*sizeof(int32_t));
    for (int k=0;k<cells;++k) {
        const int start=reverse ? cells-1-k:k;
        if (s->delta[start] || !s->depth[start]) continue;
        const int32_t level=hydro_settle_head(s,ground,start);
        int32_t high=level, low=level;
        int from=-1, to=-1, count=1;
        s->pending[0].q[0]=start;
        s->delta[start]=1;
        for (int pos=0;pos<count;++pos) {
            const int i=s->pending[pos].q[0], x=i%n, z=i/n;
            const int valid[4]={x+1<n,z+1<n,x>0,z>0};
            for (int dir=0;dir<4;++dir) if (valid[dir]) {
                const int j=i+offset[dir];
                const int32_t head=hydro_settle_head(s,ground,j);
                if (head==level && s->depth[j] && !s->delta[j]) {
                    s->pending[count++].q[0]=j;
                    s->delta[j]=1;
                } else if (head>high && s->depth[j]) {
                    high=head; from=j;
                } else if (head<low && s->depth[j]<65535) {
                    low=head; to=j;
                }
            }
        }
        if (from>=0 && to>=0) {
            const int32_t amount=high-level<level-low ? high-level:level-low;
            result->relay_litres+=hydro_settle_transfer(s,from,to,amount);
        }
    }
}

/* Explicit, bounded static solve. It may change the wet footprint, but
   never the total, tick or source ledger. Existing saved records suffice. */
static inline int hydro_water_settle(hydro_water_state *s, const uint16_t *ground,
                                     uint32_t cycles, hydro_settle_report *report) {
    if (!s || !ground || !report || !cycles || cycles>hydro_water_settle_limit(s->side)) return 0;
    hydro_settle_report result;
    memset(&result,0,sizeof(result));
    for (uint32_t pass=0;pass<cycles;++pass) {
        hydro_level_report level;
        /* The first call checks every rate before any mutation. All inputs
           and rates remain valid for the rest of the solve. */
        if (!hydro_water_level_pools(s,ground,&level)) return 0;
        const uint64_t before=result.edge_litres+result.relay_litres;
        result.leveled_litres+=level.moved_litres;
        result.blocked_edges=0;
        hydro_settle_sweep(s,ground,0,&result);
        hydro_settle_sweep(s,ground,1,&result);
        ++result.cycles;
        if (!level.moved_litres && result.edge_litres+result.relay_litres==before) {
            result.quiet=1;
            break;
        }
    }
    *report=result;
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

/* Resumable record, little endian on every host:
   0  "HWS1"   4  version 1   8  side   12  zero
   16 active x0, z0, x1, z1 (int32)   32 ticks, added, evaporated, removed (uint64)
   64 ground u16[n*n], depth u16[n*n], pipes int32[4*n*n], rates u16[4*n*n]
   end IEEE CRC-32 of every preceding byte (uint32).
   A state loaded from a record continues exactly as the saved one would have. */
#define HYDRO_WATER_SAVE_VERSION 1u
#define HYDRO_WATER_SAVE_HEADER 64u

static inline size_t hydro_water_save_size(int n) {
    if (n<2 || n>4097) return 0;
    return HYDRO_WATER_SAVE_HEADER+(size_t)n*(size_t)n*28u+4u;
}
static inline void hydro_put(uint8_t **p, uint64_t value, int bytes) {
    for (int i=0;i<bytes;++i) *(*p)++=(uint8_t)(value>>(8*i));
}
static inline uint64_t hydro_get(const uint8_t **p, int bytes) {
    uint64_t value=0;
    for (int i=0;i<bytes;++i) value|=(uint64_t)*(*p)++<<(8*i);
    return value;
}
/* Write the state and its caller-owned ground. size must equal hydro_water_save_size(side). */
static inline int hydro_water_save(const hydro_water_state *s, const uint16_t *ground,
                                   uint8_t *out, size_t size) {
    if (!s || !s->depth || !ground || !out || size!=hydro_water_save_size(s->side)) return 0;
    const size_t count=(size_t)s->side*(size_t)s->side;
    uint8_t *p=out;
    memcpy(p,"HWS1",4); p+=4;
    hydro_put(&p,HYDRO_WATER_SAVE_VERSION,4);
    hydro_put(&p,(uint32_t)s->side,4);
    hydro_put(&p,0,4);
    hydro_put(&p,(uint32_t)s->active.x0,4); hydro_put(&p,(uint32_t)s->active.z0,4);
    hydro_put(&p,(uint32_t)s->active.x1,4); hydro_put(&p,(uint32_t)s->active.z1,4);
    hydro_put(&p,s->ticks,8); hydro_put(&p,s->added,8);
    hydro_put(&p,s->evaporated,8); hydro_put(&p,s->removed,8);
    for (size_t i=0;i<count;++i) hydro_put(&p,ground[i],2);
    for (size_t i=0;i<count;++i) hydro_put(&p,s->depth[i],2);
    for (size_t i=0;i<count;++i) for (int k=0;k<4;++k) hydro_put(&p,(uint32_t)s->flow[i].q[k],4);
    for (size_t i=0;i<count;++i) {
        hydro_put(&p,s->rates[i].rain,2); hydro_put(&p,s->rates[i].spring,2);
        hydro_put(&p,s->rates[i].evaporation,2); hydro_put(&p,s->rates[i].inflow,2);
    }
    hydro_put(&p,hydro_water_crc32(out,(size_t)(p-out)),4);
    return 1;
}
/* Side stored in a record of the given length, or 0 when the header does not fit. */
static inline int hydro_water_saved_side(const uint8_t *in, size_t size) {
    if (!in || size<HYDRO_WATER_SAVE_HEADER+4u || memcmp(in,"HWS1",4)) return 0;
    const uint8_t *p=in+4;
    if (hydro_get(&p,4)!=HYDRO_WATER_SAVE_VERSION) return 0;
    const uint64_t n=hydro_get(&p,4);
    if (n<2 || n>4097 || hydro_get(&p,4)!=0 || size!=hydro_water_save_size((int)n)) return 0;
    return (int)n;
}
/* Initialise fresh storage from a record and copy its ground to side*side samples.
   A zero result means a damaged or unsupported record. s is then left zeroed and
   ground is untouched. */
static inline int hydro_water_load(hydro_water_state *s, uint16_t *ground, const uint8_t *in, size_t size) {
    if (!s) return 0;
    memset(s,0,sizeof(*s));
    const int n=hydro_water_saved_side(in,size);
    if (!n || !ground) return 0;
    const uint8_t *p=in+size-4;
    if (hydro_get(&p,4)!=hydro_water_crc32(in,size-4)) return 0;
    p=in+16;
    hydro_region active;
    active.x0=(int)(int32_t)hydro_get(&p,4); active.z0=(int)(int32_t)hydro_get(&p,4);
    active.x1=(int)(int32_t)hydro_get(&p,4); active.z1=(int)(int32_t)hydro_get(&p,4);
    const int empty=active.x0==0 && active.z0==0 && active.x1==0 && active.z1==0;
    if (!empty && (active.x0<0 || active.z0<0 || active.x1>n || active.z1>n ||
        active.x1<=active.x0 || active.z1<=active.z0)) return 0;
    const size_t count=(size_t)n*(size_t)n;
    /* Only perimeter cells may carry inflow, as hydro_water_source requires. */
    const uint8_t *r=in+HYDRO_WATER_SAVE_HEADER+count*20u;
    for (size_t i=0;i<count;++i) {
        const int x=(int)(i%(size_t)n), z=(int)(i/(size_t)n);
        if ((r[8*i+6] || r[8*i+7]) && x && x!=n-1 && z && z!=n-1) return 0;
    }
    if (!hydro_water_init(s,n,0)) return 0;
    s->active=active;
    s->ticks=hydro_get(&p,8); s->added=hydro_get(&p,8);
    s->evaporated=hydro_get(&p,8); s->removed=hydro_get(&p,8);
    for (size_t i=0;i<count;++i) ground[i]=(uint16_t)hydro_get(&p,2);
    for (size_t i=0;i<count;++i) s->depth[i]=(uint16_t)hydro_get(&p,2);
    for (size_t i=0;i<count;++i) for (int k=0;k<4;++k) s->flow[i].q[k]=(int32_t)(uint32_t)hydro_get(&p,4);
    for (size_t i=0;i<count;++i) {
        s->rates[i].rain=(uint16_t)hydro_get(&p,2); s->rates[i].spring=(uint16_t)hydro_get(&p,2);
        s->rates[i].evaporation=(uint16_t)hydro_get(&p,2); s->rates[i].inflow=(uint16_t)hydro_get(&p,2);
    }
    return 1;
}
#endif
