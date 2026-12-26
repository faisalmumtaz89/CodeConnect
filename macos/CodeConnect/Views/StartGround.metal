#include <SwiftUI/SwiftUI_Metal.h>
#include <metal_stdlib>
using namespace metal;

// The start screen's backgrounds, one function each (`start_<style>`), drawn by `NumericGround` in one ink: a grey of
// the theme or a tint. Every one is a pure function of the point, the clock and the pointer's traces, and stays calm
// around what stands on the ground (`box`). Lengths are points; `px` is one screen pixel in points.

namespace {

    /// What every background is drawn from.
    struct Ground {
        float2 p, size;
        float4 box;
        float t, tight, px;
        /// Distance to the box: negative inside.
        float away;
        /// 0 at the box, 1 clear of it.
        float calm;
        /// The pointer's lens and the clicks' rings here, 0 to 1.
        float touch;
    };

    float hash(float2 p) {
        float3 q = fract(float3(p.xyx) * 0.1031);
        q += dot(q, q.yzx + 33.33);
        return fract((q.x + q.y) * q.z);
    }

    float hash(float3 p) {
        p = fract(p * 0.1031);
        p += dot(p, p.zyx + 31.32);
        return fract((p.x + p.y) * p.z);
    }

    /// Smooth noise, 0 to 1.
    float noise(float3 p) {
        float3 i = floor(p), f = fract(p);
        f = f * f * f * (f * (f * 6 - 15) + 10);
        float a = mix(mix(hash(i), hash(i + float3(1, 0, 0)), f.x), mix(hash(i + float3(0, 1, 0)), hash(i + float3(1, 1, 0)), f.x), f.y);
        float b = mix(
            mix(hash(i + float3(0, 0, 1)), hash(i + float3(1, 0, 1)), f.x),
            mix(hash(i + float3(0, 1, 1)), hash(i + float3(1, 1, 1)), f.x), f.y);
        return mix(a, b, f.z);
    }

    float3 lean(float3 p) {
        p = fract(p * float3(0.1031, 0.1030, 0.0973));
        p += dot(p, p.yxz + 33.33);
        return fract((p.xxy + p.yxx) * p.zyx) * 2 - 1;
    }

    /// Rounder noise for shapes the eye follows, about -0.7 to 0.7, with its slope: (value, d/dx, d/dy, d/dz).
    float4 hills(float3 p) {
        float3 i = floor(p), f = fract(p);
        float3 u = f * f * f * (f * (f * 6 - 15) + 10), du = 30 * f * f * (f * (f - 2) + 1);
        float3 g[8];
        float v[8];
        for (int n = 0; n < 8; n++) {
            float3 o = float3(n & 1, (n >> 1) & 1, (n >> 2) & 1);
            g[n] = lean(i + o);
            v[n] = dot(g[n], f - o);
        }
        float3 ga = mix(mix(g[0], g[1], u.x), mix(g[2], g[3], u.x), u.y), gb = mix(mix(g[4], g[5], u.x), mix(g[6], g[7], u.x), u.y);
        float a = mix(mix(v[0], v[1], u.x), mix(v[2], v[3], u.x), u.y), b = mix(mix(v[4], v[5], u.x), mix(v[6], v[7], u.x), u.y);
        float dx = mix(mix(v[1] - v[0], v[3] - v[2], u.y), mix(v[5] - v[4], v[7] - v[6], u.y), u.z);
        float dy = mix(mix(v[2] - v[0], v[3] - v[1], u.x), mix(v[6] - v[4], v[7] - v[5], u.x), u.z);
        return float4(mix(a, b, u.z), mix(ga, gb, u.z) + du * float3(dx, dy, b - a));
    }

    float outside(float2 p, float4 box, float radius) {
        float2 q = abs(p - box.xy - box.zw * 0.5) - box.zw * 0.5 + radius;
        return length(max(q, 0)) + min(max(q.x, q.y), 0.0) - radius;
    }

    Ground ground(float2 position, float2 size, float4 box, float t, float3 hover, float scale, float tight, float px,
                  device const float *rings, int count) {
        Ground g;
        g.p = position / scale;
        g.size = size / scale;
        g.box = box / scale;
        g.t = t;
        g.tight = tight;
        g.px = px / scale;
        g.away = outside(g.p, g.box, 16 * tight);
        g.calm = smoothstep(20 * tight, 170 * tight, g.away);
        float lens = hover.z > 0 ? exp(-pow(distance(g.p, hover.xy) / 150, 2)) * 0.5 : 0;
        for (int i = 0; i + 2 < count; i += 3) {
            float age = rings[i + 2];
            if (age < 0 || age > 2.2) continue;
            float gap = (distance(g.p, float2(rings[i], rings[i + 1])) - age * 340) / 40;
            lens += exp(-gap * gap) * pow(1 - age / 2.2, 2) * 0.9;
        }
        g.touch = min(lens, 1.0) * g.calm;
        return g;
    }

