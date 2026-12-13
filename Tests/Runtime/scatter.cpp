#include "../../Runtime/terrain_scatter.h"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <vector>

// Fixture for the default 257² sample and Examples/Forest.json.
int main(int argc, char **argv) {
    if (argc!=2) return 2;
    auto read=[&](const char *name) {
        std::ifstream f(std::filesystem::path(argv[1])/name,std::ios::binary);
        if (!f) throw std::runtime_error(name);
        return std::vector<uint8_t>(std::istreambuf_iterator<char>(f),{});
    };
    auto a=read("scatter/ground-cover.instances.f32"), b=read("scatter/ground-cover.class.u16");
    auto c=read("scatter/ground-cover.cell.u32"), ground=read("height.u16");
    terrain_scatter_view view{};
    if (a.empty() || ground.size()!=257*257*2 ||
        terrain_scatter_init(&view,257,2,a.data(),a.size()-1,b.data(),b.size(),c.data(),c.size()) ||
        !terrain_scatter_init(&view,257,2,a.data(),a.size(),b.data(),b.size(),c.data(),c.size())) return 1;
    terrain_scatter_instance item{};
    if (terrain_scatter_read(&view,view.count,&item)) return 1;
    uint32_t counts[2]={};
    for (size_t i=0;i<view.count;++i) {
        if (!terrain_scatter_read(&view,i,&item)) return 1;
        ++counts[item.class_index];
        const uint32_t offset=2*item.support;
        const uint16_t cm=uint16_t(ground[offset] | (uint16_t(ground[offset+1])<<8));
        if (terrain_scatter_displaced(&item,cm,0.0) || terrain_scatter_displaced(&item,cm+15,0.15) ||
            !terrain_scatter_displaced(&item,cm+16,0.15)) return 1;
    }
    std::cout<<counts[0]<<" plants, "<<counts[1]<<" rocks, all support samples verified\n";
    return counts[0] && counts[1] ? 0 : 1;
}
