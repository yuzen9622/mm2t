// Mobile WaveField with its onboarding sky, rise and idle brightness settings.
float hash(vec2 p) {
  p = fract(p * vec2(123.34, 456.21));
  p += dot(p, p + 45.32);
  return fract(p.x * p.y);
}

float noise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
}

float fbm(vec2 p) {
  float v = 0.5 * noise(p);
  p = p * 2.03 + vec2(17.1, 9.2);
  v += 0.3 * noise(p);
  p = p * 2.03 + vec2(17.1, 9.2);
  return v + 0.2 * noise(p);
}

vec3 palette(float k, float darkMode) {
  vec3 gold = vec3(1.00, 0.64, 0.24);
  vec3 orange = vec3(0.96, 0.45, 0.07);
  vec3 coral = vec3(0.98, 0.34, 0.32);
  vec3 rose = vec3(0.90, 0.27, 0.52);
  vec3 plum = vec3(0.56, 0.24, 0.66);
  vec3 c = mix(gold, orange, smoothstep(0.05, 0.3, k));
  c = mix(c, coral, smoothstep(0.42, 0.62, k));
  c = mix(c, rose, smoothstep(0.6, 0.8, k));
  return mix(c, plum, smoothstep(0.8, 1.0, k) * (0.3 + 0.7 * darkMode));
}

// Shape the recording light into swells before sampling it with the same halftone material.
float recordingLight(vec2 c, vec2 extent, float clock, vec2 wander, vec2 sound) {
  const float corner = 54.0;
  vec2 q = abs(c - extent * 0.5) - (extent * 0.5 - corner);
  float inward = corner - length(max(q, vec2(0.0))) - min(max(q.x, q.y), 0.0);

  vec2 uv = c / 145.0;
  vec2 warp = vec2(noise(uv * 0.6 + vec2(clock * 0.06, 8.4)),
                   noise(uv * 0.6 + vec2(13.1, -clock * 0.08)));
  float swell = smoothstep(0.24, 0.76, fbm(uv + warp * 1.7 + wander));
  float crest = -6.0 + swell * (37.0 + 34.0 * sound.x);
  float width = 12.0 + 8.0 * swell + 9.0 * sound.x;
  float d = (inward - crest) / width;
  float envelope = 0.56 * exp(-d * d * 1.9) + 0.44 * exp(-d * d * 0.30);
  return clamp(envelope * (0.34 + 0.66 * swell) * (0.83 + 0.37 * sound.y), 0.0, 1.0);
}

float onboardingLight(vec2 c, vec2 extent, float clock, vec2 cursor, float strength, float pitch) {
  vec2 uv = c / extent.x;
  float up = extent.y - c.y;
  float fromTop = c.y / extent.y;

  // Domain-warped clouds that wander sideways and drift upward.
  vec2 flow = vec2(clock * 0.025, clock * 0.06);
  vec2 warp = vec2(noise(uv * 1.7 + flow), noise(uv * 1.7 + vec2(5.2, 1.3) - flow * 0.8));
  float cloud = fbm(uv * 1.9 + 1.5 * warp + vec2(0.0, clock * 0.09));

  // An even strip along the bottom whose top edge wanders a little, never a peak.
  float crest = 0.16 * extent.y * (0.82 + 0.36 * noise(vec2(uv.x * 2.2 + clock * 0.04, clock * 0.02)));
  float strip = 1.0 - smoothstep(0.35, 1.0, up / max(crest, 1.0));
  float band = strip * (0.42 + 0.58 * smoothstep(0.3, 0.72, cloud));

  // Loose clouds over the whole screen, denser toward the bottom.
  float drift = smoothstep(0.47, 0.76, cloud) * (0.55 + 0.45 * fromTop);
  float light = clamp(max(band, drift), 0.0, 1.0);

  float proximity = 1.0 - smoothstep(0.0, pitch * 12.0, distance(c, cursor));
  return mix(light, 1.0, strength * proximity);
}

vec4 waveField(vec2 p, vec2 extent, float clock, float darkMode, vec2 cursor, float strength,
               float border, vec2 wander, vec2 sound) {
  vec2 inset = min(p, extent - p);
  if (border > 0.5 && min(inset.x, inset.y) > 144.0) return vec4(0.0);
  const float pitch = 9.0;
  float row = floor(p.y / pitch);
  float shift = mod(row, 2.0) * 0.5 * pitch;
  float col = floor((p.x - shift) / pitch);
  vec2 c = vec2((col + 0.5) * pitch + shift, (row + 0.5) * pitch);
  vec2 q = abs(p - c);
  float star = pow(q.x, 0.72) + pow(q.y, 0.72);
  if (star > pow(pitch * 0.35, 0.72) + 0.12) return vec4(0.0);

  float light;
  if (border > 0.5) {
    light = recordingLight(c, extent, clock, wander, sound);
  } else {
    light = onboardingLight(c, extent, clock, cursor, strength, pitch);
  }
  vec2 uv = c / extent.x;
  float fromTop = c.y / extent.y;

  float radius = pitch * 0.5 * (0.04 + 0.66 * sqrt(light));
  float edge = pow(radius, 0.72);
  float coverage = (1.0 - smoothstep(edge - 0.12, edge + 0.12, star)) * smoothstep(0.015, 0.09, light);

  float hue = noise(uv * 0.9 + vec2(40.0 + clock * 0.018, 7.0 - clock * 0.012));
  vec3 tint = palette(clamp((hue - 0.3) * 1.8 + 0.3 * (1.0 - fromTop) + 0.1, 0.0, 1.0), darkMode);
  float alpha = clamp(coverage * (0.6 + 0.4 * light) * (0.78 + 0.22 * darkMode) * 0.925, 0.0, 1.0);
  return vec4(tint * alpha, alpha);
}

void main() {
  vec2 p = vec2(v_tex_coord.x, 1.0 - v_tex_coord.y) * size;
  gl_FragColor = waveField(p, size, time, dark, pointer, highlight, perimeter, driftOffset, audio);
}