    /// The same ground at another point: where a cell's middle is.
    Ground at(Ground g, float2 p) {
        g.p = p;
        g.away = outside(p, g.box, 16 * g.tight);
        g.calm = smoothstep(20 * g.tight, 170 * g.tight, g.away);
        return g;
    }

    /// The last `width` points before the ground's rounded edge, where marks and lines thin out.
    float rim(Ground g, float width) { return smoothstep(0, width * g.tight, -outside(g.p, float4(0, 0, g.size), 14 * g.tight)); }

    /// A long swell crossing the ground from its lower left, bent by slow noise. 0 to 1.
    float swell(float2 p, float t, float length) {
        float bend = noise(float3(p / 330, t * 0.035)) * 5.2;
        return 0.5 + 0.5 * sin(dot(p, float2(0.80, -0.60)) / length * 6.2832 - t * 0.42 + bend);
    }

    /// The height of the cloth's folds, bent by `bend`.
    float cloth(float2 p, float t, float bend) {
        float2 q = p / 460;
        float fold = hills(float3(q * float2(0.55, 1.0) + bend * 1.5, t * 0.055)).x;
        return sin((q.x * 0.55 + q.y) * 5.2 + fold * 6.5 + bend * 4.0) * 46;
    }

    /// How high row `k`'s ridge stands at `x`, 0 to about 1, and its slope there.
    float2 ridge(float x, float k, float t) {
        float4 n = hills(float3(x / 64 + k * 0.11, k * 0.27, t * 0.15));
        float peaks = saturate(n.x * 0.95 + 0.42);
        float swell = 0.62 + 0.38 * sin(x / 71 - t * 0.31 + k * 0.23) * sin(x / 127 + t * 0.17 - k * 0.19);
        return float2(peaks, 2 * 0.95 * n.y / 64) * peaks * swell;
    }

    /// The ink at this strength, with half a step of noise so a soft slope never shows bands.
    half4 inked(half4 ink, float alpha, float strength, float2 position) {
        float a = saturate(alpha * strength);
        a = saturate(a + (hash(position * 1.7) - 0.5) / 160 * step(0.0005, a));
        return half4(ink.rgb * half(a), half(a));
    }
}

#define GROUND                                                                                                         \
    float2 position, half4 color, float2 size, float4 box, float t, float3 hover, float scale, float tight, float px,  \
        half4 ink, float strength, device const float *rings, int count
#define HERE ground(position, size, box, t, hover, scale, tight, px, rings, count)

// MARK: - Digits, Dots, Lines, Glow

/// Figures on a grid that a slow swell lights: each turns to its next figure as the swell reaches it, never at random.
[[stitchable]] half4 start_digits(GROUND, texture2d<half> glyphs) {
    Ground g = HERE;
    float2 cell = float2(8, 12), c = floor(g.p / cell);
    Ground m = at(g, (c + 0.5) * cell);
    float h = hash(c + 7.0);
    float bend = noise(float3(m.p / 330, t * 0.035)) * 5.2;
    float phase = dot(m.p, float2(0.80, -0.60)) / 620 * 6.2832 - t * 0.42 + bend;
    float light = pow(0.5 + 0.5 * sin(phase), 3.2);
    float d = (0.05 + 0.27 * light) * m.calm * m.calm * rim(m, 30) + g.touch * 0.5;
    // Where the swell is faint only some figures stand.
    float shown = smoothstep(h - 0.10, h + 0.10, d * 2.3);
    float turn = floor(0.65 - phase / 6.2832 - h * 0.4 + g.touch * 6);
    float glyph = floor(hash(c + turn * 13.7) * 10);
    constexpr sampler s(filter::linear, address::clamp_to_zero);
    float2 local = g.p / cell - c;
    half ink1 = glyphs.sample(s, float2((glyph + local.x) / 10, local.y)).a;
    return inked(ink, float(ink1) * d * shown, strength, position);
}

/// A halftone: the dots keep their places and one grey, and a swell passes through their sizes.
[[stitchable]] half4 start_dots(GROUND) {
    Ground g = HERE;
    float cell = 10;
    float2 c = floor(g.p / cell);
    Ground m = at(g, (c + 0.5) * cell);
    float v = swell(m.p, t, 540) * (0.55 + 0.45 * swell(m.p.yx + 300, t * 0.7, 760));
    v = saturate(v * m.calm * rim(m, 30) + g.touch * 0.7);
    float r = 0.35 + 2.75 * v;
    float d = smoothstep(r + g.px * 0.7, r - g.px * 0.7, distance(g.p, m.p));
    return inked(ink, d * (0.08 + 0.34 * v) * smoothstep(0.0, 0.06, m.calm * rim(m, 30)), strength, position);
}

