#include "../../Runtime/terrain_grid.h"
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <iostream>

// Independent references: Simpson quadrature of the WGS 84 meridian, the
// ellipsoid's radii of curvature and central differences of the projection.
static const double pi=TERRAIN_GRID_PI, a=TERRAIN_GRID_A, f=TERRAIN_GRID_F, e2=f*(2-f);
static uint32_t randomValue=2718;
static double nextUnit() {
    randomValue=randomValue*1664525u+1013904223u;
    return randomValue/4294967296.0;
}
static double meridional(double phi) { return a*(1-e2)/std::pow(1-e2*std::sin(phi)*std::sin(phi),1.5); }
static double normal(double phi) { return a/std::sqrt(1-e2*std::sin(phi)*std::sin(phi)); }
static double arc(double phi) {
    const int steps=20000;
    const double h=phi/steps;
    double sum=meridional(0)+meridional(phi);
    for (int i=1;i<steps;++i) sum+=(i%2 ? 4 : 2)*meridional(i*h);
    return sum*h/3;
}

static void frame() {
    terrain_grid_frame g{600000,6100000,-120,0,0,0};
    double p[3], q[2];
    terrain_grid_to_projected(&g,12,13,65535,p);
    assert(p[0]==600012 && p[1]==6099987 && p[2]==535.35);
    g.rotation_deg=90;
    terrain_grid_to_projected(&g,0,-1,0,p);
    assert(std::fabs(p[0]-600001)<1e-9 && std::fabs(p[1]-6100000)<1e-9);
    terrain_grid_to_projected(&g,1,0,0,p);
    assert(std::fabs(p[0]-600000)<1e-9 && std::fabs(p[1]-6099999)<1e-9);
    double worst=0;
    for (int i=0;i<100000;++i) {
        g.rotation_deg=nextUnit()*719.9-359.95;
        const double x=nextUnit()*2048, z=nextUnit()*2048;
        terrain_grid_to_projected(&g,x,z,0,p);
        terrain_grid_from_projected(&g,p[0],p[1],q);
        worst=std::max({worst,std::fabs(q[0]-x),std::fabs(q[1]-z)});
        const double length=std::hypot(p[0]-g.easting_m,p[1]-g.northing_m);
        assert(std::fabs(length-std::hypot(x,z))<1e-6);
    }
    std::cout<<"Rotated frame round trip "<<worst<<" m over 100000 points\n";
    assert(worst<1e-6);
    g.rotation_deg=30;
    int x=-1,z=-1;
    terrain_grid_to_projected(&g,64.4,0.49,0,p);
    assert(terrain_grid_cell(&g,65,p[0],p[1],&x,&z) && x==64 && z==0);
    terrain_grid_to_projected(&g,64.51,0,0,p);
    assert(!terrain_grid_cell(&g,65,p[0],p[1],&x,&z) && x==64);
    terrain_grid_to_projected(&g,-0.51,3,0,p);
    assert(!terrain_grid_cell(&g,65,p[0],p[1],&x,&z));
    assert(terrain_grid_valid(&g));
    g.rotation_deg=360; assert(!terrain_grid_valid(&g));
    g.rotation_deg=NAN; assert(!terrain_grid_valid(&g));
    g.rotation_deg=0; g.utm_zone=61; assert(!terrain_grid_valid(&g));
    g.utm_zone=0; g.easting_m=INFINITY; assert(!terrain_grid_valid(&g));
}

static void meridian() {
    double e,n,worst=0,scale=0;
    assert(terrain_grid_utm_forward(31,0,0,3,&e,&n,nullptr) && e==500000 && n==0);
    assert(terrain_grid_utm_forward(31,1,0,3,&e,&n,nullptr) && e==500000 && n==10000000);
    for (int degrees=-80;degrees<=84;degrees+=4) {
        terrain_grid_geodetic g{};
        assert(terrain_grid_utm_forward(31,0,degrees,3,&e,&n,&g));
        worst=std::max(worst,std::fabs(n-TERRAIN_GRID_K0*arc(degrees*pi/180)));
        scale=std::max(scale,std::fabs(g.scale-TERRAIN_GRID_K0));
        assert(e==500000 && g.convergence_deg==0);
    }
    std::cout<<"Central meridian against quadrature "<<worst*1000<<" mm, scale error "<<scale<<"\n";
    assert(worst<5e-4 && scale<1e-9);
}

