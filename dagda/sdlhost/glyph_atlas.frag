#version 120
uniform sampler2D mask;
uniform sampler2D backdrop;
uniform vec4 region;
void main() {
    vec4 tint = floor(gl_Color * 255.0 + 0.5);
    float coverage = floor(texture2D(mask, gl_TexCoord[0].xy).a * 255.0 + 0.5);
    vec4 dst = floor(texture2D(backdrop, (gl_FragCoord.xy-region.xy)/region.zw) * 255.0 + 0.5);
    float a = floor(coverage*tint.a/255.0 + 0.0001);
    vec3 rgb = all(equal(tint, vec4(255.0))) && a < 255.0
             ? dst.rgb + floor((255.0-dst.rgb)*a/256.0)
             : floor(tint.rgb*a/255.0 + 0.0001) + floor(dst.rgb*(255.0-a)/255.0 + 0.0001);
    float alpha = all(equal(tint, vec4(255.0))) && a > 0.0
                ? 255.0 : a+floor(dst.a*(255.0-a)/255.0 + 0.0001);
    gl_FragColor = vec4(rgb, alpha)/255.0;
}
