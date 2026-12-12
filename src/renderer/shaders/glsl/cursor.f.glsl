#include "common.glsl"

in vec2 local_pos;
flat in vec2 half_size;
flat in vec4 cursor_params;
flat in vec4 cursor_color;

layout(location = 0) out vec4 out_FragColor;

float sdf_rounded_box(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

void main() {
    vec2 hs = half_size;
    if (hs.x <= 0.0 || hs.y <= 0.0) {
        out_FragColor = vec4(0.0);
        return;
    }

    float radius = clamp(cursor_params.x, 0.0, min(hs.x, hs.y));
    float outer = sdf_rounded_box(local_pos, hs, radius);
    float dist = outer;

    if (cursor_params.z > 2.5) {
        float border = max(1.0, cursor_params.y);
        vec2 inner_hs = max(hs - border, vec2(0.0));
        float inner_r = max(0.0, radius - border);
        float inner = sdf_rounded_box(local_pos, inner_hs, inner_r);
        dist = max(outer, -inner);
    }

    float coverage = 1.0 - smoothstep(-0.5, 0.5, dist);
    out_FragColor = cursor_color * coverage;
}
