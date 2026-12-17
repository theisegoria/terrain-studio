#include <metal_stdlib>
using namespace metal;
struct Vertex { float3 position, normal, color; };
struct Surface {
    float4 position [[position]];
    float3 normal, color;
    float2 map;
    uint ground [[flat]];
};

float3 rotateScene(float3 p, float4 camera) {
    float s = sin(camera.x), c = cos(camera.x);
    float3 q = float3(c*p.x+s*p.z, p.y, -s*p.x+c*p.z);
    s = sin(camera.y); c = cos(camera.y);
    return float3(q.x, c*q.y-s*q.z, s*q.y+c*q.z);
}

vertex Surface sceneVertex(const device Vertex *vertices [[buffer(0)]], constant float4 &camera [[buffer(1)]],
                          constant float2 &grid [[buffer(2)]],
                          uint index [[vertex_id]]) {
    Vertex in = vertices[index];
    float3 pos = rotateScene(in.position, camera);
    float scale = min(0.78f, 0.61f * camera.w) * camera.z;
    float w = 1.0f - 0.105f * pos.z;
    float4 clip = float4(pos.x * scale / camera.w, pos.y * scale, 0.5f - 0.18f*pos.z, w);
    return { clip, rotateScene(in.normal, camera), in.color, in.position.xz * grid.y + 0.5f, uint(index < uint(grid.x)) };
}

float3 diagnosticShade(float3 normal, float3 tint) {
    float3 n = normalize(normal);
    if (n.z < 0) n = -n;
    float3 l = normalize(float3(-0.4, 0.75, 0.55));
    float diffuse = 0.48f + 0.54f * saturate(dot(n,l));
    float spec = 0.11f * pow(saturate(dot(n, normalize(l + float3(0,0,1)))), 30.0f);
    return max(tint,0.0f) * diffuse + spec;
}

float4 paint(float3 color, float2 map, uint ground, float4 brush, texture2d<float> trail) {
    if (ground && brush.z > 0.0f) {
        constexpr sampler linearFilter(coord::normalized, address::clamp_to_edge, filter::linear);
        float stroke = brush.w > 0.0f ? trail.sample(linearFilter, map, level(0)).r : 0.0f;
        float d = distance(map, brush.xy);
        float pixel = clamp(fwidth(d), 1.0e-6f, brush.z * 0.22f);
        float rim = abs(d-brush.z)/pixel;
        float fill = 1.0f - smoothstep(0.0f, brush.z, d);
        color = mix(color, float3(0.94f,0.72f,0.15f), max(0.65f*stroke,0.28f*fill));
        color = mix(color, float3(0.025f), 0.8f*(1.0f-smoothstep(1.6f,2.6f,rim)));
        color = mix(color, float3(1.0f), 1.0f-smoothstep(0.45f,1.2f,rim));
    }
    return float4(color,1);
}

fragment float4 sceneFragment(Surface in [[stage_in]], constant float4 &brush [[buffer(0)]],
                              texture2d<float> trail [[texture(0)]]) {
    return paint(diagnosticShade(in.normal,in.color),in.map,in.ground,brush,trail);
}

float terrainHash(float2 p) {
    float3 q = fract(p.xyx * float3(0.1031f,0.11369f,0.13787f));
    q += dot(q,q.yzx+19.19f);
    return fract((q.x+q.y)*q.z);
}

// Field-anchored variation. Fade each octave before it becomes narrower
// than a pixel, so an orbit does not turn fine rock grain into shimmer.
float terrainGrain(float2 p, float frequency, float footprint) {
    float2 uv = p*frequency;
    float2 i = floor(uv), f = fract(uv);
    f = f*f*(3-2*f);
    float a = mix(terrainHash(i),terrainHash(i+float2(1,0)),f.x);
    float b = mix(terrainHash(i+float2(0,1)),terrainHash(i+float2(1,1)),f.x);
    return (mix(a,b,f.y)-0.5f) * (1-smoothstep(0.18f,0.65f,frequency*footprint));
}

