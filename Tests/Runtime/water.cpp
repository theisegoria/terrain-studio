#include "../../Runtime/terrain_water.h"
#include "../../Runtime/terrain_hydro.hpp"
#include <algorithm>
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

static std::vector<uint8_t> record(const hydro_water_state &s, const Grid &ground) {
    std::vector<uint8_t> bytes(hydro_water_save_size(s.side));
    assert(hydro_water_save(&s,ground.data(),bytes.data(),bytes.size()));
    return bytes;
}
static void seal(std::vector<uint8_t> &bytes) {
    const uint32_t crc=hydro_water_crc32(bytes.data(),bytes.size()-4);
    for (int i=0;i<4;++i) bytes[bytes.size()-4+i]=uint8_t(crc>>(8*i));
}

// An interrupted run must be indistinguishable from an uninterrupted one at every later tick.
static void resume() {
    uint32_t digest=2166136261u;
    size_t compared=0;
    for (int trial=0;trial<60;++trial) {
        const int n=5+nextValue()%19, cells=n*n;
        Grid ground(cells), water(cells);
        for (int i=0;i<cells;++i) { ground[i]=20+nextValue()%60; water[i]=nextValue()%3 ? 0 : nextValue()%400; }
        Simulation a(n,water);
        for (int k=0;k<6;++k) {
            const int at=nextValue()%cells, x=at%n, z=at/n;
            const bool edge=!x || !z || x==n-1 || z==n-1;
            hydro_rates r{uint16_t(nextValue()%3),uint16_t(nextValue()%4),uint16_t(nextValue()%3),
                uint16_t(edge ? nextValue()%5 : 0)};
            assert(hydro_water_source(&a,at,r));
        }
        const int pause=nextValue()%60;
        hydro_water_state b{};
        Grid copy;
        std::vector<uint8_t> saved;
        for (int t=0;t<140;++t) {
            if (t==pause) {
                saved=record(a,ground);
                copy.assign(cells,0);
                assert(hydro_water_saved_side(saved.data(),saved.size())==n);
                assert(hydro_water_load(&b,copy.data(),saved.data(),saved.size()));
                assert(copy==ground && record(b,copy)==saved);
            }
            if (t%9==0) {
                const int at=nextValue()%cells, cm=1+nextValue()%30;
                const int cut=hydro_water_dig(&a,ground.data(),at,uint16_t(cm));
                if (t>=pause) assert(cut==hydro_water_dig(&b,copy.data(),at,uint16_t(cm)));
            }
            a.step(ground);
            if (t<pause) continue;
            assert(hydro_water_step(&b,copy.data(),hydro_water_auto()));
            assert(copy==ground && !memcmp(a.depth,b.depth,cells*sizeof(uint16_t)));
            assert(!memcmp(a.flow,b.flow,cells*sizeof(hydro_pipes)));
            assert(!memcmp(a.rates,b.rates,cells*sizeof(hydro_rates)));
            assert(a.active.x0==b.active.x0 && a.active.z0==b.active.z0 && a.active.x1==b.active.x1 && a.active.z1==b.active.z1);
            assert(a.ticks==b.ticks && a.added==b.added && a.evaporated==b.evaporated && a.removed==b.removed);
            ++compared;
        }
        const auto last=record(a,ground);
        assert(last==record(b,copy));
        digest=(digest^hydro_water_crc32(last.data(),last.size()))*16777619u;
        hydro_water_destroy(&b);
    }
    constexpr int n=6;
    Grid ground(n*n,50), water(n*n,7), copy(n*n,1);
    Simulation s(n,water);
    assert(hydro_water_source(&s,0,{1,2,3,4}));
    s.step(ground);
    const auto good=record(s,ground);
    assert(good.size()==64+36*28+4 && hydro_water_save_size(1)==0 && hydro_water_save_size(4098)==0);
    std::vector<uint8_t> small(good.size()-1);
    assert(!hydro_water_save(&s,ground.data(),small.data(),small.size()));
    hydro_water_state loaded{};
    auto rejected=[&](std::vector<uint8_t> bytes,bool resealed) {
        if (resealed) seal(bytes);
        loaded.side=99;
        assert(!hydro_water_load(&loaded,copy.data(),bytes.data(),bytes.size()));
        assert(loaded.side==0 && !loaded.depth && copy==Grid(n*n,1));
    };
    for (size_t i=0;i<good.size();++i) { auto bad=good; bad[i]^=0x40; rejected(bad,false); }
    auto bad=good; bad.pop_back(); rejected(bad,false);
    bad=good; bad.push_back(0); rejected(bad,false);
    bad=good; bad[4]=2; rejected(bad,true);            // unknown version
    bad=good; bad[12]=1; rejected(bad,true);           // reserved field
    bad=good; bad[24]=7; rejected(bad,true);           // active x1 beyond the grid
    bad=good; bad[16]=5; bad[24]=5; rejected(bad,true); // empty but non-zero bounds
    bad=good; bad[64+36*20+8*14+6]=1; rejected(bad,true); // inflow on an interior cell
    assert(!hydro_water_load(&loaded,nullptr,good.data(),good.size()));
    assert(hydro_water_load(&loaded,copy.data(),good.data(),good.size()) && loaded.added==s.added);
    hydro_water_destroy(&loaded);
    assert(digest==1482436677u);
    std::cout<<"Resumed 60 runs, "<<compared<<" tick comparisons, record digest "<<digest
        <<", "<<good.size()<<" damaged records rejected\n";
}

