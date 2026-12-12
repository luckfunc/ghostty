#include "common.glsl"

layout(location = 0) in vec4 rect;
layout(location = 1) in vec4 params;
layout(location = 2) in uvec4 color;

out vec2 local_pos;
flat out vec2 half_size;
flat out vec4 cursor_params;
flat out vec4 cursor_color;

void main() {
    int vid = gl_VertexID;
    vec2 corner;
    corner.x = float(vid == 1 || vid == 3);
    corner.y = float(vid == 2 || vid == 3);

    vec2 size = max(rect.zw, vec2(0.0));
    float aa_pad = 1.5;
    vec2 pos = rect.xy - aa_pad + (size + 2.0 * aa_pad) * corner;
    vec2 center = rect.xy + size * 0.5;

    gl_Position = projection_matrix * vec4(pos.xy, 0.0, 1.0);
    local_pos = pos - center;
    half_size = size * 0.5;
    cursor_params = params;

    bool linear = (bools & USE_LINEAR_BLENDING) != 0u;
    cursor_color = load_color(color, linear);
}