static void conformal() {
    const double h=1e-6;
    double scaleError=0, angleError=0, convergenceError=0, forwardError=0, inverseError=0;
    int points=0;
    for (int zone : {1,17,31,56,60}) for (int south=0;south<2;++south)
    for (double latitude=-79.9;latitude<=83.9;latitude+=4.1) for (double offset=-6;offset<=6;offset+=0.75) {
        const double longitude=terrain_grid_meridian(zone)+offset, phi=latitude*pi/180;
        auto project=[&](double dphi,double dlambda,double *e,double *n) {
            assert(terrain_grid_utm_forward(zone,south,latitude+dphi*180/pi,longitude+dlambda*180/pi,e,n,nullptr));
        };
        terrain_grid_geodetic g{}, back{};
        double e,n;
        assert(terrain_grid_utm_forward(zone,south,latitude,longitude,&e,&n,&g));
        assert(terrain_grid_utm_inverse(zone,south,e,n,&back));
        double wrapped=std::fabs(back.longitude_deg-g.longitude_deg);
        inverseError=std::max({inverseError,std::fabs(back.latitude_deg-latitude)*pi/180*a,
            wrapped*pi/180*a*std::cos(phi)});
        assert(std::fabs(back.scale-g.scale)<1e-9 && std::fabs(back.convergence_deg-g.convergence_deg)<1e-7);
        double e2m,n2m;
        assert(terrain_grid_utm_forward(zone,south,back.latitude_deg,back.longitude_deg,&e2m,&n2m,nullptr));
        forwardError=std::max(forwardError,std::hypot(e2m-e,n2m-n));
        if (std::fabs(offset)>5.999) continue;
        double ea,na,eb,nb,ec,nc,ed,nd;
        project(h,0,&ea,&na); project(-h,0,&eb,&nb);
        project(0,h,&ec,&nc); project(0,-h,&ed,&nd);
        const double northE=(ea-eb)/(2*h), northN=(na-nb)/(2*h), eastE=(ec-ed)/(2*h), eastN=(nc-nd)/(2*h);
        const double k1=std::hypot(northE,northN)/meridional(phi);
        const double k2=std::hypot(eastE,eastN)/(normal(phi)*std::cos(phi));
        scaleError=std::max({scaleError,std::fabs(k1-g.scale),std::fabs(k2-g.scale)});
        angleError=std::max(angleError,std::fabs(northE*eastE+northN*eastN)/
            (std::hypot(northE,northN)*std::hypot(eastE,eastN)));
        convergenceError=std::max(convergenceError,std::fabs(g.convergence_deg+std::atan2(northE,northN)*180/pi));
        ++points;
    }
    std::cout<<"Conformal checks at "<<points<<" points: scale "<<scaleError<<", right angle "<<angleError
        <<", convergence "<<convergenceError<<" deg\n";
    std::cout<<"Geodetic round trip "<<inverseError*1000<<" mm, projected round trip "<<forwardError*1000<<" mm\n";
    assert(points>2000 && scaleError<2e-8 && angleError<2e-8 && convergenceError<2e-6);
    assert(inverseError<1e-3 && forwardError<1e-3);
}

static void landmarks() {
    // Published position of the CN Tower, rounded to 0.1 arc second of longitude.
    double e,n;
    terrain_grid_geodetic g{};
    assert(terrain_grid_utm_forward(17,0,43+38/60.0+33.24/3600,-(79+23/60.0+13.7/3600),&e,&n,&g));
    std::cout.precision(10);
    std::cout<<"Zone 17 landmark "<<e<<" E "<<n<<" N, scale "<<g.scale<<", convergence "<<g.convergence_deg<<" deg\n";
    assert(std::fabs(e-630084)<2.5 && std::fabs(n-4833438)<2.5);
    assert(g.scale>0.9996 && g.scale<1 && g.convergence_deg>1 && g.convergence_deg<1.2);
    assert(!terrain_grid_utm_forward(0,0,10,3,&e,&n,nullptr));
    assert(!terrain_grid_utm_forward(31,0,84.01,3,&e,&n,nullptr));
    assert(!terrain_grid_utm_forward(31,0,-80.01,3,&e,&n,nullptr));
    assert(!terrain_grid_utm_forward(31,0,10,9.01,&e,&n,nullptr));
    assert(!terrain_grid_utm_forward(31,0,NAN,3,&e,&n,nullptr));
    assert(terrain_grid_utm_forward(1,0,10,179.5,&e,&n,nullptr) && e<500000);
    assert(terrain_grid_utm_forward(60,0,10,-179.5,&e,&n,nullptr) && e>500000);
    for (double latitude : {-80.0,84.0}) for (double offset : {-6.0,6.0}) {
        terrain_grid_geodetic edge{};
        assert(terrain_grid_utm_forward(31,0,latitude,3+offset,&e,&n,nullptr));
        assert(terrain_grid_utm_inverse(31,0,e,n,&edge));
        assert(terrain_grid_utm_forward(31,0,edge.latitude_deg,edge.longitude_deg,&e,&n,nullptr));
    }
    assert(!terrain_grid_utm_inverse(31,0,500000,9.5e6,&g));
    assert(!terrain_grid_utm_inverse(31,0,2.5e6,1e6,&g));
    assert(!terrain_grid_utm_inverse(31,0,NAN,1e6,&g));
    terrain_grid_frame frame{334000,6252000,0,12.5,56,1};
    double p[2];
    assert(terrain_grid_to_geodetic(&frame,100,200,&g) && g.latitude_deg<-33 && g.latitude_deg>-34.5);
    assert(terrain_grid_from_geodetic(&frame,g.latitude_deg,g.longitude_deg,p));
    assert(std::fabs(p[0]-100)<1e-3 && std::fabs(p[1]-200)<1e-3);
    frame.utm_zone=0;
    assert(!terrain_grid_to_geodetic(&frame,100,200,&g) && !terrain_grid_from_geodetic(&frame,-33.8,151.2,p));
}

int main() { frame(); meridian(); conformal(); landmarks(); }