// Each narrow channel is separated by dry walls. This exercises remainder
// ownership, moving water, a low dry sill, a UInt16 ceiling and a static pool.
static void levelPools() {
    constexpr int n=13;
    Grid ground(n*n,65535), water(n*n);
    auto wet=[&](int z,int x,uint16_t depth,uint16_t bed=0) {
        ground[z*n+x]=bed; water[z*n+x]=depth;
    };
    for (int i=0;i<5;++i) wet(1,i+1,uint16_t(100+i));
    for (int i=0;i<4;++i) wet(3,i+1,uint16_t(206-i));
    wet(5,1,10); wet(5,2,0);
    wet(7,1,0,10); wet(7,2,101); wet(7,3,102); wet(7,4,103);
    wet(9,1,65535); wet(9,2,65526,1); wet(9,3,65527,1);
    wet(11,1,99);
    Simulation s(n,water);
    for (auto &pipe:s.flow[n+1].q) pipe=3;
    hydro_level_report report{};
    const uint64_t mass=hydro_water_total(&s);
    assert(hydro_water_level_pools(&s,ground.data(),&report));
    assert(report.leveled==2 && report.moving==1 && report.constrained==2 && report.already_level==1);
    assert(report.changed_cells==6 && report.moved_litres==4);
    assert(report.spread_before_mm==4 && report.spread_after_mm==1);
    for (int i=0;i<5;++i) assert(s.depth[n+1+i]==102);
    for (int i=0;i<4;++i) assert(s.depth[3*n+1+i]==(i<2 ? 205:204));
    for (int i=5*n;i<n*n;++i) assert(s.depth[i]==water[i]);
    for (auto pipe:s.flow[n+1].q) assert(pipe==0);
    assert(hydro_water_total(&s)==mass && s.ticks==0 && !s.added && !s.evaporated && !s.removed);
    const auto saved=record(s,ground);
    assert(hydro_water_level_pools(&s,ground.data(),&report));
    assert(!report.leveled && !report.changed_cells && !report.moved_litres && record(s,ground)==saved);
    hydro_water_state resumed{};
    Grid copy(n*n);
    assert(hydro_water_load(&resumed,copy.data(),saved.data(),saved.size()));
    assert(copy==ground && record(resumed,copy)==saved);
    // Both implementations use identical head gradients, including around the dry sill.
    for (int i=0;i<12;++i) {
        s.step(ground);
        assert(hydro_water_step(&resumed,copy.data(),hydro_region{0,0,n,n}));
        assert(!memcmp(s.depth,resumed.depth,n*n*sizeof(uint16_t)));
        assert(!memcmp(s.flow,resumed.flow,n*n*sizeof(hydro_pipes)));
        assert(hydro_water_total(&s)==mass);
    }
    hydro_water_destroy(&resumed);
    for (const hydro_rates rate : {hydro_rates{1,0,0,0},hydro_rates{0,1,0,0},hydro_rates{0,0,1,0},hydro_rates{0,0,0,1}}) {
        assert(hydro_water_source(&s,n*n-1,rate));
        const auto prior=record(s,ground);
        assert(!hydro_water_level_pools(&s,ground.data(),&report));
        assert(record(s,ground)==prior);
    }
}

// Twice the column potential in integer millimetre units, ignoring the common
// factors for density, gravity and cell area. The full 4097² grid fits UInt64.
static uint64_t potential(const hydro_water_state &s,const Grid &ground) {
    uint64_t energy=0;
    for (int i=0;i<s.side*s.side;++i) energy+=uint64_t(s.depth[i])*(20u*ground[i]+s.depth[i]);
    return energy;
}