float3 shadedRelief(float2 map, float4 normalLight, float3 material, float elevation) {
    float3 n = normalize(normalLight.xyz);
    float height = material.x, moisture = material.y, depth = material.z;
    float slope = 1-saturate(n.y);
    float footprint = max(length(dfdx(map)),length(dfdy(map)));
    float2 p = float2(map.x+0.37f*map.y,map.y-0.37f*map.x);
    float2 valley = float2(map.x-0.66f*map.y,0.66f*map.x+map.y);
    float patch = terrainGrain(p,8,footprint);
    float cloud = terrainGrain(valley+0.025f*patch,29,footprint);
    float grit = terrainGrain(p,132,footprint);
    float fleck = terrainGrain(valley,367,footprint);
    float variation = 0.49f*patch + 0.31f*cloud + 0.20f*grit;
    // Vary reflectance across exposed rock using both plan coordinates
    // and measured height. Leave the computed slope and normals alone.
    float2 outcrop = p + float2(-0.27f,0.46f)*height + 0.012f*cloud;
    float rockFootprint = max(length(dfdx(outcrop)),length(dfdy(outcrop)));
    float mineral = terrainGrain(outcrop,81,rockFootprint);
    float chip = terrainGrain(outcrop.yx+0.23f*valley,273,rockFootprint);
    float grassGrain = 0.16f*cloud+0.29f*grit+0.47f*fleck;
    float rockGrain = 0.16f*grit+0.28f*mineral+0.45f*chip;
    float stone = smoothstep(0.08f,0.28f,slope+0.16f*variation+0.05f*mineral);
    float damp = smoothstep(0.04f,0.85f,moisture);
    float3 low = mix(float3(0.036f,0.093f,0.046f),float3(0.19f,0.27f,0.081f),
                     smoothstep(0.16f,0.61f,height+0.21f*variation));
    low = mix(low,float3(0.065f,0.15f,0.115f),0.60f*damp);
    float3 grass = mix(low,float3(0.37f,0.291f,0.129f),smoothstep(0.52f,0.71f,height+0.20f*variation));
    float3 rock = mix(float3(0.131f,0.15f,0.17f),float3(0.34f,0.282f,0.224f),
                      smoothstep(-0.31f,0.29f,variation+0.16f*mineral+0.17f*n.x));
    float frost = height-0.26f*slope+0.11f*variation-0.04f*n.x;
    float snow = smoothstep(0.717f,0.79f,frost);
    float3 albedo = mix(grass*(1+grassGrain),rock*(1+rockGrain),stone);
    albedo = mix(albedo,float3(0.70f,0.78f,0.90f)*(1+0.24f*rockGrain),snow);

    float3 sun = normalize(float3(-1,0.98f,-0.5f));
    float diffuse = saturate(dot(n,sun));
    float3 light = float3(0.30f,0.39f,0.54f)*(0.55f+0.45f*n.y)
                 + float3(1.08f,0.95f,0.76f)*diffuse;
    float3 land = albedo * light * normalLight.w;

    // A film of rain darkens the slope. A pool reveals shallow teal
    // above its bed, then deep blue as the solved column gets thicker.
    float amount = max(0.0f,depth);
    float edge = max(0.001f,0.70f*fwidth(amount));
    float coverage = smoothstep(0.0f,edge,amount);
    float runoff = smoothstep(0.035f,0.3f,slope)*(1-smoothstep(0.04f,0.22f,amount));
    float water = coverage * (amount/(amount+0.065f)) * (1-0.72f*runoff);
    float3 lake = mix(float3(0.015f,0.285f,0.245f),float3(0.008f,0.054f,0.103f),amount/(amount+1.4f));
    float sky = pow(1-saturate(elevation),4.0f);
    lake = mix(lake,float3(0.38f,0.59f,0.76f),0.065f+0.54f*sky);
    lake *= (0.42f+0.58f*normalLight.w)*(1+0.07f*grit+0.05f*fleck);
    land *= 1-0.25f*smoothstep(0.0f,0.024f,amount);
    return mix(land,lake,water);
}

// Each triangle projects its own wet vertices onto its dry bank. A dry
// corner shared by unrelated pools must never carry a single water level.
// Both inputs are in mm. Float represents every integral mm up to the
// maximum transient surface of 655350 + 65535 = 720885 mm exactly.
float bankDepth(float3 ground, float3 depth, float3 weights) {
    float3 wet = select(float3(0),weights,depth > 0);
    float coverage = wet.x+wet.y+wet.z;
    if (coverage == 0) return 0;
    float3 level = ground+depth;
    // Subtract integer heights before interpolating small differences.
    // On a downhill spill, cap the water at the original linear depth.
    float3 gap = (level.x-ground)*wet.x + (level.y-ground)*wet.y + (level.z-ground)*wet.z;
    return dot(weights,depth) + dot(weights-wet,min(gap,0.0f))/coverage;
}

float terrainDepthMM(float4 a, float4 b, float4 c, float4 d, float2 p, bool second, float depthUnit) {
    // The grid uses the b-c diagonal. Clamp extrapolated sample centres
    // at antialiased silhouettes and renormalize the resulting weights.
    float2 q = second ? 1-p.yx : p;
    float3 bary = float3(max(0.0f,1-q.x-q.y),q);
    bary /= bary.x+bary.y+bary.z;
    float4 corner = second ? d : a;
    float3 ground = float3(corner.x,b.x,c.x)*10;
    float3 depth = float3(corner.z,b.z,c.z)*depthUnit;
    return bankDepth(ground,depth,bary);
}

fragment float4 reliefFragment(Surface in [[stage_in]],constant float4 &brush [[buffer(0)]],
                                constant float3 &units [[buffer(1)]],texture2d<float> trail [[texture(0)]],
                                texture2d<float> lighting [[texture(1)]],
                                texture2d<ushort,access::read> field [[texture(2)]],uint primitive [[primitive_id]]) {
    // Share the original vertex shader so that depth, silhouettes and
    // the brush projection agree bit for bit in both display modes.
    constexpr sampler bilinear(coord::normalized,address::clamp_to_edge,filter::linear);
    uint cells = field.get_width()-1;
    float2 uv = (saturate(in.map)*float(cells)+0.5f)/float(cells+1);
    float4 normalLight = lighting.sample(bilinear,uv,level(0));
    uint cell = primitive/2;
    uint2 origin = uint2(cell%cells,cell/cells);
    float2 p = saturate(in.map*float(cells)-float2(origin));
    float4 a = float4(field.read(origin));
    float4 b = float4(field.read(origin+uint2(1,0)));
    float4 c = float4(field.read(origin+uint2(0,1)));
    float4 d = float4(field.read(origin+uint2(1,1)));
    float2 soil = mix(mix(a.xy,b.xy,p.x),mix(c.xy,d.xy,p.x),p.y);
    float signedDepth = terrainDepthMM(a,b,c,d,p,primitive%2 != 0,units.z);
    float3 material = float3(soil.x*units.y,soil.y/255.0f,signedDepth*0.001f);
    float3 color = shadedRelief(in.map,normalLight,material,units.x);
    // The diagnostic mask belongs to a cell, so skip bilinear filtering
    // for this value. Both triangles inherit the original gold colour.
    if (a.w > 0) {
        color = diagnosticShade(in.normal,in.color);
    }
    return paint(color,in.map,in.ground,brush,trail);
}
