#include "../../Runtime/terrain_hydro.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>

int main(int argc, char** argv) {
    if (argc != 3) {
        std::cerr << "Usage: parity <bundle.terrain> <width>\n";
        return 2;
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