static void residualEdges() {
    constexpr int n=9;
    const auto limit=hydro_water_settle_limit(n);
    assert(limit==64 && hydro_water_settle_limit(4097)==1 && !hydro_water_settle_limit(4098));
    hydro_settle_report result{};
    Grid ground(n*n,65535), water(n*n);
    const int center=4*n+4;
    // A one-litre drop has four equally attractive downhill paths. Integer
    // scaling leaves all four requests below one whole litre indefinitely.
    ground[center]=10; water[center]=1;
    for (int step:{1,n,-1,-n}) ground[center+step]=0;
    Simulation film(n,water);
    for (int i=0;i<32;++i) film.step(ground);
    assert(film.depth[center]==1 && hydro_water_total(&film)==1);
    const auto prior=record(film,ground);
    assert(!hydro_water_settle(&film,ground.data(),0,&result));
    assert(!hydro_water_settle(&film,ground.data(),65,&result));
    assert(!hydro_water_settle(&film,ground.data(),1,nullptr) && record(film,ground)==prior);
    assert(hydro_water_settle(&film,ground.data(),limit,&result));
    assert(result.quiet && result.edge_litres==1 && film.depth[center]==0);
    assert(film.ticks==32 && !film.removed && !film.added && hydro_water_total(&film)==1);
    // A level wet path can pass one litre to a dry cell. A dry ridge cannot.
    ground.assign(n*n,65535); water.assign(n*n,0);
    for (int x=1;x<=6;++x) { ground[n+x]=0; water[n+x]=uint16_t(x==1 ? 102:101); }
    ground[n+7]=10;
    ground[3*n+1]=0; water[3*n+1]=200;
    ground[3*n+2]=30; ground[3*n+3]=0;
    // A saturated downhill cell must not cause wraparound or a false spill.
    ground[5*n+1]=1; ground[5*n+2]=0;
    water[5*n+1]=65535; water[5*n+2]=65535;
    Simulation path(n,water);
    const auto energy=potential(path,ground);
    assert(hydro_water_settle(&path,ground.data(),limit,&result));
    assert(result.relay_litres==1 && !result.edge_litres && result.blocked_edges>0 && result.quiet);
    assert(path.depth[n+1]==101 && path.depth[n+7]==1 && potential(path,ground)<energy);
    assert(path.depth[3*n+1]==200 && !path.depth[3*n+3]);
    assert(path.depth[5*n+1]==65535 && path.depth[5*n+2]==65535);
    // A full-budget invocation must be equivalent to two calls separated by
    // a save/load boundary. The original tick is still available afterwards.
    ground.assign(n*n,0); water.assign(n*n,0); water[center]=12345;
    Simulation direct(n,water), partial(n,water);
    assert(hydro_water_settle(&direct,ground.data(),limit,&result));
    assert(hydro_water_settle(&partial,ground.data(),1,&result));
    assert(!result.quiet);
    const auto pause=record(partial,ground);
    hydro_water_state resumed{};
    Grid copy(n*n);
    assert(hydro_water_load(&resumed,copy.data(),pause.data(),pause.size()));
    assert(hydro_water_settle(&resumed,copy.data(),limit-1,&result));
    assert(record(direct,ground)==record(resumed,copy));
    for (int t=0;t<12;++t) {
        direct.step(ground);
        assert(hydro_water_step(&resumed,copy.data(),hydro_region{0,0,n,n}));
        assert(!memcmp(direct.depth,resumed.depth,n*n*sizeof(uint16_t)));
        assert(!memcmp(direct.flow,resumed.flow,n*n*sizeof(hydro_pipes)));
        assert(hydro_water_total(&resumed)==12345);
    }
    hydro_water_destroy(&resumed);
    for (const hydro_rates rate : {hydro_rates{1,0,0,0},hydro_rates{0,1,0,0},hydro_rates{0,0,1,0},hydro_rates{0,0,0,1}}) {
        assert(hydro_water_source(&direct,n*n-1,rate));
        const auto before=record(direct,ground);
        assert(!hydro_water_settle(&direct,ground.data(),limit,&result));
        assert(record(direct,ground)==before);
    }
}

