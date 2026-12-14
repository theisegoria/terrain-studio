/* Check a Terrain Studio checkpoint against a later one in a plain C99 host.
   The interval may contain water ticks only. Apply any digs before saving the
   first checkpoint. Both files must come from the same project and rate map. */
#include "../../Runtime/terrain_water.h"
#include <inttypes.h>
#include <stdio.h>

enum { SESSION_HEADER = 80, TRAILER = 4 };

typedef struct {
    uint8_t *bytes;
    size_t record_size;
    int side;
    uint64_t tick;
} checkpoint;

static int read_checkpoint(const char *path, checkpoint *out) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    uint8_t header[SESSION_HEADER];
    int ok = fread(header, 1, sizeof header, f) == sizeof header && !memcmp(header, "TERRSESS", 8);
    if (ok) {
        const uint8_t *p = header + 8;
        uint64_t version = hydro_get(&p, 4), side = hydro_get(&p, 4);
        ok = (version == 1 || version == 2) && side >= 65 && side <= 2049 &&
             ((side - 1) & (side - 2)) == 0;
        if (ok) out->side = (int)side;
    }
    if (ok) {
        out->record_size = hydro_water_save_size(out->side);
        size_t size = SESSION_HEADER + out->record_size + TRAILER;
        out->bytes = (uint8_t *)malloc(size);
        ok = out->bytes != NULL;
        if (ok) {
            memcpy(out->bytes, header, sizeof header);
            ok = fread(out->bytes + SESSION_HEADER, 1, size - SESSION_HEADER, f) == size - SESSION_HEADER
                && fgetc(f) == EOF && !ferror(f);
        }
        if (ok) {
            const uint8_t *crc = out->bytes + size - TRAILER;
            const uint8_t *core = out->bytes + SESSION_HEADER;
            ok = hydro_get(&crc, 4) == hydro_water_crc32(out->bytes, size - TRAILER)
                && hydro_water_saved_side(core, out->record_size) == out->side;
            const uint8_t *ticks = core + 32;
            out->tick = hydro_get(&ticks, 8);
            ok = ok && out->tick <= 120;
        }
    }
    fclose(f);
    return ok;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fputs("Usage: cell_rates first.terrainsession later.terrainsession\n", stderr);
        return 2;
    }
    checkpoint first = {0}, later = {0};
    hydro_water_state water = {0};
    int ok = read_checkpoint(argv[1], &first) && read_checkpoint(argv[2], &later)
        && first.tick < later.tick && !memcmp(first.bytes, later.bytes, SESSION_HEADER);
    uint16_t *ground = NULL;
    uint8_t *result = NULL;
    if (ok) {
        const size_t cells = (size_t)first.side * first.side;
        ground = (uint16_t *)malloc(cells * sizeof *ground);
        result = (uint8_t *)malloc(first.record_size);
        ok = ground && result && hydro_water_load(&water, ground, first.bytes + SESSION_HEADER, first.record_size);
    }
    uint64_t rate = 0, max_loss = 0;
    if (ok) {
        for (int i = 0; i < first.side * first.side; ++i) {
            hydro_rates r = water.rates[i];
            rate += (uint64_t)r.rain + r.spring + r.inflow;
            max_loss += r.evaporation;
        }
        ok = water.added == rate * water.ticks && water.evaporated <= max_loss * water.ticks;
    }
    while (ok && water.ticks < later.tick) {
        const uint64_t before = hydro_water_total(&water), loss = water.evaporated;
        ok = hydro_water_step(&water, ground, hydro_water_auto())
            && water.added == rate * water.ticks && water.evaporated - loss <= max_loss
            && hydro_water_total(&water) + (water.evaporated - loss) == before + rate;
    }
    ok = ok && hydro_water_save(&water, ground, result, first.record_size)
        && !memcmp(result, later.bytes + SESSION_HEADER, first.record_size);
    if (ok) {
        printf("Matched %zu bytes from tick %" PRIu64 " to %" PRIu64
               ". Supplied %" PRIu64 " L, evaporated %" PRIu64 " L, drained %" PRIu64 " L, retained %" PRIu64 " L.\n",
               first.record_size, first.tick, later.tick, water.added, water.evaporated,
               water.removed, hydro_water_total(&water));
    } else {
        fputs("Expected compatible checkpoints with the same digs and a matching water record.\n", stderr);
    }
    if (water.side) hydro_water_destroy(&water);
    free(first.bytes);
    free(later.bytes);
    free(result);
    free(ground);
    return ok ? 0 : 1;
}
