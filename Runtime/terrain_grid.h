#ifndef TERRAIN_GRID_H
#define TERRAIN_GRID_H
#include <math.h>

/* Header-only C99. Map one-metre grid samples to a projected metre frame and,
   for a WGS 84 UTM zone, to latitude and longitude in degrees. No allocation.
   Sample (0,0) sits at the origin. X grows along grid east and Z along grid south.
   rotation_deg is the bearing of grid north (-Z) clockwise from projected north.
   One sample is one projected metre. No datum shift or geoid model is applied. */
typedef struct {
    double easting_m, northing_m, datum_m;
    double rotation_deg;
    int utm_zone; /* 0 for none, otherwise 1...60 */
    int south;    /* non-zero adds the southern false northing */
} terrain_grid_frame;

typedef struct {
    double latitude_deg, longitude_deg;
    double scale;           /* projected metres per ground metre at the point */
    double convergence_deg; /* bearing of projected north clockwise from true north */
} terrain_grid_geodetic;

#define TERRAIN_GRID_PI 3.14159265358979323846
#define TERRAIN_GRID_A 6378137.0
#define TERRAIN_GRID_F (1.0/298.257223563)
#define TERRAIN_GRID_K0 0.9996
#define TERRAIN_GRID_MAX_OFFSET_DEG 6.0
#define TERRAIN_GRID_SLACK_DEG 1e-9 /* keeps a round trip at the edge of the window */

static inline int terrain_grid_valid(const terrain_grid_frame *f) {
    return f && fabs(f->easting_m)<=1e9 && fabs(f->northing_m)<=1e9 && fabs(f->datum_m)<=1e6 &&
        f->rotation_deg>-360.0 && f->rotation_deg<360.0 && f->utm_zone>=0 && f->utm_zone<=60;
}

/* out receives easting, northing and elevation in metres. */
static inline void terrain_grid_to_projected(const terrain_grid_frame *f, double x, double z,
                                             double height_cm, double out[3]) {
    const double t=f->rotation_deg*(TERRAIN_GRID_PI/180.0);
    const double c=f->rotation_deg==0.0 ? 1.0 : cos(t), s=f->rotation_deg==0.0 ? 0.0 : sin(t);
    out[0]=f->easting_m+x*c-z*s;
    out[1]=f->northing_m-x*s-z*c;
    out[2]=f->datum_m+height_cm/100;
}

/* out receives fractional grid X and Z. */
static inline void terrain_grid_from_projected(const terrain_grid_frame *f, double easting_m,
                                               double northing_m, double out[2]) {
    const double t=f->rotation_deg*(TERRAIN_GRID_PI/180.0);
    const double c=f->rotation_deg==0.0 ? 1.0 : cos(t), s=f->rotation_deg==0.0 ? 0.0 : sin(t);
    const double de=easting_m-f->easting_m, dn=northing_m-f->northing_m;
    out[0]=de*c-dn*s;
    out[1]=-de*s-dn*c;
}

/* Nearest sample, ties away from zero. Returns 0 when it lies outside a side x side grid. */
static inline int terrain_grid_cell(const terrain_grid_frame *f, int side, double easting_m,
                                    double northing_m, int *x, int *z) {
    double p[2];
    terrain_grid_from_projected(f,easting_m,northing_m,p);
    const double cx=round(p[0]), cz=round(p[1]);
    if (!(cx>=0 && cz>=0 && cx<=side-1 && cz<=side-1)) return 0;
    *x=(int)cx; *z=(int)cz;
    return 1;
}

typedef struct { double n, radius, alpha[3], beta[3], e; } terrain_grid_series;

