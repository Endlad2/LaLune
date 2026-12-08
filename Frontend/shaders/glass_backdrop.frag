// SPDX-License-Identifier: Apache-2.0
#include <flutter/runtime_effect.glsl>

// Impeller binds the dimensions and snapshot of the clipped surface.
uniform vec2 uSize;
uniform float uStep;
uniform sampler2D uBackdrop;
out vec4 fragColor;

vec4 readBackdrop(vec2 uv) {
  vec2 halfTexel = 0.5 / uSize;
  return texture(uBackdrop, clamp(uv, halfTexel, 1.0 - halfTexel));
}

void main() {
  vec2 uv = FlutterFragCoord().xy / uSize;
#ifdef IMPELLER_TARGET_OPENGLES
  uv.y = 1.0 - uv.y;
#endif
  vec2 stepUv = uStep / uSize;

  // One bounded, nine-sample kernel (1 2 1 / 2 4 2 / 1 2 1).
  vec4 c = 4.0 * readBackdrop(uv);
  c += 2.0 * readBackdrop(uv + vec2(stepUv.x, 0.0));
  c += 2.0 * readBackdrop(uv - vec2(stepUv.x, 0.0));
  c += 2.0 * readBackdrop(uv + vec2(0.0, stepUv.y));
  c += 2.0 * readBackdrop(uv - vec2(0.0, stepUv.y));
  c += readBackdrop(uv + stepUv);
  c += readBackdrop(uv - stepUv);
  c += readBackdrop(uv + vec2(stepUv.x, -stepUv.y));
  c += readBackdrop(uv + vec2(-stepUv.x, stepUv.y));
  fragColor = c / 16.0;
}
