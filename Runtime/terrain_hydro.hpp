#pragma once
#include <algorithm>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <vector>

// Portable, integer-only counterpart to Drainage in StudioKit.
namespace terrain_hydro {
struct drainage {
    std::vector<std::uint16_t> level;
    std::vector<std::uint8_t> direction;
    std::vector<std::uint32_t> area;
};

inline std::vector<std::uint16_t> decode_height(std::span<const std::uint8_t> bytes, int n) {
    if (n < 2 || n > 4097 || bytes.size() != std::size_t(n) * n * 2)
        throw std::invalid_argument("expected a square height.u16 raster");
    std::vector<std::uint16_t> heights(n * n);
    for (int i = 0; i < n * n; ++i)
        heights[i] = std::uint16_t(bytes[2*i] | (std::uint16_t(bytes[2*i+1]) << 8));
    return heights;
}

inline drainage solve(std::span<const std::uint16_t> height, int n) {
    if (n < 2 || n > 4097 || height.size() != std::size_t(n) * n)
        throw std::invalid_argument("invalid hydrology grid dimensions");
    const int count = n * n;
    constexpr int dx[] = {1,1,0,-1,-1,-1,0,1};
    constexpr int dz[] = {0,1,1,1,0,-1,-1,-1};
    drainage out;
    out.level.assign(height.begin(), height.end());
    out.direction.assign(count, 254);
    out.area.assign(count, 1);
    std::vector<int> heads(65536, -1), tails(65536, -1), next(count, -1), order;
    order.reserve(count);
    auto enqueue = [&](int i, int direction) {
        const int h = out.level[i];
        out.direction[i] = std::uint8_t(direction);
        if (heads[h] < 0) heads[h] = i;
        else next[tails[h]] = i;
        tails[h] = i;
    };
    for (int x = 0; x < n; ++x) {
        enqueue(x, 255);
        enqueue(count - n + x, 255);
    }
    for (int z = 1; z < n-1; ++z) {
        enqueue(z*n, 255);
        enqueue(z*n + n-1, 255);
    }
    for (int h = 0; h < 65536; ++h) {
        while (heads[h] >= 0) {
            const int i = heads[h];
            heads[h] = next[i];
            order.push_back(i);
            for (int k = 0; k < 8; ++k) {
                const int x = i % n + dx[k], z = i / n + dz[k];
                if (x <= 0 || x >= n-1 || z <= 0 || z >= n-1) continue;
                const int j = z*n + x;
                if (out.direction[j] != 254) continue;
                out.level[j] = std::max(out.level[i], out.level[j]);
                enqueue(j, (k + 4) % 8);
            }
        }
    }
    for (auto p = order.rbegin(); p != order.rend(); ++p) {
        const int i = *p;
        if (out.direction[i] == 255) continue;
        // Twice the squared slope, matching StudioKit. A cardinal drop can need 33 bits.
        std::int64_t best = 0;
        for (int k = 0; k < 8; ++k) {
            const std::int64_t drop = std::int64_t(out.level[i]) - out.level[i + dx[k] + dz[k]*n];
            if (drop <= 0) continue;
            const auto score = drop * drop * (k % 2 == 0 ? 2 : 1);
            if (score > best) {
                best = score;
                out.direction[i] = std::uint8_t(k);
            }
        }
        const int k = out.direction[i];
        out.area[i + dx[k] + dz[k]*n] += out.area[i];
    }
    return out;
}
} // namespace terrain_hydro
