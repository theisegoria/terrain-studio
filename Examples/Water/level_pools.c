/* C99 host example. Pass --height to write StillPool.u16 on standard output. */
#include "../../Runtime/terrain_water.h"
#include <stdio.h>

enum { side=65, samples=side*side, first=32*side+30 };

int main(int argc, char **argv) {
    uint16_t ground[samples], depth[samples]={0};
    for (int z=0;z<side;++z) for (int x=0;x<side;++x) {
        const int dz=abs(z-32)-1, dx=abs(x-32)-3;
        ground[side*z+x]=(uint16_t)(2000-(dz>0 ? dz:0)-(dx>0 ? dx:0));
    }
    /* A five-cell pool at the top of a dry bank. The host isolates this
       pool. The Studio also seeds unrelated river cells below the bank. */
    for (int i=first;i<first+5;++i) { ground[i]=1994; depth[i]=60; }
    if (argc==2 && !strcmp(argv[1],"--height")) {
        for (int i=0;i<samples;++i) {
            if (putchar(ground[i]&255)==EOF || putchar(ground[i]>>8)==EOF) return 1;
        }
        return fflush(stdout)!=0;
    }
    if (argc!=1) return 2;
    hydro_water_state state;
    hydro_level_report result;
    if (!hydro_water_init(&state,side,depth)) return 1;
    int ok=hydro_water_dig(&state,ground,first+4,1)==1;
    for (int tick=0;ok && tick<100;++tick)
        ok=hydro_water_step(&state,ground,hydro_water_auto()) && hydro_water_total(&state)==240;
    if (ok) ok=hydro_water_level_pools(&state,ground,&result);
    if (ok) {
        printf("Peak spread %u -> %u mm, %llu L moved. Depths (mm):",result.spread_before_mm,
               result.spread_after_mm,(unsigned long long)result.moved_litres);
        for (int i=first;i<first+5;++i) printf(" %u",(unsigned)state.depth[i]);
        putchar('\n');
        ok=result.leveled==1 && result.spread_before_mm==4 && result.spread_after_mm==0 &&
           result.moved_litres==3 && state.ticks==100 && state.removed==60;
        for (int i=first;i<first+5;++i) if (state.depth[i]!=(i==first+4 ? 56:46)) ok=0;
    }
    for (int tick=100;ok && tick<120;++tick)
        ok=hydro_water_step(&state,ground,hydro_water_auto()) && hydro_water_total(&state)==240;
    hydro_water_destroy(&state);
    return ok ? 0:1;
}