/// Strokes that lie along a current, which parts around the box, with light running downstream.
[[stitchable]] half4 start_lines(GROUND) {
    Ground g = HERE;
    float cell = 15;
    float2 c = floor(g.p / cell);
    Ground m = at(g, (c + 0.5) * cell);
    // Flow past an ellipse the box's shape: the box squeezed to a circle, and the flow past a circle there, seen from a
    // little way off it, so the current never comes to a stop.
    float2 half_ = g.box.zw * float2(0.62, 1.05), z = (m.p - g.box.xy - g.box.zw * 0.5) / half_;
    float r2 = max(dot(z, z), 1.6);
    float2 flow = float2(1 - (z.x * z.x - z.y * z.y) / (r2 * r2), -2 * z.x * z.y / (r2 * r2));
    float stream = z.y * (1 - 1 / r2);
    float sway = (noise(float3(m.p / 260, t * 0.05)) - 0.5) * 1.5;
    float2 dir = normalize(flow * half_ / half_.x);
    dir = float2(dir.x * cos(sway) - dir.y * sin(sway), dir.x * sin(sway) + dir.y * cos(sway));
    float run = m.p.x / 420 * 6.2832 - t * 0.55 + noise(float3(stream * 2.3, m.p.x / 900, t * 0.03)) * 9;
    float v = pow(0.5 + 0.5 * sin(run), 2.2);
    v = (0.16 + 0.84 * v) * smoothstep(8 * g.tight, 110 * g.tight, m.away) * rim(m, 30);
    v = saturate(v + g.touch * 0.7);
    float2 q = g.p - m.p;
    float along = dot(q, dir), across = dot(q, float2(-dir.y, dir.x)), reach = 2.6 + 3.4 * v;
    float d = length(float2(max(abs(along) - reach, 0.0), across));
    return inked(ink, smoothstep(0.62 + g.px * 0.6, 0.62 - g.px * 0.6, d) * (0.05 + 0.45 * v) * step(0.01, v), strength, position);
}

/// Three soft lights that wander behind the box, always spread around it.
[[stitchable]] half4 start_glow(GROUND) {
    Ground g = HERE;
    float2 u = g.p / g.size;
    float wide = g.size.x / g.size.y, a = 0;
    float2 q = float2(u.x * wide, u.y);
    for (int i = 0; i < 3; i++) {
        float k = float(i);
        float2 c = float2((0.5 + 0.44 * sin(t * 0.13 + k * 2.0944)) * wide, 0.5 + 0.48 * cos(t * 0.17 + k * 2.0944));
        float d = distance(q, c) / (0.62 - 0.08 * k);
        a += exp(-d * d * 2.4) * (0.19 - 0.025 * k);
    }
    a *= 0.55 + 0.45 * g.calm;
    return inked(ink, a + g.touch * 0.10, strength, position);
}

// MARK: - The rest

/// The lines of a map: equal heights of a slow landscape, each lit in turn from the lowest up.
[[stitchable]] half4 start_contours(GROUND) {
    Ground g = HERE;
    float4 a = hills(float3(g.p / 390, t * 0.024)), b = hills(float3(g.p / 170 + 31, t * 0.034));
    float h = (a.x + b.x * 0.26) * 13 + 20 + g.touch * 0.8;
    float2 slope = (a.yz / 390 + b.yz * 0.26 / 170) * 13;
    float level = round(h), off = abs(h - level) / max(length(slope), 1e-4);
    bool main = fmod(level, 4) == 0;
    float w = main ? 0.7 : 0.5;
    float line = smoothstep(w + g.px * 0.6, w - g.px * 0.6, off);
    float lit = pow(0.5 + 0.5 * sin(level * 0.7 - t * 0.6), 4);
    return inked(ink, line * ((main ? 0.17 : 0.10) + 0.22 * lit) * g.calm * rim(g, 16), strength, position);
}

