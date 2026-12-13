/* clang -std=c99 Examples/Water/crater.c -o build/crater && build/crater */
#include "../../Runtime/terrain_water.h"
#include <stdio.h>

int main(void) {
    uint16_t ground[25], water[25]={0};
    for (int i=0;i<25;++i) ground[i]=100;
    ground[12]=0;
    water[12]=1000;
    hydro_water_state state;
    if (!hydro_water_init(&state,5,water)) return 1;
    int cut=hydro_water_dig(&state,ground,13,100);
    printf("Cut %d L of ground and removed %llu L of water\n",cut*10,(unsigned long long)state.removed);
    for (int tick=0;tick<=60;++tick) {
        if (tick%10==0) printf("%2d ticks   lake %4u mm   crater %4u mm\n",tick,
                                (unsigned)state.depth[12],(unsigned)state.depth[13]);
        if (tick==60) break;
        if (!hydro_water_step(&state,ground,hydro_water_auto()) || hydro_water_total(&state)!=1000) {
            hydro_water_destroy(&state);
            return 1;
        }
    }
    int ok=state.depth[12]==500 && state.depth[13]==500;
    hydro_water_destroy(&state);
    return ok ? 0 : 1;
}
