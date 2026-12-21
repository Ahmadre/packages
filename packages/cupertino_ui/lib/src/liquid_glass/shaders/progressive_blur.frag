// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// Originally: Separable Gaussian blur with 97 taps and per-tap exp() calls.
// Modifications (2026):
//   - Reduced taps from 97 to 49 (kHalf = 24), halving texture fetch bandwidth.
//   - Replaced transcendental exp() with incremental IIR Gaussian multiply recurrence.
//   - Taps at most 2 device px apart (never further apart than before), with
//     as many taps as 3σ needs (up to kMaxTaps per side), so large blurs no
//     longer show a grid.
//   - The strong part of a strip can run on a half-resolution copy of the
//     backdrop, and the sharp end in a single pass over both axes.
//   - The backdrop far outside the strip is left as it is.
//
// A gaussian blur whose radius follows a gradient, for
// _RenderProgressiveBlur.paint in progressive_blur.dart:
//
//   - uAxis 0, then 1: the two single-axis passes of a SEPARABLE gaussian,
//     composed with ImageFilter.compose, which costs O(σ) per pass instead of
//     the O(σ²) of a single-pass disk. They blur a whole strip at full
//     resolution, or the strong part of a strip on a half-resolution copy of
//     the backdrop. Lengths are texels of the input, and uTexelsPerPx says how
//     many of them make a device pixel.
//   - uAxis 2: one pass at full resolution that blurs both axes at once, for
//     the sharp end of a strip whose strong part runs at half resolution.
//
// With pair taps (uPairTaps 1, used at half resolution) no tap skips a texel:
// a tap either reads one texel or sits between two and reads both, which
// takes linear filtering. A strip at full resolution keeps taps up to two
// texels apart.
//
// The blur radius follows a gradient (strong at one edge, easing to sharp at the
// other). The bound texture is the whole backdrop (screen), so the gradient is
// normalised over the widget's own rectangle passed from Dart.

#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;          // 0,1    bound-texture size (engine)
uniform float uMaxSigma;     // 2      sigma at the strong edge, texels
uniform float uFalloff;      // 3      gradient gamma
uniform float uDirection;    // 4      strong edge: 0 top,1 bottom,2 left,3 right
uniform float uAxis;         // 5      0 = X (horizontal), 1 = Y (vertical), 2 = both at once
uniform vec2 uRegionOriginPx;// 6,7    region top-left, texels
uniform vec2 uRegionSizePx;  // 8,9    region size, texels
uniform vec2 uContentMaxPx;  // 10,11  texels from here on are not whole content
uniform float uSigmaLoss;    // 12     variance the resampling already adds, texels²
uniform float uTexelsPerPx;  // 13     1, or 0.5 on the half-resolution copy
uniform vec2 uPassEndPx;     // 14,15  size of the pass, texels
uniform float uPairTaps;     // 16     1: a wide blur reads two texels per tap (needs linear filtering)
uniform float uSkipOutside;  // 17     1: leave the backdrop far outside the region as it is
uniform sampler2D uTexture;  //        input (backdrop for pass 1, pass-1 out for pass 2)

out vec4 fragColor;

// Taps cover ±3σ on each side. Without pair taps the input is read one texel
// per tap, so a stride of several texels skips texels, and fine detail such as
// text and 1 px rules shows through as faint repeated copies near the strong
// edge (https://github.com/flutter/flutter/issues/197664). The stride starts
// from 3σ / 24 (24 taps per side) and is capped at kMaxStride texels, with as
// many taps as 3σ then needs, up to kMaxTaps. Small sigmas near the sharp edge
// keep their stride below kMaxStride, so text that comes back into focus there
// isn't sampled any coarser. Only sigmas above kMaxTaps * kMaxStride / 3
// texels (85 px, for example maxSigma 28 on a 3x screen) widen the stride past
// kMaxStride again. With pair taps each tap reads the two texels it sits
// between, so no texel is skipped.
const int kMaxTaps = 128;
const float kMaxStride = 2.0;

