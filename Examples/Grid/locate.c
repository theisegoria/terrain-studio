/* clang -std=c99 Examples/Grid/locate.c -o build/locate && build/locate */
#include "../../Runtime/terrain_grid.h"
#include <stdio.h>

/* A 257 x 257 map whose grid north points 30 degrees east of UTM zone 56 south north. */
int main(void) {
    const terrain_grid_frame frame={334000.0,6252000.0,-120.0,30.0,56,1};
    const int side=257, x=128, z=64;
    const double height_cm=1525.0;
    double metres[3], back[2];
    terrain_grid_geodetic place;
    int cx, cz;
    if (!terrain_grid_valid(&frame)) return 1;
    terrain_grid_to_projected(&frame,x,z,height_cm,metres);
    printf("Sample %d,%d   E %.3f   N %.3f   elevation %.2f m\n",x,z,metres[0],metres[1],metres[2]);
    if (!terrain_grid_to_geodetic(&frame,x,z,&place)) return 1;
    printf("Latitude %.7f   longitude %.7f   scale %.7f   convergence %.5f degrees\n",
           place.latitude_deg,place.longitude_deg,place.scale,place.convergence_deg);
    printf("Grid north bears %.5f degrees from true north\n",frame.rotation_deg+place.convergence_deg);
    if (!terrain_grid_from_geodetic(&frame,place.latitude_deg,place.longitude_deg,back)) return 1;
    if (!terrain_grid_cell(&frame,side,metres[0],metres[1],&cx,&cz)) return 1;
    printf("Back to sample %d,%d (%.6f, %.6f)\n",cx,cz,back[0],back[1]);
    /* A point one metre beyond the east edge has no sample. */
    terrain_grid_to_projected(&frame,side,z,0.0,metres);
    return cx==x && cz==z && !terrain_grid_cell(&frame,side,metres[0],metres[1],&cx,&cz) ? 0 : 1;
}
