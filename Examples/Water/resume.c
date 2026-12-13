/* clang -std=c99 Examples/Water/resume.c -o build/resume && build/resume */
#include "../../Runtime/terrain_water.h"
#include <stdio.h>

/* Stop the crater example at tick 20, keep only the saved record, then continue
   to tick 60 and compare with a run that never stopped. */
#define SIDE 5
#define CELLS (SIDE*SIDE)

static int start(hydro_water_state *state, uint16_t *ground) {
    uint16_t water[CELLS]={0};
    for (int i=0;i<CELLS;++i) ground[i]=100;
    ground[12]=0;
    water[12]=1000;
    if (!hydro_water_init(state,SIDE,water)) return 0;
    hydro_rates spring={0,3,1,0};
    return hydro_water_source(state,6,spring) && hydro_water_dig(state,ground,13,100)==100;
}

static int advance(hydro_water_state *state, uint16_t *ground, int ticks) {
    for (int i=0;i<ticks;++i) {
        if (state->ticks==40 && hydro_water_dig(state,ground,11,50)!=50) return 0;
        if (!hydro_water_step(state,ground,hydro_water_auto())) return 0;
    }
    return 1;
}

int main(void) {
    uint16_t whole_ground[CELLS], first_ground[CELLS], resumed_ground[CELLS];
    hydro_water_state whole, first, resumed;
    const size_t size=hydro_water_save_size(SIDE);
    uint8_t *saved=(uint8_t*)malloc(size), *a=(uint8_t*)malloc(size), *b=(uint8_t*)malloc(size);
    int ok=saved && a && b && start(&whole,whole_ground) && advance(&whole,whole_ground,60);
    ok=ok && start(&first,first_ground) && advance(&first,first_ground,20) &&
        hydro_water_save(&first,first_ground,saved,size);
    if (ok) hydro_water_destroy(&first); /* A host would write the record to disk and exit here. */
    ok=ok && hydro_water_load(&resumed,resumed_ground,saved,size) && advance(&resumed,resumed_ground,40);
    ok=ok && hydro_water_save(&whole,whole_ground,a,size) && hydro_water_save(&resumed,resumed_ground,b,size) &&
        !memcmp(a,b,size);
    if (ok) {
        printf("Record of %zu bytes. Resumed at tick 20 and matched the uninterrupted run at tick %llu.\n",
               size,(unsigned long long)resumed.ticks);
        printf("Water %llu L = 1000 + %llu supplied - %llu evaporated - %llu drained by digging\n",
               (unsigned long long)hydro_water_total(&resumed),(unsigned long long)resumed.added,
               (unsigned long long)resumed.evaporated,(unsigned long long)resumed.removed);
        ok=hydro_water_total(&resumed)+resumed.evaporated+resumed.removed==1000+resumed.added;
        hydro_water_destroy(&whole);
        hydro_water_destroy(&resumed);
    }
    free(saved); free(a); free(b);
    return ok ? 0 : 1;
}
