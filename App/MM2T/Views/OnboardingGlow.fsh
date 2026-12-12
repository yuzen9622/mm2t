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

// A broad, bottom-anchored crest. Sample progressively older motion out to the wings.
float recordingLight(vec2 c, vec2 extent, float clock, vec4 sound) {
  float x = 2.0 * c.x / extent.x - 1.0;
  float center = 0.065 * sin(clock * 0.78) + 0.035 * sin(clock * 1.27);
  float r = abs(x - center);
  float level = mix(sound.x, sound.y, smoothstep(0.0, 0.36, r));
  level = mix(level, sound.z, smoothstep(0.36, 0.78, r));
  float swell = exp(-r * r * 5.2);
  float ripple = sin(x * 10.0 - clock * 1.8) + 0.5 * sin(x * 18.0 + clock * 2.3);
  float height = 4.0 + swell * (15.0 + 57.0 * level + 2.8 * ripple);
  float up = extent.y - c.y;
  float d = (up - 0.32 * height) / height;
  float envelope = exp(-2.6 * d * d);
  float taper = 1.0 - smoothstep(0.48, 0.95, abs(x));
  return clamp(envelope * taper * (0.42 + 0.48 * swell + 0.4 * sound.w), 0.0, 1.0);
}

float onboardingLight(vec2 c, vec2 extent, float clock, vec2 cursor, float strength, float pitch) {
  vec2 uv = c / extent.x;
  float up = extent.y - c.y;
  float fromTop = c.y / extent.y;

  // Domain-warped clouds that wander sideways and drift upward.
  vec2 flow = vec2(clock * 0.025, clock * 0.06);
  vec2 warp = vec2(noise(uv * 1.7 + flow), noise(uv * 1.7 + vec2(5.2, 1.3) - flow * 0.8));
  float cloud = fbm(uv * 1.9 + 1.5 * warp + vec2(0.0, clock * 0.09));

  // Loose clouds over the whole screen. Near the bottom they gather a little more easily, but the
  // bottom is lit only where a cloud drifts: no part of it is always on.
  float floorBias = 1.0 - smoothstep(0.0, 0.3 * extent.y, up);
  float drift = smoothstep(0.47 - 0.1 * floorBias, 0.76, cloud) * (0.55 + 0.45 * fromTop);
  float light = clamp(drift, 0.0, 1.0);

  float proximity = 1.0 - smoothstep(0.0, pitch * 12.0, distance(c, cursor));
  return mix(light, 1.0, strength * proximity);
}

vec4 waveField(vec2 p, vec2 extent, float clock, float darkMode, vec2 cursor, float strength,
               float border, vec4 sound) {
  if (border > 0.5 && extent.y - p.y > 144.0) return vec4(0.0);
  const float pitch = 9.0;
  float row = floor(p.y / pitch);
  float shift = mod(row, 2.0) * 0.5 * pitch;
  float col = floor((p.x - shift) / pitch);
  vec2 c = vec2((col + 0.5) * pitch + shift, (row + 0.5) * pitch);
  vec2 q = abs(p - c);
  if (border > 0.5 && strength > 0.001) {
    // Keep alternate rows anchored. Offset whole columns of the other rows so
    // the pointer lifts individual stars without bending their silhouettes.
    float movingX = floor(p.x / pitch + 0.5) * pitch;
    float dx = (movingX - cursor.x) / 76.0;
    float lift = clamp(extent.y - cursor.y, 0.0, extent.y * 0.68);
    float scatter = 0.35 + 0.65 * hash(vec2(movingX, 3.1));
    float offset = strength * lift * exp(-dx * dx) * scatter;
    float pair = pitch * 2.0;
    vec2 fixedCell = vec2((floor(p.x / pitch) + 0.5) * pitch,
                          floor((p.y + 0.5 * pitch) / pair) * pair + 0.5 * pitch);
    vec2 movingCell = vec2(movingX, floor((p.y + offset - 0.5 * pitch) / pair) * pair + 1.5 * pitch);
    vec2 movingDistance = abs(p + vec2(0.0, offset) - movingCell);
    vec2 fixedDistance = abs(p - fixedCell);
    if (movingCell.y < extent.y && dot(movingDistance, movingDistance) < dot(fixedDistance, fixedDistance)) {
      c = movingCell;
      q = movingDistance;
    } else {
      c = fixedCell;
      q = fixedDistance;
    }
  }
  float star = pow(q.x, 0.72) + pow(q.y, 0.72);
  if (star > pow(pitch * 0.35, 0.72) + 0.12) return vec4(0.0);

  float light;
  if (border > 0.5) {
    light = recordingLight(c, extent, clock, sound);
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
  // Fit the same recording swells and halftone into the shorter control bar.
  float scale = perimeter > 0.5 ? max(1.0, 96.0 / max(size.y, 1.0)) : 1.0;
  gl_FragColor = waveField(p * scale, size * scale, time, dark, pointer * scale, highlight, perimeter, audio);
}
