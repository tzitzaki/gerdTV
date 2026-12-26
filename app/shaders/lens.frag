#version 460 core
// The lens of a glass pane on iPhone and iPad (lib/glass_lens.dart): the picture behind is lightly frosted, and near
// the pane's edge it bends towards the middle, as through the rounded rim of thick glass. All lengths in physical
// pixels of the whole screen, which is the texture Flutter hands a BackdropFilter.
// Debugging: a rim that sits beside the pane means u_pane is not where the pane is drawn.

#include <flutter/runtime_effect.glsl>

precision highp float;

uniform vec2 u_size;     // the texture's size, set by the engine
uniform vec4 u_pane;     // left, top, width, height
uniform float u_radius;  // the pane's corners
uniform float u_rim;     // how wide the bent rim is
uniform float u_frost;   // how far the frosting reaches

uniform sampler2D u_behind;

out vec4 frag_color;

// Distance to the edge of a rounded box around 0, negative inside.
float edge(vec2 p, vec2 half_size, float r) {
  vec2 q = abs(p) - half_size + r;
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec4 behind(vec2 at) {
  vec2 uv = clamp(at / u_size, 0.0, 1.0);
#ifdef IMPELLER_TARGET_OPENGLES
  uv.y = 1.0 - uv.y;
#endif
  return texture(u_behind, uv);
}

void main() {
  vec2 at = FlutterFragCoord().xy;
  vec2 half_size = u_pane.zw * 0.5;
  vec2 p = at - u_pane.xy - half_size;
  float d = edge(p, half_size, u_radius);

  // 0 in the flat middle, 1 at the very edge; a circle's profile, so the bend starts softly and ends steep.
  float t = clamp(1.0 + d / max(u_rim, 1.0), 0.0, 1.0);
  float bend = 1.0 - sqrt(1.0 - t * t);
  // Outwards: the way the distance grows.
  vec2 e = vec2(1.0, 0.0);
  vec2 n = vec2(edge(p + e.xy, half_size, u_radius) - edge(p - e.xy, half_size, u_radius),
                edge(p + e.yx, half_size, u_radius) - edge(p - e.yx, half_size, u_radius));
  n = n / max(length(n), 0.001);
  // Always towards the middle, so the pane shows nothing from beyond its own edge.
  vec2 seen = at - n * bend * u_rim * 1.6;

  // The frosting: samples on a sunflower's spiral, evenly spread over a disc; the rim stays clearer.
  float reach = u_frost * (1.0 - 0.7 * t);
  vec4 sum = behind(seen);
  float weights = 1.0;
  for (int i = 1; i <= 32; i++) {
    float k = float(i);
    float far = sqrt(k / 32.0);
    float w = exp(-2.0 * far * far);
    float turn = k * 2.39996323;
    sum += behind(seen + vec2(cos(turn), sin(turn)) * far * reach) * w;
    weights += w;
  }
  frag_color = sum / weights;
}