static inline terrain_grid_series terrain_grid_constants(void) {
    terrain_grid_series k;
    const double n=TERRAIN_GRID_F/(2.0-TERRAIN_GRID_F), n2=n*n, n3=n2*n;
    k.n=n;
    k.radius=TERRAIN_GRID_A/(1.0+n)*(1.0+n2/4.0+n2*n2/64.0);
    k.alpha[0]=n/2.0-2.0*n2/3.0+5.0*n3/16.0;
    k.alpha[1]=13.0*n2/48.0-3.0*n3/5.0;
    k.alpha[2]=61.0*n3/240.0;
    k.beta[0]=n/2.0-2.0*n2/3.0+37.0*n3/96.0;
    k.beta[1]=n2/48.0+n3/15.0;
    k.beta[2]=17.0*n3/480.0;
    k.e=sqrt(TERRAIN_GRID_F*(2.0-TERRAIN_GRID_F));
    return k;
}

static inline double terrain_grid_meridian(int zone) { return 6.0*zone-183.0; }

/* Scale and convergence from the conformal coordinates of a point. */
static inline void terrain_grid_metric(const terrain_grid_series *k, double xi, double eta,
                                       double tau, double tau_conformal, terrain_grid_geodetic *g) {
    double p=1.0, q=0.0;
    for (int j=1;j<=3;++j) {
        p+=2.0*j*k->alpha[j-1]*cos(2.0*j*xi)*cosh(2.0*j*eta);
        q+=2.0*j*k->alpha[j-1]*sin(2.0*j*xi)*sinh(2.0*j*eta);
    }
    const double e2=k->e*k->e;
    /* Conformal sphere to plane, then ellipsoid to conformal sphere. */
    const double plane=sqrt(p*p+q*q)*cosh(eta);
    const double sphere=sqrt(1.0+tau*tau)*sqrt(1.0-e2*tau*tau/(1.0+tau*tau))/sqrt(1.0+tau_conformal*tau_conformal);
    g->scale=TERRAIN_GRID_K0*k->radius/TERRAIN_GRID_A*plane*sphere;
    g->convergence_deg=(atan(tan(xi)*tanh(eta))+atan2(q,p))*(180.0/TERRAIN_GRID_PI);
}

/* WGS 84 latitude and longitude in degrees to UTM metres in the given zone.
   Accepts 80 S to 84 N within six degrees of the zone's central meridian. */
static inline int terrain_grid_utm_forward(int zone, int south, double latitude_deg, double longitude_deg,
                                           double *easting_m, double *northing_m, terrain_grid_geodetic *g) {
    if (zone<1 || zone>60 || !(latitude_deg>=-80.0-TERRAIN_GRID_SLACK_DEG &&
        latitude_deg<=84.0+TERRAIN_GRID_SLACK_DEG)) return 0;
    double offset=fmod(longitude_deg-terrain_grid_meridian(zone),360.0);
    if (offset>180.0) offset-=360.0;
    if (offset<-180.0) offset+=360.0;
    if (!(fabs(offset)<=TERRAIN_GRID_MAX_OFFSET_DEG+TERRAIN_GRID_SLACK_DEG)) return 0;
    const terrain_grid_series k=terrain_grid_constants();
    const double phi=latitude_deg*(TERRAIN_GRID_PI/180.0), lambda=offset*(TERRAIN_GRID_PI/180.0);
    const double tau=tan(phi);
    const double sigma=sinh(k.e*atanh(k.e*tau/sqrt(1.0+tau*tau)));
    const double conformal=tau*sqrt(1.0+sigma*sigma)-sigma*sqrt(1.0+tau*tau);
    const double xi=atan2(conformal,cos(lambda));
    const double eta=asinh(sin(lambda)/sqrt(conformal*conformal+cos(lambda)*cos(lambda)));
    double x=eta, y=xi;
    for (int j=1;j<=3;++j) {
        y+=k.alpha[j-1]*sin(2.0*j*xi)*cosh(2.0*j*eta);
        x+=k.alpha[j-1]*cos(2.0*j*xi)*sinh(2.0*j*eta);
    }
    *easting_m=500000.0+TERRAIN_GRID_K0*k.radius*x;
    *northing_m=(south ? 10000000.0 : 0.0)+TERRAIN_GRID_K0*k.radius*y;
    if (g) {
        g->latitude_deg=latitude_deg;
        g->longitude_deg=terrain_grid_meridian(zone)+offset;
        terrain_grid_metric(&k,xi,eta,tau,conformal,g);
    }
    return 1;
}