// Broader settling fixtures. Every reference is a volume balance or a flood fill
// computed here, independent of the pipe model. Deviations are measured in millimetres of head.
struct Deviation {
    int cases=0, level=0, film=0, ticks=0;
    int postLevel=0, postFilm=0;
    uint32_t postDigest=2166136261u, pools=0, moving=0, constrained=0;
    int relaxedLevel=0, relaxedFilm=0, improved=0, worse=0, unchanged=0, quiet=0;
    uint32_t relaxedDigest=2166136261u, maxCycles=0;
    uint64_t beforeAbs=0, afterAbs=0;
    uint32_t digest=2166136261u;
    void print(const char *name) const {
        std::cout<<name<<": "<<cases<<" cases, level within "<<level<<" mm, dry film up to "<<film
            <<" mm, settled in at most "<<ticks<<" ticks, digest "<<digest<<"\n";
        std::cout<<name<<" after leveling: level within "<<postLevel<<" mm, dry film up to "<<postFilm
            <<" mm, "<<pools<<" adjusted, "<<moving<<" moving, "<<constrained<<" constrained, digest "<<postDigest<<"\n";
        std::cout<<name<<" after settling: "<<relaxedLevel<<" wet, "<<relaxedFilm<<" dry, absolute error "
            <<beforeAbs<<" -> "<<afterAbs<<" mm, "<<improved<<" improved, "<<worse<<" worse, "<<unchanged
            <<" unchanged, "<<quiet<<" quiet, "<<maxCycles<<" cycles, digest "<<relaxedDigest<<"\n";
    }
};

// Step until no depth changes for 256 consecutive ticks. Mass stays exact throughout.
static int settle(Simulation &s, const Grid &ground, uint64_t mass, int limit) {
    std::vector<uint16_t> before(s.depth,s.depth+s.side*s.side);
    int quiet=0, ticks=0;
    while (quiet<256) {
        assert(ticks<limit);
        s.step(ground);
        ++ticks;
        assert(hydro_water_total(&s)+s.removed==mass+s.added);
        if (std::equal(before.begin(),before.end(),s.depth)) ++quiet;
        else { quiet=0; std::copy(s.depth,s.depth+before.size(),before.begin()); }
    }
    return ticks-256;
}

// Compare each cell with a reference head in millimetres, or with dry ground when the reference is below it.
static void compare(Deviation &d, const Simulation &s, const Grid &ground, const std::vector<int> &cells,
                    const std::vector<int> &reference, int ticks) {
    // Keep the original fixture and its pinned digest intact, including the
    // second flood of a cut landscape. The optional pass runs on a copy.
    Simulation adjusted(s.side,Grid(s.depth,s.depth+ground.size()));
    std::copy(s.flow,s.flow+ground.size(),adjusted.flow);
    adjusted.active=s.active;
    hydro_level_report report{};
    assert(hydro_water_level_pools(&adjusted,ground.data(),&report));
    assert(hydro_water_total(&adjusted)==hydro_water_total(&s));
    assert(report.spread_after_mm<=1);
    d.pools+=report.leveled; d.moving+=report.moving; d.constrained+=report.constrained;
    const uint32_t digest=adjusted.hash();
    assert(hydro_water_level_pools(&adjusted,ground.data(),&report));
    assert(!report.leveled && digest==adjusted.hash());
    d.postDigest=(d.postDigest^digest)*16777619u;
    Simulation relaxed(s.side,Grid(s.depth,s.depth+ground.size()));
    std::copy(s.flow,s.flow+ground.size(),relaxed.flow);
    relaxed.active=s.active;
    hydro_settle_report solved{};
    assert(hydro_water_settle(&relaxed,ground.data(),hydro_water_settle_limit(relaxed.side),&solved));
    assert(hydro_water_total(&relaxed)==hydro_water_total(&s));
    assert(potential(relaxed,ground)<=potential(s,ground));
    d.maxCycles=std::max(d.maxCycles,solved.cycles);
    d.relaxedDigest=(d.relaxedDigest^relaxed.hash())*16777619u;
    if (solved.quiet) {
        const auto previous=relaxed.hash();
        assert(hydro_water_settle(&relaxed,ground.data(),1,&solved));
        assert(solved.quiet && previous==relaxed.hash());
        ++d.quiet;
    }
    for (size_t k=0;k<cells.size();++k) {
        const int i=cells[k], floor=10*ground[i];
        if (reference[k]>floor) d.level=std::max(d.level,abs(floor+s.depth[i]-reference[k]));
        else d.film=std::max(d.film,int(s.depth[i]));
        if (reference[k]>floor) d.postLevel=std::max(d.postLevel,abs(floor+adjusted.depth[i]-reference[k]));
        else d.postFilm=std::max(d.postFilm,int(adjusted.depth[i]));
        const int target=std::max(0,reference[k]-floor);
        const int prev=abs(s.depth[i]-target), err=abs(relaxed.depth[i]-target);
        if (target) d.relaxedLevel=std::max(d.relaxedLevel,err);
        else d.relaxedFilm=std::max(d.relaxedFilm,err);
        d.beforeAbs+=prev; d.afterAbs+=err;
        d.improved+=err<prev; d.worse+=err>prev; d.unchanged+=err==prev;
    }
    d.ticks=std::max(d.ticks,ticks);
    d.digest=(d.digest^s.hash())*16777619u;
    ++d.cases;
}

