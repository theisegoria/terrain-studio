#include "../../Runtime/terrain_hydro.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>

static bool slope_regressions() {
    auto outlet = [](std::uint16_t centre, std::uint16_t east, std::uint16_t southeast, std::uint16_t north) {
        const std::uint16_t heights[] = {centre, north, centre, centre, centre, east, centre, centre, southeast};
        return terrain_hydro::solve(heights, 3).direction[4];
    };
    return outlet(1000, 930, 901, 1000) == 1         // Diagonal wins by one squared unit.
        && outlet(65535, 15535, 20535, 65535) == 0   // Score exceeds 32 bits.
        && outlet(1, 0, 65535, 1) == 0               // Ignore uphill neighbours.
        && outlet(100, 71, 59, 71) == 0;             // Cardinal wins by one, east before north.
}

int main(int argc, char** argv) {
    if (argc != 3) {
        std::cerr << "Usage: parity <bundle.terrain> <width>\n";
        return 2;
    }
    if (!slope_regressions()) {
        std::cerr << "D8 steepest outlet regression.\n";
        return 1;
    }
    auto read = [&](const char* name) {
        std::ifstream stream(std::filesystem::path(argv[1]) / name, std::ios::binary);
        if (!stream) throw std::runtime_error(name);
        return std::vector<std::uint8_t>(std::istreambuf_iterator<char>(stream), {});
    };
    const auto n = std::stoi(argv[2]);
    const auto input = read("height.u16");
    auto solution = terrain_hydro::solve(terrain_hydro::decode_height(input, n), n);
    if (solution.direction != read("flow_direction.u8")) return 1;
    if (solution.level != terrain_hydro::decode_height(read("filled.u16"), n)) return 1;
    const auto areas = read("flow_accumulation.u32");
    if (areas.size() != solution.area.size() * 4) return 1;
    for (std::size_t i = 0; i < solution.area.size(); ++i)
        for (int k = 0; k < 4; ++k)
            if (std::uint8_t(solution.area[i] >> (k * 8)) != areas[i*4 + k]) return 1;
    std::cout << "D8, filled levels and accumulation agree on all " << n*n << " samples.\n";
}
