#include "../../Runtime/terrain_water.h"
#include "../../Runtime/terrain_hydro.hpp"
#include <cassert>
#include <chrono>
#include <iostream>

using Grid = std::vector<std::uint16_t>;
static uint32_t randomValue = 1492;
static uint32_t nextValue() { return randomValue = randomValue*1664525u + 1013904223u; }

struct Simulation : hydro_water_state {
    Simulation(int n, const Grid &water) { assert(hydro_water_init(this,n,water.data())); }
    Simulation(const Simulation&) = delete;
    ~Simulation() { hydro_water_destroy(this); }
    void step(const Grid &ground, bool full=false) {
        assert(hydro_water_step(this,ground.data(),full ? hydro_region{0,0,side,side} : hydro_water_auto()));
    }
    uint32_t hash() const {
        uint32_t value=2166136261u;
        for (int i=0;i<side*side;++i) {
            value=(value^depth[i])*16777619u;
            for (auto f:flow[i].q) value=(value^uint32_t(f))*16777619u;
        }
        return value;
    }
};

static void closed() {
    uint32_t hashes[5]{};
    for (int scenario=0;scenario<5;++scenario) {
        int n=7+scenario;
        Grid ground(n*n), water(n*n);
        for (int i=0;i<n*n;++i) { ground[i]=nextValue()%40; water[i]=nextValue()%100; }
        Simulation s(n,water);
        auto mass=hydro_water_total(&s);
        for (int t=0;t<100000;++t) {
            if (t%100==0) ground[nextValue()%ground.size()]=nextValue()%40;
            s.step(ground,t%100==0);
            assert(hydro_water_total(&s)==mass);
            if (t==187) hashes[scenario]=s.hash();
        }
    }
    constexpr uint32_t expected[]={4220697098u,2986116560u,238532577u,692903236u,1015235443u};
    assert(std::equal(std::begin(hashes),std::end(hashes),std::begin(expected)));
    for (auto v:hashes) std::cout << v << ' ';
    std::cout << '\n';
}

static void activeParity() {
    constexpr int n=21;
    for (int trial=0;trial<100;++trial) {
        Grid ground(n*n), water(n*n);
        for (auto &h:ground) h=10+(nextValue()%20);
        const int source=nextValue()%(n*n);
        water[source]=1000;
        Simulation a(n,water), b(n,water);
        Grid copy=ground;
        assert(hydro_water_source(&a,source,{0,2,0,0}) && hydro_water_source(&b,source,{0,2,0,0}));
        for (int t=0;t<40;++t) {
            if (t%8==0) {
                int at=nextValue()%(n*n);
                int cut=hydro_water_dig(&a,ground.data(),at,12);
                assert(cut==hydro_water_dig(&b,copy.data(),at,12));
            }
            a.step(ground); b.step(copy,true);
            assert(!memcmp(a.depth,b.depth,n*n*sizeof(uint16_t)));
            assert(!memcmp(a.flow,b.flow,n*n*sizeof(hydro_pipes)));
            assert(hydro_water_total(&a)+a.removed==1000+a.added);
        }
    }
}

static void cases() {
    constexpr int n=9;
    Grid flat(n*n), water(n*n);
    water[40]=5000;
    Simulation s(n,water);
    for (int t=0;t<64;++t) {
        s.step(flat);
        for (int z=0;z<n;++z) for (int x=0;x<n;++x)
            assert(s.depth[z*n+x]==s.depth[x*n+(n-1-z)]);
    }
    Grid slope(n*n), drop(n*n);
    for (int i=0;i<n*n;++i) slope[i]=(n-1-i/n)*100;
    drop[4]=100;
    Simulation d(n,drop);
    for (int i=0;i<n;++i) d.step(slope);
    assert(d.depth[76]>0);
    Grid lake(n*n,100), depth(n*n);
    lake[40]=0; depth[40]=1000;
    Simulation l(n,depth);
    assert(hydro_water_dig(&l,lake.data(),41,150)==100);
    auto route=terrain_hydro::solve(lake,n);
    assert(route.level[40]==100 && route.level[41]==100);
    for (int i=0;i<200;++i) l.step(lake);
    assert(abs(int(l.depth[40])-500)<=10 && abs(int(l.depth[41])-500)<=10);
    assert(hydro_water_total(&l)==1000);
    std::cout<<"Joined basin "<<l.depth[40]<<' '<<l.depth[41]<<" mm\n";
    assert(hydro_water_source(&l,40,{1,2,1,1})==0);
    assert(hydro_water_source(&l,0,{1,2,1,3}));
    l.step(lake);
    assert(l.added==6 && l.evaporated==1 && hydro_water_total(&l)==1005);
    Grid deep(n*n,65535);
    Simulation full(n,deep);
    assert(hydro_water_source(&full,0,{1,0,0,0}));
    assert(!hydro_water_step(&full,flat.data(),hydro_water_auto()));
    assert(full.ticks==0 && full.hash()==Simulation(n,deep).hash());
    assert(hydro_water_crc32((const uint8_t*)"123456789",9)==0xcbf43926u);
}

static void rain() {
    constexpr int n=65;
    Grid slope(n*n), water(n*n);
    for (int i=0;i<n*n;++i) slope[i]=10*(n-i/n)+abs(i%n-n/2);
    auto route=terrain_hydro::solve(slope,n);
    Simulation s(n,water);
    for (int i=0;i<n*n;++i) assert(hydro_water_source(&s,i,{1,0,0,0}));
    for (int i=0;i<500;++i) s.step(slope);
    int reference=0,wet=0,moving=0;
    for (int i=0;i<n*n;++i) if (route.area[i]>=32) {
        ++reference; wet+=s.depth[i]>0;
        for (auto q:s.flow[i].q) if (q>=8) { ++moving; break; }
    }
    std::cout<<"Steady rain "<<wet<<'/'<<reference<<" wet, "<<moving<<" moving\n";
    assert(reference>0 && wet*100>=reference*95);
}

static void speed() {
    constexpr int n=1025;
    Grid ground(n*n,100), water(n*n);
    for (int z=448;z<576;++z) for (int x=448;x<576;++x) {
        ground[z*n+x]=0; water[z*n+x]=nextValue()%100;
    }
    Simulation s(n,water);
    const auto start=std::chrono::steady_clock::now();
    for (int t=0;t<200;++t) {
        assert(hydro_water_step(&s,ground.data(),hydro_region{448,448,576,576}));
        assert(s.active.x0>=448 && s.active.x1<=576 && s.active.z0>=448 && s.active.z1<=576);
    }
    std::cout<<200/std::chrono::duration<double>(std::chrono::steady_clock::now()-start).count()<<" ticks/s\n";
}

int main() { closed(); activeParity(); cases(); rain(); speed(); }