// Shared level of a set of floors (mm) holding a volume (mm summed over cells), rounded down.
static int balance(std::vector<int> floors, uint64_t volume) {
    std::sort(floors.begin(),floors.end());
    uint64_t below=0;
    for (size_t k=0;k<floors.size();++k) {
        below+=floors[k];
        const uint64_t level=(volume+below)/(k+1);
        if (k+1==floors.size() || level<=uint64_t(floors[k+1])) return int(level);
    }
    return 0;
}

// A lake beside a crater dug from the wall, with unequal areas and floors.
static Deviation joinedBasins() {
    Deviation d;
    constexpr int n=17, wall=700;
    for (int trial=0;trial<40;++trial) {
        const int a=1+nextValue()%6, b=1+nextValue()%6, lakeFloor=nextValue()%200, craterFloor=nextValue()%200;
        const int depth=100+nextValue()%2400;
        Grid ground(n*n,wall), water(n*n);
        std::vector<int> cells, floors;
        for (int z=2;z<2+a;++z) for (int x=2;x<2+a;++x) {
            ground[z*n+x]=uint16_t(lakeFloor); water[z*n+x]=uint16_t(depth);
            cells.push_back(z*n+x); floors.push_back(10*lakeFloor);
        }
        Simulation s(n,water);
        const uint64_t mass=hydro_water_total(&s);
        // The crater touches the lake's east side along row 2.
        for (int z=2;z<2+b;++z) for (int x=2+a;x<2+a+b;++x) {
            assert(hydro_water_dig(&s,ground.data(),z*n+x,uint16_t(wall-craterFloor))==wall-craterFloor);
            cells.push_back(z*n+x); floors.push_back(10*craterFloor);
        }
        assert(s.removed==0);
        const int ticks=settle(s,ground,mass,400000);
        // Water cannot cross to a higher crater floor that the lake surface never reaches.
        int level=balance(floors,mass);
        if (craterFloor>lakeFloor && 10*lakeFloor+depth<=10*craterFloor) level=10*lakeFloor+depth;
        compare(d,s,ground,cells,std::vector<int>(cells.size(),level),ticks);
    }
    return d;
}

// A walled pit with a rough floor, drowned from a pile of water along one side.
static Deviation roughFloor() {
    Deviation d;
    constexpr int n=18, wall=1200;
    for (int trial=0;trial<24;++trial) {
        const int m=6+nextValue()%10;
        Grid ground(n*n,wall), water(n*n);
        std::vector<int> cells, floors;
        for (int z=1;z<=m;++z) for (int x=1;x<=m;++x) {
            ground[z*n+x]=uint16_t(nextValue()%51);
            cells.push_back(z*n+x); floors.push_back(10*ground[z*n+x]);
        }
        // Enough water to cover the highest floor by 100 to 400 mm, all of it in three columns.
        const uint64_t volume=uint64_t(m)*m*(600+nextValue()%300);
        for (int z=1;z<=m;++z) for (int x=1;x<=3;++x) water[z*n+x]=uint16_t(volume/(3*m));
        Simulation s(n,water);
        const uint64_t mass=hydro_water_total(&s);
        const int ticks=settle(s,ground,mass,400000);
        const int level=balance(floors,mass);
        assert(level>500);
        compare(d,s,ground,cells,std::vector<int>(cells.size(),level),ticks);
    }
    return d;
}

