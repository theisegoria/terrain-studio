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

fragment float4 sceneFragment(Surface in [[stage_in]], constant float4 &brush [[buffer(0)]],
                              texture2d<float> trail [[texture(0)]]) {
    float3 n = normalize(in.normal);
    if (n.z < 0) n = -n;
    float3 l = normalize(float3(-0.4, 0.75, 0.55));
    float diffuse = 0.48f + 0.54f * saturate(dot(n,l));
    float spec = 0.11f * pow(saturate(dot(n, normalize(l + float3(0,0,1)))), 30.0f);
    float3 color = max(in.color,0.0f) * diffuse + spec;
    if (in.ground && brush.z > 0.0f) {
        constexpr sampler linearFilter(coord::normalized, address::clamp_to_edge, filter::linear);
        float stroke = brush.w > 0.0f ? trail.sample(linearFilter, in.map, level(0)).r : 0.0f;
        float d = distance(in.map, brush.xy);
        float pixel = clamp(fwidth(d), 1.0e-6f, brush.z * 0.22f);
        float rim = abs(d-brush.z)/pixel;
        float fill = 1.0f - smoothstep(0.0f, brush.z, d);
        color = mix(color, float3(0.94f,0.72f,0.15f), max(0.65f*stroke,0.28f*fill));
        color = mix(color, float3(0.025f), 0.8f*(1.0f-smoothstep(1.6f,2.6f,rim)));
        color = mix(color, float3(1.0f), 1.0f-smoothstep(0.45f,1.2f,rim));
    }
    return float4(color,1);
}