/// Folds of cloth under one low light: a light ink draws what is lit, a dark ink what is in shadow.
[[stitchable]] half4 start_silk(GROUND) {
    Ground g = HERE;
    float e = 2;
    float4 warp = hills(float3(g.p / 720 + 4, t * 0.040));
    float h = cloth(g.p, t, warp.x), hx = cloth(g.p + float2(e, 0), t, warp.x + warp.y * e / 720),
          hy = cloth(g.p + float2(0, e), t, warp.x + warp.z * e / 720);
    float3 n = normalize(float3(-(hx - h) / e, -(hy - h) / e, 1.0));
    float3 l = normalize(float3(-0.55, -0.75, 0.62));
    float soft = saturate(dot(n, l)), shine = pow(saturate(dot(n, normalize(l + float3(0, 0, 1)))), 26);
    bool shadow = dot(ink.rgb, half3(0.3, 0.59, 0.11)) < 0.5;
    float a = shadow ? 0.20 * pow(1 - soft, 1.6) : 0.01 + 0.12 * soft * soft + 0.13 * shine;
    float calm = smoothstep(0, 340 * g.tight, g.away);
    return inked(ink, a * (0.18 + 0.82 * calm) + g.touch * 0.08, strength, position);
}

/// Rows of ridges, the near ones hiding the far, whose peaks travel.
[[stitchable]] half4 start_ridges(GROUND) {
    Ground g = HERE;
    if (g.calm <= 0) return 0;
    float gap = 19, high = 78;
    float a = 0;
    int first = int(ceil((g.p.y + high) / gap)), last = int(floor((g.p.y - 2) / gap));
    for (int i = first; i >= last; i--) {
        float k = float(i), y0 = k * gap;
        float2 stands = high * ridge(g.p.x, k, t);
        float y = y0 - stands.x, dy = -stands.y;
        float off = (g.p.y - y) / sqrt(1 + dy * dy);
        float line = smoothstep(0.62 + g.px * 0.6, 0.62 - g.px * 0.6, abs(off));
        a = max(a, line * (0.13 + 0.34 * saturate((y0 - y) / 42)));
        if (off > 0) break;
    }
    return inked(ink, a * g.calm * rim(g, 16) * (1 + g.touch), strength, position);
}

/// Soft lights behind ribbed glass: every rib bends a wide piece of the light into its own width.
[[stitchable]] half4 start_glass(GROUND) {
    Ground g = HERE;
    float rib = g.size.x / round(g.size.x / 46), c = floor(g.p.x / rib), u = (g.p.x / rib - c) * 2 - 1;
    float2 q = float2((c + 0.5) * rib + (u * 0.35 + u * u * u * 0.65) * rib * 2.6, g.p.y);
    float bend = hills(float3(q / 520, t * 0.05)).x;
    float wave = 0.5 + 0.5 * sin((q.x * 0.72 + q.y) / 118 + bend * 7.0 - t * 0.30);
    float light = pow(wave, 2.2) * smoothstep(-0.75, 0.35, hills(float3(q / 700 + 5.0, t * 0.04)).x);
    float a = light * (0.25 - 0.09 * u * u) + 0.04 * smoothstep(0.90, 1.0, abs(u)) * (0.3 + light);
    if (dot(ink.rgb, half3(0.3, 0.59, 0.11)) < 0.5) a *= 0.7;
    float calm = smoothstep(0, 280 * g.tight, g.away);
    return inked(ink, a * (0.08 + 0.92 * calm) + g.touch * 0.08, strength, position);
}

/// Combed fibres that bend together, bright where they lie across the light, with stretches that rest.
[[stitchable]] half4 start_strands(GROUND) {
    Ground g = HERE;
    float4 a = hills(float3(g.p / float2(620, 380), t * 0.035)), b = hills(float3(g.p / float2(300, 210) + 12, t * 0.05));
    float across = g.p.y + g.p.x * 0.30 + a.x * 225 + b.x * 34, along = g.p.x / 520;
    float2 slope = float2(0.30 + a.y * 225 / 620 + b.y * 34 / 300, 1 + a.z * 225 / 380 + b.z * 34 / 210);
    // A layer of fibres finer than the screen can show gives way to its middle grey.
    float grain = g.px * length(slope);
    float fibre = mix(0.5, noise(float3(across / 2.6, along, 3.0)), smoothstep(2.4, 1.0, grain)) * 0.5
        + mix(0.5, noise(float3(across / 7.0, along * 0.8, 9.0)), smoothstep(6.0, 2.8, grain)) * 0.5;
    float sheen = pow(0.5 + 0.5 * cos((atan2(slope.x, slope.y) - 0.12 - 0.30 * sin(t * 0.09)) * 3.6), 5.0);
    float rest = smoothstep(-0.28, 0.34, hills(float3(g.p / float2(900, 520) + 31, t * 0.03)).x);
    float lit = (0.04 + 0.38 * sheen * (0.25 + 0.75 * rest)) * smoothstep(0.20, 0.95, fibre);
    float calm = smoothstep(0, 300 * g.tight, g.away);
    return inked(ink, lit * (0.06 + 0.94 * calm) * (1 + g.touch), strength, position);
}