// A floor rising steadily from a deep end, with a shoreline part of the way up.
static Deviation beach() {
    Deviation d;
    constexpr int n=26, wall=1200;
    for (int trial=0;trial<24;++trial) {
        const int length=8+nextValue()%16, width=1+nextValue()%6, rise=1+nextValue()%8;
        Grid ground(n*n,wall), water(n*n);
        std::vector<int> cells, floors;
        for (int z=1;z<=width;++z) for (int x=1;x<=length;++x) {
            ground[z*n+x]=uint16_t((x-1)*rise);
            cells.push_back(z*n+x); floors.push_back(10*ground[z*n+x]);
        }
        // The starting column holds enough to wet roughly a quarter to three quarters of the slope.
        const int reach=length/4+nextValue()%(length/2);
        uint64_t volume=0;
        for (int x=1;x<=reach;++x) volume+=uint64_t(width)*10*rise*(reach-x+1);
        const int column=std::min<uint64_t>(60000,volume/width);
        for (int z=1;z<=width;++z) water[z*n+1+(trial%2 ? length-1 : 0)]=uint16_t(column);
        Simulation s(n,water);
        const uint64_t mass=hydro_water_total(&s);
        const int ticks=settle(s,ground,mass,400000);
        compare(d,s,ground,cells,std::vector<int>(cells.size(),balance(floors,mass)),ticks);
    }
    return d;
}

// Three pools on descending terraces joined by one-cell sills. The top pool overflows.
static Deviation cascade() {
    Deviation d;
    constexpr int n=24, wall=3000;
    for (int trial=0;trial<24;++trial) {
        const int side=2+nextValue()%4;
        int floor[3], sill[2];
        floor[0]=1200+nextValue()%300;
        sill[0]=floor[0]+20+nextValue()%80;
        floor[1]=sill[0]-150-nextValue()%300;
        sill[1]=floor[1]+20+nextValue()%80;
        floor[2]=sill[1]-150-nextValue()%300;
        Grid ground(n*n,wall), water(n*n);
        std::vector<int> cells, reference;
        std::vector<int> pool[3];
        for (int k=0;k<3;++k) {
            const int x0=1+k*(side+1);
            for (int z=1;z<=side;++z) for (int x=x0;x<x0+side;++x) {
                ground[z*n+x]=uint16_t(floor[k]);
                pool[k].push_back(z*n+x);
            }
            if (k<2) ground[1*n+x0+side]=uint16_t(sill[k]);
        }
        // Fill the top pool 0.2 to 1.2 m above its sill.
        const int start=10*(sill[0]-floor[0])+200+nextValue()%1000;
        for (int i:pool[0]) water[i]=uint16_t(start);
        Simulation s(n,water);
        const uint64_t mass=hydro_water_total(&s);
        const int ticks=settle(s,ground,mass,400000);
        // Each pool keeps water up to its sill and passes the rest downstream.
        uint64_t volume=mass;
        for (int k=0;k<3;++k) {
            const uint64_t capacity=k<2 ? uint64_t(pool[k].size())*10*(sill[k]-floor[k]) : volume;
            const uint64_t kept=std::min(volume,capacity);
            for (int i:pool[k]) { cells.push_back(i); reference.push_back(10*floor[k]+int(kept/pool[k].size())); }
            volume-=kept;
            if (k<2) { cells.push_back(1*n+1+k*(side+1)+side); reference.push_back(0); }
        }
        compare(d,s,ground,cells,reference,ticks);
    }
    return d;
}

// A flat trough filled from one end. Flow stops once neighbours differ by 1 mm, so a
// long surface can keep a slope. The widest end-to-end difference is reported.
static Deviation trough(int &slope, uint64_t &escaped, int wall=900) {
    Deviation d;
    constexpr int n=132;
    for (int length : {16,32,64,128}) for (int width : {1,4}) {
        Grid ground(n*n,wall), water(n*n);
        std::vector<int> cells, floors;
        for (int z=1;z<=width;++z) for (int x=1;x<=length;++x) {
            ground[z*n+x]=100;
            cells.push_back(z*n+x); floors.push_back(1000);
        }
        for (int z=1;z<=width;++z) for (int x=1;x<=4;++x) water[z*n+x]=uint16_t(125*length);
        Simulation s(n,water);
        const uint64_t mass=hydro_water_total(&s);
        const int ticks=settle(s,ground,mass,400000);
        compare(d,s,ground,cells,std::vector<int>(cells.size(),balance(floors,mass)),ticks);
        uint64_t inside=0;
        for (int i:cells) inside+=s.depth[i];
        escaped+=mass-inside;
        if (inside!=mass) std::cout<<"Trough "<<length<<" by "<<width<<": "<<mass-inside
            <<" L outside rim, "<<inside<<" of "<<mass<<" L retained\n";
        int low=65535, high=0;
        for (int i:cells) { low=std::min<int>(low,s.depth[i]); high=std::max<int>(high,s.depth[i]); }
        slope=std::max(slope,high-low);
        // Do not credit the in-channel reference with water outside its
        // walls. Report the original all-water metric above as well.
        hydro_level_report report{};
        assert(hydro_water_level_pools(&s,ground.data(),&report));
        const int retained=balance(floors,inside);
        for (int i:cells) assert(abs(10*ground[i]+s.depth[i]-retained)<=1);
    }
    return d;
}

