#include <metal_stdlib>
using namespace metal;

struct Span { packed_int4 dst; uchar4 color; };
struct Vertex { float4 position [[position]]; uint4 color [[flat]]; };

vertex Vertex contour_vertex(uint vertex_id [[vertex_id]], uint instance [[instance_id]],
                             constant Span *spans [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    Span s = spans[instance];
    float2 corner(vertex_id & 1, vertex_id >> 1);
    float2 xy = float2(s.dst.xy) + corner * float2(s.dst.zw);
    return {float4(2*xy.x/size.x - 1, 1 - 2*xy.y/size.y, 0, 1), uint4(s.color)};
}

fragment float4 contour_fragment(Vertex v [[stage_in]], float4 backdrop [[color(0)]]) {
    uint4 dst = uint4(round(backdrop * 255));
    uint a = v.color.a;
    uint inv = 255 - a;
    uint3 rgb = v.color.rgb * a / 255 + dst.rgb * inv / 255;
    uint alpha = a + dst.a * inv / 255;
    return float4(uint4(rgb, alpha)) / 255.0;
}
