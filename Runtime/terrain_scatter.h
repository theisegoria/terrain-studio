#ifndef TERRAIN_SCATTER_H
#define TERRAIN_SCATTER_H
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* C99, IEEE binary32. Validate the 1.2 manifest, byte counts and CRCs before
   using this view. The caller retains the supplied byte buffers. */
typedef struct {
    const uint8_t *instances, *classes, *cells;
    size_t count;
    uint32_t width, class_count;
} terrain_scatter_view;
typedef struct {
    float x, y, z, yaw, scale;
    uint32_t support;
    uint16_t class_index;
} terrain_scatter_instance;

static inline uint32_t terrain_scatter_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24);
}
static inline float terrain_scatter_f32(const uint8_t *p) {
    uint32_t value=terrain_scatter_u32(p);
    float result=0;
    if (sizeof(result)==4) memcpy(&result,&value,4);
    return result;
}
static inline int terrain_scatter_init(terrain_scatter_view *view, uint32_t width, uint32_t class_count,
                                       const uint8_t *instances, size_t instance_bytes,
                                       const uint8_t *classes, size_t class_bytes,
                                       const uint8_t *cells, size_t cell_bytes) {
    const size_t count=instance_bytes/20;
    if (!view || sizeof(float)!=4 || width<2 || width>4097 || class_count==0 || class_count>32 ||
        count>1000000 || instance_bytes%20 || class_bytes!=2*count || cell_bytes!=4*count ||
        (count && (!instances || !classes || !cells))) return 0;
    view->instances=instances; view->classes=classes; view->cells=cells;
    view->count=count; view->width=width; view->class_count=class_count;
    return 1;
}
static inline int terrain_scatter_read(const terrain_scatter_view *view, size_t i, terrain_scatter_instance *out) {
    if (!view || !out || i>=view->count) return 0;
    const uint8_t *v=view->instances+20*i;
    terrain_scatter_instance p;
    p.x=terrain_scatter_f32(v); p.y=terrain_scatter_f32(v+4); p.z=terrain_scatter_f32(v+8);
    p.yaw=terrain_scatter_f32(v+12); p.scale=terrain_scatter_f32(v+16);
    p.class_index=(uint16_t)(view->classes[2*i] | ((uint16_t)view->classes[2*i+1]<<8));
    p.support=terrain_scatter_u32(view->cells+4*i);
    const uint32_t n=view->width;
    if (p.class_index>=view->class_count || p.support>=n*n || p.support%n>=n-1 || p.support/n>=n-1 ||
        p.x!=(float)(p.support%n) || p.z!=(float)(p.support/n) ||
        !isfinite(p.y) || p.y<0 || p.y>655.35f || !isfinite(p.yaw) || !isfinite(p.scale) || p.scale<=0) return 0;
    *out=p;
    return 1;
}
/* Compare the stored support in metres with current centimetre ground. */
static inline int terrain_scatter_displaced(const terrain_scatter_instance *p,
                                            uint16_t height_cm, double tolerance_m) {
    const int32_t original_cm=(int32_t)lroundf(p->y*100.0f);
    return fabs((double)height_cm-(double)original_cm)/100.0 > tolerance_m;
}
#endif