// Four-neighbour flood fill from the perimeter, the connectivity the pipes use.
static Grid fill(const Grid &ground, int n, bool diagonal) {
    Grid level(ground);
    std::vector<char> done(n*n);
    std::vector<std::vector<int>> queue(65536);
    for (int i=0;i<n*n;++i) if (i%n==0 || i%n==n-1 || i/n==0 || i/n==n-1) { queue[level[i]].push_back(i); done[i]=1; }
    for (int h=0;h<65536;++h) for (size_t k=0;k<queue[h].size();++k) {
        const int i=queue[h][k];
        for (int dz=-1;dz<=1;++dz) for (int dx=-1;dx<=1;++dx) {
            if ((!dx && !dz) || (!diagonal && dx && dz)) continue;
            const int x=i%n+dx, z=i/n+dz;
            if (x<0 || x>=n || z<0 || z>=n || done[z*n+x]) continue;
            const int j=z*n+x;
            done[j]=1;
            level[j]=std::max(level[j],level[i]);
            queue[level[j]].push_back(j);
        }
    }
    return level;
}

// Rough ground draining to a low perimeter. Flood it, let it settle, cut eight cells, flood again.
// Every depression is shallower than the flood, so the fill level is the reference.
static Deviation floodedRelief(int &diagonalCells, int &diagonalGap, int &shippedGap) {
    Deviation d;
    constexpr int n=33;
    for (int trial=0;trial<8;++trial) {
        Grid ground(n*n), water(n*n);
        std::vector<int> cells;
        for (int z=1;z<n-1;++z) for (int x=1;x<n-1;++x) {
            const int edge=std::min({x,n-1-x,z,n-1-z});
            ground[z*n+x]=uint16_t(2000+4*edge+nextValue()%41);
            water[z*n+x]=500;
            cells.push_back(z*n+x);
        }
        Simulation s(n,water);
        uint64_t mass=hydro_water_total(&s);
        for (int phase=0;phase<2;++phase) {
            if (phase) {
                for (int k=0;k<8;++k) {
                    const int at=cells[nextValue()%cells.size()];
                    assert(hydro_water_dig(&s,ground.data(),at,uint16_t(1+nextValue()%10))>0);
                }
                // Top up through the depth array, then tell the next tick that every cell changed.
                for (int i:cells) { s.depth[i]=uint16_t(s.depth[i]+500); mass+=500; }
                assert(hydro_water_step(&s,ground.data(),hydro_region{0,0,n,n}));
            }
            const int ticks=settle(s,ground,mass,400000);
            const Grid four=fill(ground,n,false), eight=fill(ground,n,true);
            const auto shipped=terrain_hydro::solve(ground,n);
            assert(std::equal(eight.begin(),eight.end(),shipped.level.begin()));
            std::vector<int> reference;
            for (int i:cells) {
                reference.push_back(10*four[i]);
                assert(four[i]-ground[i]<=50);
                if (four[i]!=eight[i]) { ++diagonalCells; diagonalGap=std::max(diagonalGap,10*(four[i]-eight[i])); }
                if (eight[i]>ground[i]) shippedGap=std::max(shippedGap,abs(10*ground[i]+s.depth[i]-10*eight[i]));
            }
            compare(d,s,ground,cells,reference,ticks);
        }
    }
    return d;
}

