#version 120
uniform sampler2D backdrop;
uniform vec4 region;
void main() {
    vec4 src = floor(gl_Color * 255.0 + 0.5);
    vec4 dst = floor(texture2D(backdrop, (gl_FragCoord.xy - region.xy) / region.zw) * 255.0 + 0.5);
    float a = src.a;
    float inv = 255.0 - a;
    vec3 rgb = floor(src.rgb * a / 255.0 + 0.0001) + floor(dst.rgb * inv / 255.0 + 0.0001);
    float alpha = a + floor(dst.a * inv / 255.0 + 0.0001);
    gl_FragColor = vec4(rgb, alpha) / 255.0;
}
