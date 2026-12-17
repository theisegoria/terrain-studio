// Compiled only by check_surface_brush.sh, alongside the app's shader.
struct BankSample {
    ushort4 a, b, c, d;
    float4 point;
};

kernel void checkBankDepth(const device BankSample *samples [[buffer(0)]],
                           device float *result [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    BankSample s = samples[i];
    result[i] = terrainDepthMM(float4(s.a),float4(s.b),float4(s.c),float4(s.d),
                               s.point.xy,s.point.z > 0,s.point.w);
}