// The vertical pass does not read the backdrop but the result of the
// horizontal pass, and Impeller hands that over with this many transparent
// pixels around it (the default `coverage_expansion` of
// `Contents::RenderToSnapshot`). So in the vertical pass the texture is two
// pixels larger than the backdrop, and everything in it sits one pixel further
// right and down than the uniforms say.
const float kPassPadPx = 1.0;

// Most taps to either side of the fragment, per axis, when both axes are
// blurred at once: enough for three sigma of the largest sigma that is drawn
// this way (see _kHalfResolutionSigmaPx in progressive_blur.dart).
const int kMaxPairs = 7;

// How far outside the region, in texels, the blur is still computed. Scaling
// the half-resolution result back up blends the texel next to the edge into
// the last pixels inside it.
const float kOutsideMarginPx = 4.0;

// Where pixel (0, 0) of the pass sits in the texture. The vertical pass has
// the border above in front of it. And when the backdrop layer is clipped, the
// engine starts the half-size copy that far before the pass (it rasterizes the
// copy from the layer's own origin), which shows in the size of the texture.
vec2 passOrigin() {
  vec2 origin = vec2(abs(uAxis - 1.0) < 0.5 ? kPassPadPx : 0.0);
  if (uTexelsPerPx < 1.0) {
    origin += max(uSize - 2.0 * origin - ceil(uPassEndPx), vec2(0.0));
  }
  return origin;
}

// Converts pass-relative pixels to sampling UV.
vec2 pxToUv(vec2 px) {
  return (px + passOrigin()) / uSize;
}

// The gaussian over both axes in one pass, for the small sigmas at the sharp
// end of a strip. Drawn straight into the layer, it needs no pass of its own,
// and a pass costs more than these few taps: the engine runs each one over
// the whole backdrop.
//
// Besides the fragment's own row and column, every tap reads two rows and two
// columns at once. It sits between them where linear filtering weighs them as
// the gaussian does, so the result is the gaussian over every pixel, and a
// pixel outside the limits simply drops out of its tap.
vec4 blurBothAxes(vec2 fragPx, float sigma, vec2 safeMin, vec2 safeMax, vec4 centerTap) {
  float inv2s2 = 1.0 / (2.0 * sigma * sigma);
  float pairs = min(ceil(1.5 * sigma), float(kMaxPairs));
  float g1 = exp(-inv2s2);
  float g2 = g1 * g1;
  vec2 centre = floor(fragPx) + 0.5;
  // pxToUv, with its constant parts taken out of the loops.
  vec2 uvScale = 1.0 / uSize;
  vec2 uvOrigin = passOrigin() * uvScale;
  vec4 acc = vec4(0.0);
  float wsum = 0.0;
  for (int jj = 0; jj <= 2 * kMaxPairs; jj++) {
    float j = float(jj) - pairs;
    if (j > pairs) {
      break;
    }
    // Rows of this tap: the fragment's own, or two further out.
    float side = sign(j);
    float da = 2.0 * abs(j) - 1.0;
    float ya = centre.y + side * da;
    float yb = ya + side;
    float wa = exp(-da * da * inv2s2);
    float wb = exp(-(da + 1.0) * (da + 1.0) * inv2s2);
    if (j == 0.0) {
      ya = centre.y;
      yb = centre.y;
      wa = 1.0;
      wb = 0.0;
    }
    wa *= step(safeMin.y, ya) * step(ya, safeMax.y);
    wb *= step(safeMin.y, yb) * step(yb, safeMax.y);
    float wy = wa + wb;
    if (wy > 0.0) {
      float py = (ya * wa + yb * wb) / wy;
      float w0 = wy * step(safeMin.x, centre.x) * step(centre.x, safeMax.x);
      if (w0 > 0.0) {
        acc += texture(uTexture, uvOrigin + vec2(centre.x, py) * uvScale) * w0;
        wsum += w0;
      }
      // Columns outwards, with the multiply recurrence of the single-axis
      // passes (see below).
      float w = 1.0;
      float g = g1;
      for (int i = 1; i <= kMaxPairs; i++) {
        if (float(i) > pairs) {
          break;
        }
        float d = 2.0 * float(i) - 1.0;
        w *= g;
        g *= g2;
        float ua = w;
        w *= g;
        g *= g2;
        float ub = w;
        float pa = ua * step(safeMin.x, centre.x + d) * step(centre.x + d, safeMax.x);
        float pb = ub * step(safeMin.x, centre.x + d + 1.0) * step(centre.x + d + 1.0, safeMax.x);
        float ma = ua * step(safeMin.x, centre.x - d) * step(centre.x - d, safeMax.x);
        float mb = ub * step(safeMin.x, centre.x - d - 1.0) * step(centre.x - d - 1.0, safeMax.x);
        float wp = pa + pb;
        float wm = ma + mb;
        if (wp > 0.0) {
          float px = centre.x + d + pb / wp;
          acc += texture(uTexture, uvOrigin + vec2(px, py) * uvScale) * (wp * wy);
          wsum += wp * wy;
        }
        if (wm > 0.0) {
          float px = centre.x - d - mb / wm;
          acc += texture(uTexture, uvOrigin + vec2(px, py) * uvScale) * (wm * wy);
          wsum += wm * wy;
        }
      }
    }
  }
  return (wsum > 0.0) ? (acc / wsum) : centerTap;
}

