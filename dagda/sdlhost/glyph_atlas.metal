#include <metal_stdlib>
using namespace metal;

struct Glyph { packed_int4 dst, src; uchar4 tint; };
struct Vertex { float4 position [[position]]; float2 uv; uint4 tint [[flat]]; };

vertex Vertex glyph_vertex(uint vertex_id [[vertex_id]], uint instance [[instance_id]],
                           constant Glyph *glyphs [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    Glyph g = glyphs[instance];
    float2 corner(vertex_id & 1, vertex_id >> 1);
    float2 xy = float2(g.dst.xy) + corner * float2(g.dst.zw);
    return {float4(2*xy.x/size.x-1, 1-2*xy.y/size.y, 0, 1),
            float2(g.src.xy) + corner * float2(g.src.zw), uint4(g.tint)};
}

fragment float4 glyph_fragment(Vertex v [[stage_in]], texture2d<uint> mask [[texture(0)]],
                               float4 backdrop [[color(0)]]) {
    uint4 dst = uint4(round(backdrop * 255));
    uint a = mask.read(uint2(v.uv)).r * v.tint.a / 255;
    uint3 rgb = all(v.tint == 255) && a < 255
              ? dst.rgb + ((255-dst.rgb)*a >> 8)
              : v.tint.rgb*a/255 + dst.rgb*(255-a)/255;
    // The software white RLE blit makes a covered pixel opaque.
    uint alpha = all(v.tint == 255) && a > 0 ? 255 : a+dst.a*(255-a)/255;
    return float4(uint4(rgb, alpha)) / 255.0;
}