/* UTM metres to WGS 84 degrees. Returns 0 outside the forward domain. */
static inline int terrain_grid_utm_inverse(int zone, int south, double easting_m, double northing_m,
                                           terrain_grid_geodetic *g) {
    if (zone<1 || zone>60 || !g || !(fabs(easting_m)<=1e9) || !(fabs(northing_m)<=1e9)) return 0;
    const terrain_grid_series k=terrain_grid_constants();
    const double y=(northing_m-(south ? 10000000.0 : 0.0))/(TERRAIN_GRID_K0*k.radius);
    const double x=(easting_m-500000.0)/(TERRAIN_GRID_K0*k.radius);
    if (!(fabs(y)<1.5) || !(fabs(x)<0.2)) return 0;
    double xi=y, eta=x;
    for (int j=1;j<=3;++j) {
        xi-=k.beta[j-1]*sin(2.0*j*y)*cosh(2.0*j*x);
        eta-=k.beta[j-1]*cos(2.0*j*y)*sinh(2.0*j*x);
    }
    const double conformal=sin(xi)/sqrt(sinh(eta)*sinh(eta)+cos(xi)*cos(xi));
    const double e2=k.e*k.e;
    double tau=conformal;
    for (int i=0;i<8;++i) {
        const double sigma=sinh(k.e*atanh(k.e*tau/sqrt(1.0+tau*tau)));
        const double trial=tau*sqrt(1.0+sigma*sigma)-sigma*sqrt(1.0+tau*tau);
        const double step=(conformal-trial)/sqrt(1.0+trial*trial)*
            (1.0+(1.0-e2)*tau*tau)/((1.0-e2)*sqrt(1.0+tau*tau));
        tau+=step;
        if (fabs(step)<=1e-15*(1.0+fabs(tau))) break;
    }
    const double latitude=atan(tau)*(180.0/TERRAIN_GRID_PI);
    const double offset=atan2(sinh(eta),cos(xi))*(180.0/TERRAIN_GRID_PI);
    if (!(latitude>=-80.0-TERRAIN_GRID_SLACK_DEG && latitude<=84.0+TERRAIN_GRID_SLACK_DEG) ||
        !(fabs(offset)<=TERRAIN_GRID_MAX_OFFSET_DEG+TERRAIN_GRID_SLACK_DEG)) return 0;
    g->latitude_deg=latitude;
    g->longitude_deg=terrain_grid_meridian(zone)+offset;
    /* Evaluate the metric at the forward conformal coordinates of the result. */
    const double lambda=offset*(TERRAIN_GRID_PI/180.0);
    const double forward_xi=atan2(conformal,cos(lambda));
    const double forward_eta=asinh(sin(lambda)/sqrt(conformal*conformal+cos(lambda)*cos(lambda)));
    terrain_grid_metric(&k,forward_xi,forward_eta,tau,conformal,g);
    return 1;
}

/* Latitude and longitude of a fractional grid position. Needs a UTM zone. */
static inline int terrain_grid_to_geodetic(const terrain_grid_frame *f, double x, double z,
                                           terrain_grid_geodetic *g) {
    double p[3];
    if (!terrain_grid_valid(f) || !f->utm_zone) return 0;
    terrain_grid_to_projected(f,x,z,0.0,p);
    return terrain_grid_utm_inverse(f->utm_zone,f->south,p[0],p[1],g);
}

/* Fractional grid position of a latitude and longitude. Needs a UTM zone. */
static inline int terrain_grid_from_geodetic(const terrain_grid_frame *f, double latitude_deg,
                                             double longitude_deg, double out[2]) {
    double e, n;
    if (!terrain_grid_valid(f) || !f->utm_zone) return 0;
    if (!terrain_grid_utm_forward(f->utm_zone,f->south,latitude_deg,longitude_deg,&e,&n,0)) return 0;
    terrain_grid_from_projected(f,e,n,out);
    return 1;
}
#endif
