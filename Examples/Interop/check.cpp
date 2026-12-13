// Offline checks for the specific 65-square fixture produced by run.sh.
// These layout assertions are intentionally strict. This is not a general glTF parser.
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <iterator>
#include <numeric>
#include <set>
#include <stdexcept>
#include <vector>

#ifdef CHECK_LIGHT
#include "nlight_decoder.h"
#endif
#ifdef CHECK_VOXEL
#include "svo.hpp"
#endif

namespace {
using Bytes = std::vector<std::uint8_t>;
constexpr int side = 65, vertices = side * side, triangles = 2 * (side - 1) * (side - 1);

void check(bool pass, const char* message) {
    if (!pass) throw std::runtime_error(message);
}

Bytes readFile(const char* name) {
    std::ifstream stream(name, std::ios::binary);
    check(stream.good(), name);
    return Bytes(std::istreambuf_iterator<char>(stream), {});
}

template<typename T>
T read(const Bytes& bytes, std::size_t at) {
    static_assert(std::endian::native == std::endian::little);
    check(at <= bytes.size() && sizeof(T) <= bytes.size() - at, "Truncated file");
    T value;
    std::memcpy(&value, bytes.data() + at, sizeof(T));
    return value;
}

void checkGeometry(const Bytes& heights) {
    const auto mesh = readFile("mesh.bin");
    constexpr int offset = vertices * 12;
    check(heights.size() == vertices * 2 && mesh.size() == offset + triangles * 6, "Raster or glTF buffer size");
    for (int i = 0; i < vertices; ++i) {
        const float y = read<std::uint16_t>(heights, 2*i) * 0.01f;
        check(read<float>(mesh, i*12) == i % side && read<float>(mesh, i*12+8) == i / side &&
              std::abs(read<float>(mesh, i*12+4) - y) < 0.0001f, "glTF vertex disagrees with the raster");
    }
    for (int i = 0; i < triangles; ++i) {
        const int a = read<std::uint16_t>(mesh, offset + 6*i);
        const int b = read<std::uint16_t>(mesh, offset + 6*i+2);
        const int c = read<std::uint16_t>(mesh, offset + 6*i+4);
        check(std::max({a,b,c}) < vertices, "Out-of-range triangle index");
        const int normalY = (b/side-a/side)*(c%side-a%side) - (b%side-a%side)*(c/side-a/side);
        check(normalY > 0, "Expected upward-facing triangles");
    }
    std::cout << vertices << " raster vertices agree, " << triangles << " triangles face up\n";
}

void checkLight() {
    const auto field = readFile("valley.nlight");
    const auto rows = readFile("samples.f32");
    check(field.size() >= 64 && std::memcmp(field.data(),"NLGT",4) == 0 &&
          read<std::uint32_t>(field,4) == 1 && read<std::uint32_t>(field,12) == 2, "Expected an NLGT v1 two-light field");
    check(rows.size() == triangles * 12 * 4, "Expected one sample per triangle and two light layers");
    const float extent = read<float>(field,28);
    check(extent > 0 && std::isfinite(extent), "Invalid field extent");
    int positive = 0;
    std::array<int,2> perLight{};
    float peak = 0;
    std::array<float,6> query{};
#ifdef CHECK_LIGHT
    check(nl_validate(field.data(),field.size()), "The portable decoder rejected the field");
    int nonzero = 0;
    double loss = 0, energy = 0;
#endif
    for (int i = 0; i < triangles; ++i) {
        std::array<float,12> v;
        std::memcpy(v.data(),rows.data()+i*48,48);
        for (float x : v) check(std::isfinite(x), "Nonfinite light sample");
        check(v[4] > 0 && std::abs(std::hypot(v[3],v[4],v[5])-1) < 0.0001, "Invalid surface normal");
        for (int c=6;c<12;++c) check(v[c] >= 0, "Negative irradiance");
        const float a = v[6]+v[7]+v[8], b = v[9]+v[10]+v[11];
        perLight[0] += a > 1e-8f;
        perLight[1] += b > 1e-8f;
        positive += a+b > 1e-8f;
        float world[3];
        for (int j=0;j<3;++j) world[j] = v[j]*extent + read<float>(field,16+4*j);
        if (a+b > peak) {
            peak = a+b;
            query = {world[0],world[1],world[2],v[3],v[4],v[5]};
        }
#ifdef CHECK_LIGHT
        float rgb[3];
        nl_decode(field.data(),world,v.data()+3,nullptr,rgb);
        nonzero += rgb[0]+rgb[1]+rgb[2] > 1e-8f;
        for (int c=0;c<3;++c) {
            check(std::isfinite(rgb[c]) && rgb[c]>=0, "Invalid decoded lighting");
            if (i%7 != 3) continue; // The v1 trainer holds out exactly this residue class.
            const double reference = double(v[6+c])+v[9+c];
            loss += (reference-rgb[c])*(reference-rgb[c]);
            energy += reference*reference;
        }
#endif
    }
    check(positive>0 && perLight[0]>0 && perLight[1]>0, "Empty indirect-light layer");
    std::ofstream out("query.txt");
    out << std::setprecision(9);
    for (float x : query) out << x << ' ';
    out << '\n';
    check(out.good(), "Cannot save the world-space probe");
    std::cout << "Positive indirect light at " << positive << " of " << triangles
              << " samples, per light " << perLight[0] << " and " << perLight[1] << '\n';
#ifdef CHECK_LIGHT
    check(nonzero>0 && energy>0 && std::isfinite(loss), "Empty decoded field or validation set");
    std::cout << "C decoder nonzero at " << nonzero << " positions, held-out relative MSE " << loss/energy << '\n';
#endif
}

void checkVoxel(const Bytes& heights) {
    const auto data = readFile("valley.svo");
    check(data.size() >= 128 && std::memcmp(data.data(),"SVOB",4) == 0 &&
          read<std::uint32_t>(data,4) == 1 && read<float>(data,28) == 0.25f &&
          read<std::uint32_t>(data,56) == triangles, "Expected a 25 cm SVOB v1 terrain");
    const auto occupied = read<std::uint32_t>(data,20);
    check(occupied>1000 && read<std::uint32_t>(data,24)>1, "Empty or unchunked octree");
    std::ifstream image("view.ppm",std::ios::binary);
    std::string type;
    int width=0,height=0,limit=0;
    image >> type >> width >> height >> limit;
    check(type=="P6" && width==128 && height==128 && limit==255 && image.get()=='\n', "Unexpected render header");
    std::set<std::array<char,3>> colors;
    for (int i=0;i<width*height;++i) {
        std::array<char,3> pixel{};
        check(bool(image.read(pixel.data(),3)), "Incomplete voxel render");
        colors.insert(pixel);
    }
    check(colors.size()>2, "Flat voxel render");
    std::cout << occupied << " occupied cells, " << data.size() << " bytes, " << colors.size() << " rendered colors\n";
#ifdef CHECK_VOXEL
    const svo::tree tree(data);
    const auto origin = tree.origin();
    std::vector<double> errors;
    for (int i=0;i<vertices;++i) {
        const auto hit = tree.cast({(i%side-origin[0])/tree.cell(),tree.side()+1.f,
                                    (i/side-origin[2])/tree.cell()},{0,-1,0});
        check(hit.has_value(), "A downward terrain ray missed");
        const double y = origin[1]+(tree.side()+1-hit->distance)*tree.cell();
        errors.push_back(std::abs(y - read<std::uint16_t>(heights,i*2)*0.01));
    }
    std::sort(errors.begin(),errors.end());
    std::cout << errors.size() << " vertical hits, mean absolute height error "
              << std::accumulate(errors.begin(),errors.end(),0.0)/errors.size()
              << " m, p95 " << errors[(errors.size()-1)*95/100] << " m\n";
#else
    (void)heights;
#endif
}
} // namespace

int main() try {
    const auto heights = readFile("valley.terrain/height.u16");
    checkGeometry(heights);
    checkLight();
    checkVoxel(heights);
    return 0;
} catch (const std::exception& e) {
    std::cerr << "Interop check failed: " << e.what() << '\n';
    return 1;
}