// Prespecified validation family. Its local generator is independent of
// all legacy fixture seeds and does not participate in choosing the solver.
static Deviation independentRelief() {
    Deviation d;
    uint32_t rng=0xa51d28c3u;
    auto draw=[&](){ rng=1664525u*rng+1013904223u; return rng>>8; };
    for (int n:{17,25,41}) for (int trial=0;trial<6;++trial) {
        Grid ground(n*n), water(n*n);
        std::vector<int> cells, reference;
        const int grade=1+trial, spread=25+5*trial;
        for (int z=1;z<n-1;++z) for (int x=1;x<n-1;++x) {
            const int i=z*n+x, edge=std::min({x,n-1-x,z,n-1-z});
            ground[i]=uint16_t(1400+grade*edge+draw()%spread);
            water[i]=750;
            cells.push_back(i);
        }
        Simulation s(n,water);
        const uint64_t mass=hydro_water_total(&s);
        const int ticks=settle(s,ground,mass,400000);
        const Grid referenceFloor=fill(ground,n,false);
        for (int i:cells) {
            assert(referenceFloor[i]-ground[i]<75);
            reference.push_back(10*referenceFloor[i]);
        }
        compare(d,s,ground,cells,reference,ticks);
    }
    return d;
}

static void settling() {
    const Deviation a=joinedBasins(), b=roughFloor(), c=beach(), e=cascade();
    int cells=0, gap=0, shipped=0, slope=0;
    const Deviation f=floodedRelief(cells,gap,shipped);
    uint64_t escaped=0;
    const Deviation g=trough(slope,escaped);
    a.print("Joined basins"); b.print("Rough floor"); c.print("Beach"); e.print("Cascade"); f.print("Flooded relief");
    std::cout<<"Diagonal spills: "<<cells<<" of "<<f.cases*31*31<<" cell comparisons where the eight-neighbour solve sits up to "
        <<gap<<" mm below the four-neighbour reference, settled lakes up to "<<shipped<<" mm from the eight-neighbour level\n";
    g.print("Trough");
    std::cout<<"Trough surface difference end to end up to "<<slope<<" mm\n";
    // Measured limits with 20% allowance. The trough can keep 1 mm per cell over its 128 cells.
    assert(a.level<=8 && a.film<=3 && b.level<=13 && b.film==0 && c.level<=7 && c.film<=7);
    assert(e.level<=15 && e.film==0 && f.level<=15 && f.film<=10 && g.level<=94 && slope<=127);
    int sealedSlope=0;
    uint64_t sealedEscape=0;
    const Deviation sealed=trough(sealedSlope,sealedEscape,2000);
    sealed.print("High-rim trough");
    assert(escaped==5818 && sealedEscape==0);
    assert(b.postLevel<=1 && sealed.postLevel<=1 && b.pools>0 && g.pools>0);
    // Preserve both sets of measurements, including the two over-topped
    // troughs and the unresolved 13 mm residual on partly moving relief.
    assert(a.postLevel<=3 && c.postLevel<=6 && e.postLevel<=10 && f.postLevel<=13 && g.postLevel<=17);
    constexpr uint32_t leveled[]={1178503371u,643994349u,1483426885u,2819777379u,1002009444u,1032493817u,2982545069u};
    const uint32_t measured[]={a.postDigest,b.postDigest,c.postDigest,e.postDigest,f.postDigest,g.postDigest,sealed.postDigest};
    assert(std::equal(std::begin(measured),std::end(measured),std::begin(leveled)));
    constexpr uint32_t expected[]={514115771u,3058543047u,123728765u,1008300641u,1002009444u,600667045u};
    const uint32_t digests[]={a.digest,b.digest,c.digest,e.digest,f.digest,g.digest};
    assert(std::equal(std::begin(digests),std::end(digests),std::begin(expected)));
    const Deviation held=independentRelief();
    held.print("Independent relief");
    // Frozen before the first independent relief run. Preserve the original
    // low rim, the 64-cycle limit and individual cells that got worse.
    assert(held.cases==18 && held.digest==3011095657u && held.postDigest==held.digest);
    assert(f.relaxedLevel<=1 && f.relaxedFilm<=1 && held.relaxedLevel<=6 && held.relaxedFilm<=6);
    assert(f.afterAbs<f.beforeAbs && held.afterAbs<held.beforeAbs);
    assert(f.worse==3 && held.worse==8 && g.relaxedLevel==15 && sealed.relaxedLevel==0);
    constexpr uint32_t settled[]={1132669993u,643994349u,2056590333u,2342907365u,4187816218u,1404157307u,2982545069u,2749014959u};
    const uint32_t actual[]={a.relaxedDigest,b.relaxedDigest,c.relaxedDigest,e.relaxedDigest,
                             f.relaxedDigest,g.relaxedDigest,sealed.relaxedDigest,held.relaxedDigest};
    assert(std::equal(std::begin(actual),std::end(actual),std::begin(settled)));
}

int main() { closed(); activeParity(); cases(); rain(); speed(); resume(); levelPools(); residualEdges(); settling(); }