void main() {
  // Backdrop texels, as the uniforms count them, and the backdrop's size.
  float pad = abs(uAxis - 1.0) < 0.5 ? kPassPadPx : 0.0;
  vec2 origin = passOrigin();
  vec2 fragPx = FlutterFragCoord().xy - origin;
  vec2 passSize = uSize - origin - vec2(pad);
  // Fragments in the border repeat the edge, so that scaling the result up
  // does not blend the border in.
  fragPx = clamp(fragPx, vec2(0.5), passSize - vec2(0.5));

  // Gradient sigma from the fragment's position within the region.
  vec2 rn = clamp((fragPx - uRegionOriginPx) / max(uRegionSizePx, vec2(1.0)), 0.0, 1.0);
  float g;
  if (uDirection < 0.5)      g = rn.y;        // strong TOP
  else if (uDirection < 1.5) g = 1.0 - rn.y;  // strong BOTTOM
  else if (uDirection < 2.5) g = rn.x;        // strong LEFT
  else                       g = 1.0 - rn.x;  // strong RIGHT
  float sigma = uMaxSigma * pow(max(1.0 - g, 1e-5), uFalloff);
  // The engine runs every pass over the whole backdrop, and past the strong
  // edge and the lateral ones the clamped gradient above blurs all of it at
  // full strength. Nothing out there is shown. Only the texels next to the
  // region are still blurred, and in the horizontal pass the rows above and
  // below it that the vertical pass reads.
  if (uSkipOutside > 0.5) {
    vec2 beyond = max(uRegionOriginPx - fragPx, fragPx - uRegionOriginPx - uRegionSizePx);
    float readAcross = uAxis < 0.5 ? 3.0 * uMaxSigma + kMaxStride + 2.0 : 0.0;
    if (beyond.x > kOutsideMarginPx || beyond.y > readAcross + kOutsideMarginPx) {
      sigma = 0.0;
    }
  }

  // The centre tap is read before the sigma branch so that both paths share it
  // and main() has a single exit: early returns next to texture samplers can
  // break shader compilation on Windows
  // (https://github.com/flutter/flutter/issues/190809).
  vec4 centerTap = texture(uTexture, clamp(pxToUv(fragPx), 0.0, 1.0));

  if (sigma < 0.5) {
    fragColor = centerTap;
  } else {
    sigma = sqrt(max(sigma * sigma - uSigmaLoss, 0.0625));
    float reach = 3.0 * sigma;
    // Up to 24 texels of reach every texel gets its own tap. Past that the
    // taps move apart, up to kMaxStride texels. With pair taps each of them
    // sits between two texels and reads both, so no texel is skipped.
    bool pairs = reach > 24.0 && uPairTaps > 0.5;
    float stride = pairs ? kMaxStride : clamp(reach / 24.0, 1.0, kMaxStride);
    float taps = min(ceil(reach / stride), float(kMaxTaps));
    stride = max(stride, reach / taps); // texels between taps

    // Taps stay inside the backdrop (clamping would smear the edge pixel), and
    // inside the texels that hold whole content: with an odd size the last
    // texel of the half-resolution copy is half content and half nothing.
    vec2 safeMin = vec2(0.0);
    vec2 safeMax = min(passSize, uContentMaxPx);

    if (uAxis > 1.5) {
      fragColor = blurBothAxes(fragPx, sigma, safeMin, safeMax, centerTap);
    } else {
      // At half resolution, scaling the result up blends the texel next to
      // the edge of the content into the last pixels inside it. A pass does
      // not look across its own axis, so such a texel repeats the nearest line
      // inside instead.
      vec2 linePx = fragPx;
      if (uTexelsPerPx < 1.0) {
        vec2 lineMin = ceil(safeMin - 0.5) + 0.5;
        vec2 lineMax = floor(safeMax + 0.5) - 0.5;
        if (lineMax.x >= lineMin.x && lineMax.y >= lineMin.y) {
          linePx = clamp(fragPx, lineMin, lineMax);
        }
      }

      float minCoord;
      float maxCoord;
      float fragCoord;
      vec2 axisPx;
      if (uAxis < 0.5) {
        minCoord = safeMin.x;
        maxCoord = safeMax.x;
        fragCoord = fragPx.x;
        axisPx = vec2(1.0, 0.0);
      } else {
        minCoord = safeMin.y;
        maxCoord = safeMax.y;
        fragCoord = fragPx.y;
        axisPx = vec2(0.0, 1.0);
      }

      // Phase 3A (perf): Replace per-tap exp(-d²/2σ²) with a multiply recurrence.
      //
      // The IIR Gaussian trick: given w(i) = exp(-(i*stride)² * inv2s2),
      //   g1 = exp(-stride² * inv2s2)   [ratio w(1)/w(0)]
      //   g2 = g1 * g1                  [g2 = exp(-2*stride²*inv2s2)]
      //
      // Recurrence (per iteration):
      //   w ← w * g1
      //   g1 ← g1 * g2
      //
      // Proof: after k steps, g1 = exp(-(2k+1)*stride²*inv2s2), so
      //   w = exp(-1*inv) * exp(-3*inv) * … * exp(-(2k-1)*inv)
      //     = exp(-(1+3+…+(2k-1))*inv) = exp(-k²*stride²*inv2s2) = w(k). ✓
      //
      // Two multiplies per tap vs one exp() per tap. On Mali/Adreno/Apple GPU,
      // exp() costs ~4–8× a multiply — this saves one transcendental call per tap.
      //
      // With pair taps the first tap sits half a texel off the fragment
      // (`first`), so the two sides start from their own ratio; with first = 0
      // both are the g1 above.
      float first = pairs ? 0.5 : 0.0;
      float inv2s2 = 1.0 / (2.0 * sigma * sigma);
      float g0 = exp(-stride * stride * inv2s2);
      float g2 = g0 * g0;
      float skew = exp(-2.0 * first * stride * inv2s2);
      float gp = g0 * skew;
      float gm = g0 / skew;

      // Limits for the taps. A pair tap must not mix in a texel beyond a limit:
      // the limits become whole texels (those whose centre is inside), the read
      // is clamped to half a texel inside them, and the tap loses `fade` of its
      // weight per texel the clamp moved it. A pair tap right on a limit so
      // reads the one texel inside and counts half. A single tap outside the
      // limits is dropped.
      float lo = minCoord;
      float hi = maxCoord;
      float inset = 0.0;
      float fade = 1e4;
      if (pairs) {
        lo = ceil(minCoord - 0.5);
        hi = floor(maxCoord + 0.5);
        inset = 0.5;
        fade = 1.0;
        if (uTexelsPerPx < 1.0) {
          // One texel alone is half of what was a pair of pixel pairs, and a
          // fine pattern can put all of its contrast between the two. A tap on
          // a limit reads the first whole pair inside instead, at half weight.
          inset = 1.0;
          fade = 0.5;
        }
      }
      float tapMin = lo + inset;
      float tapMax = hi - inset;
      if (tapMax < tapMin) {
        taps = 0.0; // nothing inside the limits: keep the centre tap
        fade = 1e4;
        tapMin = -1e4;
        tapMax = -1e4;
      }
      vec2 uvStep = axisPx / uSize;
      vec2 uvBase = pxToUv(linePx * (vec2(1.0) - axisPx));

      float c0 = fragCoord + first;
      float t0 = clamp(c0, tapMin, tapMax);
      vec4 acc;
      float wsum;
      if (pairs) {
        float ic = clamp(1.0 - abs(c0 - t0) * fade, 0.0, 1.0);
        acc = texture(uTexture, uvBase + uvStep * t0) * ic;
        wsum = ic;
        float wp = 1.0; // multiplied by its ratio at the top of every iteration
        float wm = 1.0;
        for (int i = 1; i <= kMaxTaps; i++) {
          if (float(i) > taps) {
            break;
          }
          float d = float(i) * stride; // texels between this tap and the first
          wp *= gp;
          wm *= gm;
          gp *= g2;
          gm *= g2;
          float cp = c0 + d;
          float cm = c0 - d;
          float tp = clamp(cp, tapMin, tapMax);
          float tm = clamp(cm, tapMin, tapMax);
          float ip = wp * clamp(1.0 - abs(cp - tp) * fade, 0.0, 1.0);
          float im = wm * clamp(1.0 - abs(cm - tm) * fade, 0.0, 1.0);
          acc += texture(uTexture, uvBase + uvStep * tp) * ip;
          acc += texture(uTexture, uvBase + uvStep * tm) * im;
          wsum += ip + im;
        }
      } else {
        // One texel per tap, and a tap outside the limits is dropped. The
        // work per tap counts about as much as the read itself, so this loop
        // does without what the pair taps need.
        float ic = step(tapMin, c0) * step(c0, tapMax);
        vec4 centre = centerTap;
        if (uTexelsPerPx < 1.0) {
          centre = texture(uTexture, uvBase + uvStep * c0);
        }
        acc = centre * ic;
        wsum = ic;
        float w = 1.0;
        float g1 = g0;
        for (int i = 1; i <= kMaxTaps; i++) {
          if (float(i) > taps) {
            break;
          }
          float d = float(i) * stride;
          w *= g1;
          g1 *= g2;
          float cp = c0 + d;
          float cm = c0 - d;
          float ip = w * step(tapMin, cp) * step(cp, tapMax);
          float im = w * step(tapMin, cm) * step(cm, tapMax);
          acc += texture(uTexture, uvBase + uvStep * cp) * ip;
          acc += texture(uTexture, uvBase + uvStep * cm) * im;
          wsum += ip + im;
        }
      }

      // No tap inside the limits: the fragment keeps its own colour. At half
      // resolution, scaling up blends such a texel into the pixels just inside
      // the content, so a texel that close takes the nearest colour inside.
      vec4 alone = centerTap;
      if (uTexelsPerPx < 1.0 && abs(c0 - t0) <= 3.0) {
        alone = texture(uTexture, uvBase + uvStep * t0);
      }
      fragColor = (wsum > 0.0) ? (acc / wsum) : alone;
    }
  }
}
