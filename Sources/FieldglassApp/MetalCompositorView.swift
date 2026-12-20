import AppKit
import Metal
import MetalKit
import SwiftUI
import FieldglassCore

// MARK: - SwiftUI bridge

struct MetalCompositorView: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> CompositorMTKView {
        let view = CompositorMTKView(model: model)
        model.canvas = view
        return view
    }

    func updateNSView(_ nsView: CompositorMTKView, context: Context) {
        if model.canvas !== nsView { model.canvas = nsView }
        // Reading textureGeneration registers observation: a new bundle (Finder double-click,
        // QuickView promotion) re-reports the viewport so fit() uses this view's real bounds.
        nsView.noteTextureGeneration(model.textureGeneration)
        nsView.needsDisplay = true
    }
}

// MARK: - Runtime MSL (no .metal files: CLT-only toolchain has no `metal` compiler)

enum CompositorShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 position [[position]]; };

    // Single full-screen triangle (per viewport / split-grid tile); the fragment works in drawable pixels.
    vertex VOut fg_vertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        VOut o;
        o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        return o;
    }

    // ---- Mip pyramid (uint16, built on the GPU right after level 0 is uploaded) ----

    kernel void fg_mip_mean(texture2d<uint, access::read> src [[texture(0)]],
                            texture2d<uint, access::write> dst [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
        uint2 b = gid * 2u;
        uint x1 = min(b.x + 1u, src.get_width() - 1u);
        uint y1 = min(b.y + 1u, src.get_height() - 1u);
        uint s = src.read(b).r + src.read(uint2(x1, b.y)).r + src.read(uint2(b.x, y1)).r + src.read(uint2(x1, y1)).r;
        dst.write(uint4((s + 2u) / 4u, 0u, 0u, 0u), gid);
    }

    // Peak preserving: a single bright punctum survives every level.
    kernel void fg_mip_max(texture2d<uint, access::read> src [[texture(0)]],
                           texture2d<uint, access::write> dst [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
        uint2 b = gid * 2u;
        uint x1 = min(b.x + 1u, src.get_width() - 1u);
        uint y1 = min(b.y + 1u, src.get_height() - 1u);
        uint m = max(max(src.read(b).r, src.read(uint2(x1, b.y)).r), max(src.read(uint2(b.x, y1)).r, src.read(uint2(x1, y1)).r));
        dst.write(uint4(m, 0u, 0u, 0u), gid);
    }

    // u[0] = (tileW, tileH, originX, originY)  image top-left in tile-local drawable px (integer-snapped at >= 100%)
    // u[1] = (scale, channelCount, showClip, pixelGrid)   scale = drawable px per image px
    // u[2] = (imageW, imageH, maskOverlayMode, maskOpacity)
    //        maskOverlayMode: 0 off, 1 Cellpose outline + subtle fill over fluorescence, 2 standalone Glasbey label mask
    // u[3] = (tileOriginX, tileOriginY, tileChannelIndex, 0)  tileChannelIndex -1 = composite, 0..5 = that channel only
    struct ChannelUniform {
        float black;
        float white;
        float gamma;
        uint visible;
        float4 tint;
        uint lutMode;      // 0 tint, 1 grayscale, 2 fire, 3 invertedGray, 4 viridis, 5 cyanHot
        uint pad0;
        uint pad1;
        uint pad2;
    };

    // 6-stop ramps, identical stop-for-stop to ChannelLUT.evaluateFire / evaluateViridis / evaluateCyanHot.
    float3 fg_fire(float t) {
        const float3 stops[6] = {
            float3(0.001, 0.000, 0.014),
            float3(0.258, 0.039, 0.406),
            float3(0.578, 0.148, 0.404),
            float3(0.865, 0.317, 0.226),
            float3(0.988, 0.645, 0.040),
            float3(0.988, 0.998, 0.645)
        };
        float scaled = clamp(t, 0.0, 1.0) * 5.0;
        int lo = min(int(scaled), 4);
        float frac = scaled - float(lo);
        return stops[lo] * (1.0 - frac) + stops[lo + 1] * frac;
    }

    float3 fg_viridis(float t) {
        const float3 stops[6] = {
            float3(0.267, 0.005, 0.329),
            float3(0.254, 0.265, 0.530),
            float3(0.164, 0.471, 0.558),
            float3(0.135, 0.659, 0.518),
            float3(0.478, 0.821, 0.318),
            float3(0.993, 0.906, 0.144)
        };
        float scaled = clamp(t, 0.0, 1.0) * 5.0;
        int lo = min(int(scaled), 4);
        float frac = scaled - float(lo);
        return stops[lo] * (1.0 - frac) + stops[lo + 1] * frac;
    }

    float3 fg_cyan_hot(float t) {
        const float3 stops[6] = {
            float3(0.000, 0.000, 0.000),
            float3(0.000, 0.180, 0.320),
            float3(0.000, 0.480, 0.680),
            float3(0.050, 0.800, 0.920),
            float3(0.520, 0.960, 1.000),
            float3(1.000, 1.000, 1.000)
        };
        float scaled = clamp(t, 0.0, 1.0) * 5.0;
        int lo = min(int(scaled), 4);
        float frac = scaled - float(lo);
        return stops[lo] * (1.0 - frac) + stops[lo + 1] * frac;
    }

    float3 fg_hsv2rgb(float3 c) {
        float3 p = abs(fract(c.xxx + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
        return c.z * mix(float3(1.0), clamp(p - 1.0, 0.0, 1.0), c.y);
    }

    // Deterministic, vivid categorical colour per label (golden-angle hue walk: neighbours 1,2,3… differ maximally).
    float3 labelColor(uint id) {
        float h = fract(float(id) * 0.6180339887);
        float s = 0.62 + 0.30 * fract(float(id) * 0.3819660113);
        float v = 0.88 + 0.12 * fract(float(id) * 0.7548776662);
        return fg_hsv2rgb(float3(h, s, v));
    }

    bool fg_isBorder(texture2d<uint, access::read> m, uint2 px, uint id, uint W, uint H) {
        uint l = m.read(uint2(px.x > 0u ? px.x - 1u : px.x, px.y)).r;
        uint r = m.read(uint2(min(px.x + 1u, W - 1u), px.y)).r;
        uint t = m.read(uint2(px.x, px.y > 0u ? px.y - 1u : px.y)).r;
        uint b = m.read(uint2(px.x, min(px.y + 1u, H - 1u))).r;
        return id != l || id != r || id != t || id != b;
    }

    // Raw uint16 value at `img`: exact nearest texel at LOD 0, otherwise a bilinear-weighted 2x2 read
    // on the pre-filtered mip level (filtering happens on raw counts, BEFORE windowing and the LUT).
    float fg_sample(texture2d<uint, access::read> t, float2 img, uint2 px, uint lod) {
        uint levels = t.get_num_mip_levels();
        uint l = min(lod, levels > 0u ? levels - 1u : 0u);
        if (l == 0u) { return float(t.read(px).r); }
        uint lw = t.get_width(l);
        uint lh = t.get_height(l);
        float2 p = img / float(1u << l) - 0.5;
        float2 f0 = floor(p);
        float2 fr = p - f0;
        int2 maxc = int2(int(lw) - 1, int(lh) - 1);
        int2 i0 = clamp(int2(f0), int2(0), maxc);
        int2 i1 = clamp(int2(f0) + 1, int2(0), maxc);
        float a = float(t.read(uint2(i0.x, i0.y), l).r);
        float b = float(t.read(uint2(i1.x, i0.y), l).r);
        float c = float(t.read(uint2(i0.x, i1.y), l).r);
        float d = float(t.read(uint2(i1.x, i1.y), l).r);
        return mix(mix(a, b, fr.x), mix(c, d, fr.x), fr.y);
    }

    // Peak-preserving footprint read for clipping detection: never averages away a clipped/saturated pixel.
    float fg_sample_max(texture2d<uint, access::read> t, float2 img, uint2 px, uint lod) {
        uint levels = t.get_num_mip_levels();
        uint l = min(lod, levels > 0u ? levels - 1u : 0u);
        if (l == 0u) { return float(t.read(px).r); }
        uint lw = t.get_width(l);
        uint lh = t.get_height(l);
        float2 p = img / float(1u << l) - 0.5;
        float2 f0 = floor(p);
        int2 maxc = int2(int(lw) - 1, int(lh) - 1);
        int2 i0 = clamp(int2(f0), int2(0), maxc);
        int2 i1 = clamp(int2(f0) + 1, int2(0), maxc);
        float a = float(t.read(uint2(i0.x, i0.y), l).r);
        float b = float(t.read(uint2(i1.x, i0.y), l).r);
        float c = float(t.read(uint2(i0.x, i1.y), l).r);
        float d = float(t.read(uint2(i1.x, i1.y), l).r);
        return max(max(a, b), max(c, d));
    }

    float3 fg_pixelGrid(float3 color, float2 img, float scale, bool on) {
        if (!on || scale < 8.0) { return color; }
        float2 f = fract(img) * scale;   // device px from the image pixel's top-left edge
        if (f.x < 1.0 || f.y < 1.0) {
            float lum = dot(color, float3(0.2126, 0.7152, 0.0722));
            return mix(color, lum > 0.5 ? float3(0.0) : float3(1.0), 0.13);
        }
        return color;
    }

    // Selected-cell halo: 2-px pure white ring centred on the cell boundary + a gold glow, drawn in device pixels.
    // Signed boundary distance from a 3x3 / 5x5 / 7x7 neighbourhood of exact label reads (LOD 0).
    float3 fg_cellHalo(float3 color, texture2d<uint, access::read> m, float2 img, uint2 px, uint sel, float scale, uint W, uint H) {
        bool inside = m.read(px).r == sel;
        int R = scale >= 3.0 ? 1 : (scale >= 1.0 ? 2 : 3);
        float best = 1.0e6;
        for (int dy = -R; dy <= R; ++dy) {
            for (int dx = -R; dx <= R; ++dx) {
                int2 n = int2(px) + int2(dx, dy);
                bool oob = n.x < 0 || n.y < 0 || n.x >= int(W) || n.y >= int(H);
                bool nsel = !oob && (m.read(uint2(n)).r == sel);
                if (nsel != inside) {
                    float2 lo = float2(n);
                    float2 d = max(max(lo - img, img - (lo + 1.0)), float2(0.0));
                    best = min(best, length(d));
                }
            }
        }
        if (best > 1.0e5) { return color; }
        float dev = best * scale;                       // device px from the boundary
        const float3 gold = float3(1.0, 0.78, 0.20);
        if (dev < 1.0) { return float3(1.0); }          // 2-px white core (1 px each side of the edge)
        if (inside) { return mix(color, gold, 0.38 * clamp(1.0 - (dev - 1.0) / 1.4, 0.0, 1.0)); }
        return mix(color, gold, 0.92 * clamp(1.0 - (dev - 1.0) / 2.5, 0.0, 1.0));
    }

    // Additive channel composite of one set of 6 textures with the live windows / gamma / LUTs.
    // clipKind: 0 none, 1 display black-crushed (<= B on all visible ch), 2 display white-clipped (>= W), 3 sensor 65535.
    float3 fg_composite(thread const array<texture2d<uint, access::read>, 6> &t, constant ChannelUniform *ch,
                        int n, int only, float2 img, uint2 px, uint lod, uint availMask,
                        bool checkClip, thread uint &clipKind) {
        float3 sum = float3(0.0);
        float invSum = 0.0;
        int visibleCount = 0;
        int invCount = 0;
        int crushedCount = 0;
        int crushableCount = 0;
        uint hiClip = 0u;
        for (int i = 0; i < 6; ++i) {
            if (i >= n) { break; }
            ChannelUniform c = ch[i];
            if (only >= 0) {
                if (i != only) { continue; }
            } else if (c.visible == 0u) {
                continue;
            }
            if (((availMask >> uint(i)) & 1u) == 0u) { continue; }
            float v = fg_sample(t[i], img, px, lod);
            if (checkClip) {
                float vmax = fg_sample_max(t[i], img, px, lod);
                if (vmax >= 65534.5) {
                    hiClip = 3u;
                } else if (c.white < 65534.5 && vmax >= c.white) {
                    hiClip = max(hiClip, 2u);
                }
                if (c.black > 0.5) {
                    crushableCount += 1;
                    // Exact LOD-0 sample checks dark crushing accurately even when mip pyramid is peak-preserving.
                    float raw0 = float(t[i].read(px).r);
                    if (raw0 <= c.black) { crushedCount += 1; }
                }
            }
            float tt = clamp((v - c.black) / max(1.0, c.white - c.black), 0.0, 1.0);
            float g = pow(tt, c.gamma);
            visibleCount += 1;
            if (c.lutMode == 1u) {
                sum += float3(g);
            } else if (c.lutMode == 2u) {
                sum += fg_fire(g);
            } else if (c.lutMode == 3u) {
                invCount += 1;
                invSum += g;
            } else if (c.lutMode == 4u) {
                sum += fg_viridis(g);
            } else if (c.lutMode == 5u) {
                sum += fg_cyan_hot(g);
            } else {
                sum += g * c.tint.rgb;
            }
        }
        if (checkClip) {
            if (hiClip > 0u) {
                clipKind = hiClip;
            } else if (visibleCount > 0 && crushableCount > 0 && crushedCount == crushableCount) {
                clipKind = 1u;
            }
        }
        // Inverted gray: ink-black signal on clean white paper when every visible channel uses it;
        // mixed with other LUTs it contributes as plain additive grayscale.
        if (invCount > 0) {
            if (invCount == visibleCount) {
                sum = float3(1.0 - clamp(invSum, 0.0, 1.0));
            } else {
                sum += float3(invSum);
            }
        }
        return clamp(sum, 0.0, 1.0);
    }

    // Signed residual (current - partner) on raw counts, normalised by each channel's window span and amplified by `gain`;
    // the channel with the largest magnitude wins so a single hallucinated / removed channel is never averaged away.
    float fg_signedResidual(thread const array<texture2d<uint, access::read>, 6> &cur,
                            thread const array<texture2d<uint, access::read>, 6> &par,
                            constant ChannelUniform *ch, int n, int only, float2 img, uint2 px, uint lod,
                            uint availMask, float gain) {
        float best = 0.0;
        for (int i = 0; i < 6; ++i) {
            if (i >= n) { break; }
            ChannelUniform c = ch[i];
            if (only >= 0) {
                if (i != only) { continue; }
            } else if (c.visible == 0u) {
                continue;
            }
            if (((availMask >> uint(i)) & 1u) == 0u) { continue; }
            float a = fg_sample(cur[i], img, px, lod);
            float b = fg_sample(par[i], img, px, lod);
            float d = (a - b) / max(1.0, c.white - c.black) * gain;
            if (abs(d) > abs(best)) { best = d; }
        }
        return best;
    }

    // Cool cyan-blue (removed) <- obsidian #0B0E13 -> vivid amber-red (amplified).
    float3 fg_diverge(float d) {
        const float3 obsidian = float3(0.0431, 0.0549, 0.0745);
        const float3 neg = float3(0.12, 0.56, 1.0);
        const float3 pos = float3(1.0, 0.34, 0.14);
        float m = clamp(abs(d), 0.0, 1.0);
        return mix(obsidian, d < 0.0 ? neg : pos, m);
    }

    // 1-px glass divider with a faint dark rim so it reads on bright and dark pixels alike.
    float3 fg_wipeLine(float3 c, float fragX, float wipeX) {
        float dx = abs(fragX - wipeX);
        if (dx < 0.5) { return mix(c, float3(1.0), 0.92); }
        if (dx < 1.5) { return mix(c, float3(0.0), 0.35); }
        return c;
    }

    // Uniform block (buffer 0):
    // u[4] = (compareMode 0 off / 1 wipe / 2 difference, wipeFragX, diffGain, selectedCellID)
    // u[5] = (signalFilterOn, maskTextureLive, partnerChannelMask, 0)
    // Textures: 0..5 primary channels, 6 label mask, 7..12 partner-stage channels (placeholder when compare is off).
    // Buffer 2: 65536-bit matching-cell bitmap for the active signal-profile filter.
    fragment float4 fg_fragment(VOut in [[stage_in]],
                                constant float4 *u [[buffer(0)]],
                                constant ChannelUniform *ch [[buffer(1)]],
                                constant uint *matchBits [[buffer(2)]],
                                array<texture2d<uint, access::read>, 6> tex [[texture(0)]],
                                texture2d<uint, access::read> maskTex [[texture(6)]],
                                array<texture2d<uint, access::read>, 6> ptex [[texture(7)]]) {
        float2 frag = in.position.xy - u[3].xy;
        float scale = u[1].x;
        float2 img = (frag - u[0].zw) / scale;
        float W = u[2].x;
        float H = u[2].y;
        bool grid = u[1].w > 0.5;
        uint compareMode = uint(u[4].x + 0.5);
        float wipeX = u[4].y;
        float diffGain = u[4].z;
        uint selectedID = uint(u[4].w + 0.5);
        bool filterOn = u[5].x > 0.5;
        bool hasMask = u[5].y > 0.5;
        uint partnerMask = uint(u[5].z + 0.5);

        if (img.x < 0.0 || img.y < 0.0 || img.x >= W || img.y >= H) {
            // Darkroom surround #0B0E13 with a barely-there checker and a hairline frame.
            float3 base = float3(0.0431, 0.0549, 0.0745);
            float2 cell = floor(frag / 24.0);
            float checker = fmod(cell.x + cell.y, 2.0);
            float3 c = base + checker * 0.008;
            float2 outside = max(max(-img, img - float2(W, H)), float2(0.0)) * scale;
            if (max(outside.x, outside.y) < 1.5) { c = base + 0.07; }
            if (compareMode == 1u) { c = fg_wipeLine(c, in.position.x, wipeX); }
            return float4(c, 1.0);
        }

        uint2 px = uint2(min(floor(img), float2(W - 1.0, H - 1.0)));
        uint maskMode = uint(u[2].z + 0.5);
        float maskOpacity = clamp(u[2].w, 0.0, 1.0);
        uint iW = uint(W);
        uint iH = uint(H);
        bool borders = scale >= 0.5;

        // Standalone label mask: Glasbey-style cells with crisp bright 1-px borders on obsidian (always LOD 0).
        if (maskMode == 2u) {
            uint id = maskTex.read(px).r;
            float3 c = float3(0.0431, 0.0549, 0.0745);
            if (id != 0u) {
                float3 col = labelColor(id);
                c = (borders && fg_isBorder(maskTex, px, id, iW, iH)) ? mix(col, float3(1.0), 0.35) : col * 0.78;
            }
            if (selectedID > 0u && hasMask) { c = fg_cellHalo(c, maskTex, img, px, selectedID, scale, iW, iH); }
            return float4(fg_pixelGrid(c, img, scale, grid), 1.0);
        }

        // Zoomed out: read the pre-filtered mip level matching the footprint (no aliasing / shimmer).
        uint lod = 0u;
        if (scale < 0.85) {
            lod = uint(clamp(floor(log2(1.0 / scale)), 1.0, 15.0));
        }

        int n = int(u[1].y);
        int only = int(floor(u[3].z + 0.5));
        bool clipOverlay = u[1].z > 0.5;
        uint clipKind = 0u;
        uint fullMask = 63u;
        float3 color;

        if (compareMode == 2u) {
            float d = fg_signedResidual(tex, ptex, ch, n, only, img, px, lod, partnerMask, diffGain);
            color = fg_diverge(d);
        } else if (compareMode == 1u && in.position.x < wipeX) {
            color = fg_composite(ptex, ch, n, only, img, px, lod, partnerMask, clipOverlay, clipKind);
        } else {
            color = fg_composite(tex, ch, n, only, img, px, lod, fullMask, clipOverlay, clipKind);
        }

        // Cellpose overlay on fluorescence: crisp coloured outline, barely-there interior tint (nearest LOD 0).
        // An active signal-profile filter outlines only the matching cells (and dims the others when masks are on).
        uint effMode = (filterOn && hasMask && maskMode == 0u) ? 1u : maskMode;
        if (effMode == 1u) {
            uint id = maskTex.read(px).r;
            if (id > 0u) {
                float3 col = labelColor(id);
                float k = maskOpacity / 0.85;
                if (filterOn) {
                    bool match = ((matchBits[id >> 5u] >> (id & 31u)) & 1u) != 0u;
                    if (match) { k = (maskMode == 0u) ? 1.0 : k; } else { k = (maskMode == 0u) ? 0.0 : k * 0.2; }
                }
                if (borders && fg_isBorder(maskTex, px, id, iW, iH)) {
                    color = mix(color, col, clamp(0.90 * k, 0.0, 1.0));
                } else {
                    color = mix(color, col, clamp(0.14 * k, 0.0, 1.0));
                }
            }
        }
        if (selectedID > 0u && hasMask) { color = fg_cellHalo(color, maskTex, img, px, selectedID, scale, iW, iH); }
        if (clipOverlay && clipKind != 0u && compareMode != 2u) {
            if (clipKind == 3u) {
                color = float3(1.0, 0.08, 0.72);       // true 16-bit sensor saturation (65535)
            } else if (clipKind == 2u) {
                color = float3(1.0, 0.24, 0.10);       // display white-clipped (>= W)
            } else {
                color = float3(0.10, 0.44, 1.0);       // display black-crushed (<= B)
            }
        }
        color = fg_pixelGrid(color, img, scale, grid);
        if (compareMode == 1u) { color = fg_wipeLine(color, in.position.x, wipeX); }
        return float4(color, 1.0);
    }
    """
}

// MARK: - Renderer

/// Swift mirror of the MSL `ChannelUniform` (48-byte stride: 4 scalars, float4 at 16, lutMode at 32).
struct ChannelUniform {
    var black: Float = 0
    var white: Float = 65535
    var gamma: Float = 1
    var visible: UInt32 = 0
    var tint: SIMD4<Float> = .zero
    var lutMode: UInt32 = 0
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
}

/// What the uploaded 2D mask texture currently holds (Z/T scrubbing never re-uploads an unchanged mask).
private struct MaskIdentity: Equatable {
    let url: URL?
    let width: Int
    let height: Int
    let cellCount: Int
    let isLabelMask: Bool
}

/// Compiled MSL objects shared by the main window, the QuickView HUD and the offscreen self-test.
struct CompositorPipelines {
    let library: MTLLibrary
    let mipMean: MTLComputePipelineState
    let mipMax: MTLComputePipelineState

    static func make(device: MTLDevice) throws -> CompositorPipelines {
        let library = try device.makeLibrary(source: CompositorShader.source, options: nil)
        guard let mean = library.makeFunction(name: "fg_mip_mean"),
              let max = library.makeFunction(name: "fg_mip_max") else {
            throw FieldglassError.exportFailed("Metal: mip kernels missing from the compositor library")
        }
        return CompositorPipelines(library: library,
                                   mipMean: try device.makeComputePipelineState(function: mean),
                                   mipMax: try device.makeComputePipelineState(function: max))
    }
}

@MainActor
final class MetalCompositor {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let pipelines: CompositorPipelines
    private let placeholder: MTLTexture

    private var correctedTextures: [MTLTexture?] = []
    private var rawTextures: [MTLTexture?] = []
    private var maskTexture: MTLTexture?
    private var maskIdentity: MaskIdentity?
    private var uploadedGeneration = -1
    private var rawUploadedGeneration = -1
    private var mipModeIsMax = false
    /// Partner-stage textures (texture 7…12), only alive while a compare mode is active.
    private var partnerTextures: [MTLTexture?] = []
    private var partnerKey: PartnerKey?
    /// 65536-bit matching-cell bitmap for the signal-profile filter (buffer 2).
    private let filterBuffer: MTLBuffer
    private var filterKey: String?

    private struct PartnerKey: Equatable {
        let compare: Int
        let texture: Int
        let raw: Bool
    }

    /// Main window and QuickView HUD share one runtime-compiled library per device.
    private static var cached: (device: MTLDevice, pipelines: CompositorPipelines)?

    private static func pipelines(for device: MTLDevice) throws -> CompositorPipelines {
        if let cached, cached.device === device { return cached.pipelines }
        let p = try CompositorPipelines.make(device: device)
        cached = (device, p)
        return p
    }

    init(device: MTLDevice, pixelFormat: MTLPixelFormat) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            throw FieldglassError.exportFailed("Metal: could not create command queue")
        }
        self.queue = queue

        pipelines = try Self.pipelines(for: device)
        let desc = MTLRenderPipelineDescriptor()
        desc.label = "Fieldglass r16Uint compositor"
        desc.vertexFunction = pipelines.library.makeFunction(name: "fg_vertex")
        desc.fragmentFunction = pipelines.library.makeFunction(name: "fg_fragment")
        desc.colorAttachments[0].pixelFormat = pixelFormat
        pipeline = try device.makeRenderPipelineState(descriptor: desc)

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: 1, height: 1, mipmapped: false)
        td.usage = .shaderRead
        guard let ph = device.makeTexture(descriptor: td) else {
            throw FieldglassError.exportFailed("Metal: could not allocate placeholder texture")
        }
        var zero: UInt16 = 0
        ph.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 2)
        placeholder = ph
        guard let fb = device.makeBuffer(length: 8192, options: .storageModeShared) else {
            throw FieldglassError.exportFailed("Metal: could not allocate filter buffer")
        }
        memset(fb.contents(), 0, 8192)
        filterBuffer = fb
    }

    /// Drops every GPU texture immediately (window closed / new image opening): zero stale pixels remain.
    func purge() {
        correctedTextures = []
        rawTextures = []
        maskTexture = nil
        maskIdentity = nil
        partnerTextures = []
        partnerKey = nil
        uploadedGeneration = -1
        rawUploadedGeneration = -1
    }

    var hasLiveTextures: Bool {
        !correctedTextures.isEmpty || !rawTextures.isEmpty || maskTexture != nil || !partnerTextures.isEmpty
    }

    // MARK: Uploads

    /// Uploads `plane` into `existing` when the size matches (no reallocation), else allocates a new texture.
    private func upload(_ plane: TIFFPlane, reusing existing: MTLTexture?, mipmapped: Bool) -> MTLTexture? {
        let w = plane.width
        let h = plane.height
        guard w > 0, h > 0, plane.pixels.count >= w * h else { return nil }
        let wantsLevels = mipmapped && max(w, h) > 1
        var tex = existing
        if let t = tex, t.width != w || t.height != h || (t.mipmapLevelCount > 1) != wantsLevels {
            tex = nil
        }
        if tex == nil {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: w, height: h, mipmapped: wantsLevels)
            td.usage = wantsLevels ? [.shaderRead, .shaderWrite] : .shaderRead
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            tex = device.makeTexture(descriptor: td)
        }
        guard let tex else { return nil }
        plane.pixels.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 2)
        }
        return tex
    }

    /// Builds levels 1…N with a 2×2 mean (or max) compute kernel.
    static func encodeMips(_ tex: MTLTexture, peak: Bool, pipelines: CompositorPipelines, into cmd: MTLCommandBuffer) {
        guard tex.mipmapLevelCount > 1, let enc = cmd.makeComputeCommandEncoder() else { return }
        let pso = peak ? pipelines.mipMax : pipelines.mipMean
        enc.setComputePipelineState(pso)
        for level in 1..<tex.mipmapLevelCount {
            guard let src = tex.makeTextureView(pixelFormat: tex.pixelFormat, textureType: .type2D,
                                                levels: (level - 1)..<level, slices: 0..<1),
                  let dst = tex.makeTextureView(pixelFormat: tex.pixelFormat, textureType: .type2D,
                                                levels: level..<(level + 1), slices: 0..<1) else { break }
            enc.setTexture(src, index: 0)
            enc.setTexture(dst, index: 1)
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            let groups = MTLSize(width: (dst.width + 15) / 16, height: (dst.height + 15) / 16, depth: 1)
            enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
        }
        enc.endEncoding()
    }

    /// Uploads corrected planes once per bundle (reusing same-size textures), raw planes lazily while
    /// raw blink is on, and the mask only when its identity changes. Mips are generated on the GPU in a
    /// command buffer committed before the frame's render pass.
    private func syncTextures(_ model: AppModel, _ bundle: ChannelBundle) {
        // When Clip is on, build the peak-preserving max mip pyramid so saturated / >= W pixels
        // never get averaged away at zoomed-out Fit scale.
        let peak = model.peakPreservingMip || model.showClipOverlay
        let channels = Array(bundle.channels.prefix(AppModel.maxChannels))
        var needMips: [MTLTexture] = []

        if uploadedGeneration != model.textureGeneration {
            var next: [MTLTexture?] = []
            for (i, ch) in channels.enumerated() {
                let tex = upload(ch.plane, reusing: i < correctedTextures.count ? correctedTextures[i] : nil, mipmapped: true)
                if let tex { needMips.append(tex) }
                next.append(tex)
            }
            correctedTextures = next

            let identity: MaskIdentity?
            let maskPlane: TIFFPlane?
            if bundle.isLabelMask, let first = bundle.channels.first {
                maskPlane = first.plane
                identity = nil // standalone label mask changes with Z/T: always re-upload
            } else if let mask = bundle.maskPlane, mask.width == bundle.width, mask.height == bundle.height {
                maskPlane = mask
                identity = MaskIdentity(url: bundle.maskURL, width: mask.width, height: mask.height,
                                        cellCount: bundle.maskCellCount, isLabelMask: false)
            } else {
                maskPlane = nil
                identity = nil
            }
            if let maskPlane {
                if identity == nil || identity != maskIdentity || maskTexture == nil {
                    maskTexture = upload(maskPlane, reusing: maskTexture, mipmapped: false)
                }
            } else {
                maskTexture = nil
            }
            maskIdentity = identity
            uploadedGeneration = model.textureGeneration
            rawUploadedGeneration = -1
            if !model.showRaw { rawTextures = [] } // raw planes upload lazily; never hold a stale bundle's raws
            mipModeIsMax = peak
        } else if mipModeIsMax != peak {
            needMips.append(contentsOf: correctedTextures.compactMap { $0 })
            needMips.append(contentsOf: rawTextures.compactMap { $0 })
            needMips.append(contentsOf: partnerTextures.compactMap { $0 })
            mipModeIsMax = peak
        }

        // Partner stage for W / D compare: uploaded only while a compare mode is live, freed the moment it ends.
        if model.gpuCompareCode != 0 {
            let key = PartnerKey(compare: model.compareGeneration, texture: model.textureGeneration, raw: model.showRaw)
            if key != partnerKey {
                let planes = model.partnerPlanes()
                var next: [MTLTexture?] = []
                for i in 0..<AppModel.maxChannels {
                    guard i < planes.count, let plane = planes[i], plane.width == bundle.width, plane.height == bundle.height else {
                        next.append(nil)
                        continue
                    }
                    let tex = upload(plane, reusing: i < partnerTextures.count ? partnerTextures[i] : nil, mipmapped: true)
                    if let tex { needMips.append(tex) }
                    next.append(tex)
                }
                partnerTextures = next
                partnerKey = key
            }
        } else if !partnerTextures.isEmpty {
            partnerTextures = []
            partnerKey = nil
        }

        syncFilterBuffer(model)

        if model.showRaw, bundle.hasAnyRawSibling, rawUploadedGeneration != model.textureGeneration {
            var next: [MTLTexture?] = []
            for (i, ch) in channels.enumerated() {
                guard let raw = ch.rawPlane, raw.width == bundle.width, raw.height == bundle.height else {
                    next.append(nil)
                    continue
                }
                let tex = upload(raw, reusing: i < rawTextures.count ? rawTextures[i] : nil, mipmapped: true)
                if let tex { needMips.append(tex) }
                next.append(tex)
            }
            rawTextures = next
            rawUploadedGeneration = model.textureGeneration
        }

        guard !needMips.isEmpty, let cmd = queue.makeCommandBuffer() else { return }
        cmd.label = "Fieldglass mip pyramid"
        for tex in needMips { Self.encodeMips(tex, peak: peak, pipelines: pipelines, into: cmd) }
        cmd.commit()
    }

    /// Rebuilds the 65536-bit "matches the active signal profile" bitmap only when the filter changes.
    private func syncFilterBuffer(_ model: AppModel) {
        guard let filter = model.activeSignalProfileFilter, let table = model.bundle?.cellTable else {
            if filterKey != nil {
                memset(filterBuffer.contents(), 0, 8192)
                filterKey = nil
            }
            return
        }
        let key = "\(filter)|\(table.csvURL.path)|\(table.cellCount)"
        guard key != filterKey else { return }
        let bits = filterBuffer.contents().bindMemory(to: UInt32.self, capacity: 2048)
        memset(bits, 0, 8192)
        for id in model.matchingCellIDs() {
            bits[Int(id) >> 5] |= UInt32(1) << UInt32(id & 31)
        }
        filterKey = key
    }

    // MARK: Draw

    func draw(in view: MTKView, model: AppModel) {
        guard let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else { return }
        if let bundle = model.bundle { syncTextures(model, bundle) }
        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
        defer {
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
        guard let bundle = model.bundle else { return }

        let targetW = drawable.texture.width
        let targetH = drawable.texture.height
        enc.setRenderPipelineState(pipeline)
        encodeScene(into: enc, model: model, bundle: bundle, targetW: targetW, targetH: targetH)
    }

    /// Renders the exact same live Metal compositor pipeline into a CPU-readable BGRA8 image
    /// for deterministic GPU self-testing and pixel verification.
    func renderOffscreenCGImage(size: CGSize, model: AppModel) -> CGImage? {
        let targetW = max(1, Int(size.width.rounded()))
        let targetH = max(1, Int(size.height.rounded()))
        if let bundle = model.bundle { syncTextures(model, bundle) }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: targetW, height: targetH, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let target = device.makeTexture(descriptor: td),
              let cmd = queue.makeCommandBuffer() else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        if let bundle = model.bundle {
            enc.setRenderPipelineState(pipeline)
            encodeScene(into: enc, model: model, bundle: bundle, targetW: targetW, targetH: targetH)
        }
        enc.endEncoding()
        if !device.hasUnifiedMemory, let blit = cmd.makeBlitCommandEncoder() {
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()

        let bytesPerRow = targetW * 4
        var data = Data(count: bytesPerRow * targetH)
        data.withUnsafeMutableBytes { buf in
            target.getBytes(buf.baseAddress!, bytesPerRow: bytesPerRow,
                            from: MTLRegionMake2D(0, 0, targetW, targetH), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: targetW, height: targetH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private func encodeScene(into enc: MTLRenderCommandEncoder, model: AppModel, bundle: ChannelBundle, targetW: Int, targetH: Int) {
        let channels = Array(bundle.channels.prefix(AppModel.maxChannels))
        var params = [ChannelUniform](repeating: ChannelUniform(), count: AppModel.maxChannels)
        var textures: [MTLTexture?] = Array(repeating: placeholder, count: AppModel.maxChannels)
        for (i, ch) in channels.enumerated() {
            let d = ch.display
            var tex = i < correctedTextures.count ? correctedTextures[i] : nil
            if model.showRaw, i < rawTextures.count, let raw = rawTextures[i] { tex = raw }
            let visible = d.isVisible && tex != nil
            params[i] = ChannelUniform(
                black: Float(d.blackPoint), white: Float(d.whitePoint), gamma: max(0.01, d.gamma),
                visible: visible ? 1 : 0, tint: SIMD4(d.tint.r, d.tint.g, d.tint.b, 0), lutMode: d.lut.gpuCode
            )
            textures[i] = tex ?? placeholder
        }

        params.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        enc.setFragmentTextures(textures, range: 0..<AppModel.maxChannels)
        enc.setFragmentTexture(maskTexture ?? placeholder, index: AppModel.maxChannels)
        enc.setFragmentBuffer(filterBuffer, offset: 0, index: 2)

        // Partner stage (texture 7…12): placeholders when compare is off, so the off path costs nothing extra.
        var partner: [MTLTexture?] = Array(repeating: placeholder, count: AppModel.maxChannels)
        var partnerMask: UInt32 = 0
        var compareCode = model.gpuCompareCode
        if compareCode != 0 {
            for i in 0..<AppModel.maxChannels where i < partnerTextures.count {
                if let t = partnerTextures[i] {
                    partner[i] = t
                    partnerMask |= UInt32(1) << UInt32(i)
                }
            }
            if partnerMask == 0 { compareCode = 0 }
        }
        enc.setFragmentTextures(partner, range: (AppModel.maxChannels + 1)..<(2 * AppModel.maxChannels + 1))
        let selected: Float = maskTexture == nil ? 0 : Float(model.selectedCellID ?? 0)
        let filterOn: Float = (model.activeSignalProfileFilter != nil && maskTexture != nil && filterKey != nil) ? 1 : 0

        let origin = model.viewOrigin
        let content = model.contentPixelSize
        let maskMode: Float = maskTexture == nil ? 0 : Float(model.maskOverlayMode)
        for tile in model.renderTiles {
            let x0 = min(max(Int(tile.rect.minX.rounded()), 0), targetW)
            let y0 = min(max(Int(tile.rect.minY.rounded()), 0), targetH)
            let x1 = min(max(Int(tile.rect.maxX.rounded()), 0), targetW)
            let y1 = min(max(Int(tile.rect.maxY.rounded()), 0), targetH)
            guard x1 > x0, y1 > y0 else { continue }
            enc.setViewport(MTLViewport(originX: Double(x0), originY: Double(y0),
                                        width: Double(x1 - x0), height: Double(y1 - y0), znear: 0, zfar: 1))
            enc.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            let uniforms: [SIMD4<Float>] = [
                SIMD4(Float(content.width), Float(content.height), Float(origin.x), Float(origin.y)),
                SIMD4(Float(model.scale), Float(channels.count), model.showClipOverlay ? 1 : 0, model.showPixelGrid ? 1 : 0),
                SIMD4(Float(bundle.width), Float(bundle.height), maskMode, Float(model.maskOpacity)),
                SIMD4(Float(x0), Float(y0), Float(tile.channelIndex), 0),
                SIMD4(Float(compareCode), Float((model.wipePosition * Double(targetW)).rounded(.down) + 0.5), model.diffGain, selected),
                SIMD4(filterOn, maskTexture == nil ? 0 : 1, Float(partnerMask), 0),
            ]
            uniforms.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }
}

// MARK: - MTKView subclass: on-demand drawing + native gestures

final class CompositorMTKView: MTKView {
    private weak var model: AppModel?
    private var renderer: MetalCompositor?
    private var trackingAreaRef: NSTrackingArea?
    private var lastDragPoint: NSPoint?
    private var isPanning = false
    private var isMeasuring = false
    private var isDrawingSpotROI = false
    /// Device point of a mouse-down that may still turn into a click (cell/spot selection) if it never drags.
    private var pendingClickDevice: CGPoint?

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        clearColor = MTLClearColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1)
        enableSetNeedsDisplay = true
        isPaused = true
        autoResizeDrawable = true
        layer?.isOpaque = true
        registerForDraggedTypes([.fileURL])

        if let device {
            do {
                renderer = try MetalCompositor(device: device, pixelFormat: colorPixelFormat)
            } catch {
                model.errorMessage = "Metal compositor failed to initialise: \(error.localizedDescription)"
            }
        } else {
            model.errorMessage = "No Metal device available — GPU compositing is disabled."
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let renderer else { return }
        renderer.draw(in: self, model: model)
    }

    /// Drops every GPU texture and immediately presents a blank clear-colour frame.
    func purgeGPUBuffers() {
        renderer?.purge()
        lastSeenGeneration = -1
        if window != nil, bounds.width > 0, bounds.height > 0 { draw() }
        needsDisplay = true
    }

    var hasLiveTextures: Bool { renderer?.hasLiveTextures == true }

    func snapshotOffscreenMetalCGImage() -> CGImage? {
        guard let model, let renderer else { return nil }
        let s = backingScale
        let sz = CGSize(width: max(1, (bounds.width * s).rounded()), height: max(1, (bounds.height * s).rounded()))
        return renderer.renderOffscreenCGImage(size: sz, model: model)
    }

    // MARK: Geometry

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private var lastSeenGeneration = -1

    /// Reports the exact drawable size (what the shader renders into), so cursor math matches to the pixel.
    private func reportViewport(force: Bool = false) {
        let s = backingScale
        var size = drawableSize
        let expected = CGSize(width: (bounds.width * s).rounded(), height: (bounds.height * s).rounded())
        if size.width <= 0 || size.height <= 0 || abs(size.width - expected.width) > 1 || abs(size.height - expected.height) > 1 {
            size = expected
        }
        model?.viewportDidChange(pixelSize: size, backingScale: Double(s), force: force)
    }

    /// Force a viewport report (re-fits when the model is in Fit mode).
    func reportViewportNow() {
        reportViewport(force: true)
        needsDisplay = true
    }

    func noteTextureGeneration(_ generation: Int) {
        guard generation != lastSeenGeneration else { return }
        lastSeenGeneration = generation
        if bounds.width > 0, bounds.height > 0 { reportViewport(force: true) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportViewport()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportViewport()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportViewport()
        window?.makeFirstResponder(self)
    }

    /// View point (AppKit, bottom-left origin) → drawable pixel (top-left origin).
    private func devicePoint(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        let s = backingScale
        return CGPoint(x: p.x * s, y: (bounds.height - p.y) * s)
    }

    // MARK: Cursor tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let dp = devicePoint(event)
        model?.updateCursor(device: dp)
        model?.rulerHoverMove(device: dp)
    }

    override func mouseEntered(with event: NSEvent) {
        model?.updateCursor(device: devicePoint(event))
    }

    override func mouseExited(with event: NSEvent) {
        model?.updateCursor(device: nil)
    }

    override func cursorUpdate(with event: NSEvent) {
        (isPanning ? NSCursor.closedHand : NSCursor.crosshair).set()
    }

    // MARK: Pan / ruler

    /// ⌥-drag or Space-drag always pans, even in ruler mode.
    private func wantsPan(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.option) || CGEventSource.keyState(.combinedSessionState, key: 49)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let panMod = wantsPan(event)
        if let model, model.spotROIMode, !panMod {
            isDrawingSpotROI = true
            model.spotROIBegin(device: devicePoint(event))
            return
        }
        if let model, model.rulerMode, !panMod {
            isMeasuring = true
            model.rulerPressDown(device: devicePoint(event))
            return
        }
        // Only double-click to Fit when NOT clicking rapidly on spots in Spotiflow overlay!
        if event.clickCount == 2, !panMod, model?.hitTestSpot(atDevice: devicePoint(event)) == nil {
            model?.fit()
            return
        }
        lastDragPoint = convert(event.locationInWindow, from: nil)
        // Option-click pans only — never fire cell/spot selection on an Option-click inside Ruler/ROI mode!
        pendingClickDevice = panMod ? nil : devicePoint(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if isDrawingSpotROI {
            guard model?.spotROIMode == true else { isDrawingSpotROI = false; return }
            let dp = devicePoint(event)
            model?.spotROIDrag(device: dp)
            model?.updateCursor(device: dp)
            return
        }
        if isMeasuring {
            guard model?.rulerMode == true else { isMeasuring = false; return }
            let dp = devicePoint(event)
            model?.rulerDrag(device: dp)
            model?.updateCursor(device: dp)
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        guard let last = lastDragPoint else { lastDragPoint = p; return }
        if !isPanning {
            // 4 pt deadzone prevents trackpad/mouse click micro-jitter from swallowing spot or cell clicks!
            if hypot(p.x - last.x, p.y - last.y) < 4.0 { return }
            isPanning = true
            NSCursor.closedHand.set()
        }
        let s = backingScale
        model?.pan(deviceDelta: CGPoint(x: (p.x - last.x) * s, y: -(p.y - last.y) * s))
        lastDragPoint = p
        model?.updateCursor(device: devicePoint(event))
    }

    override func mouseUp(with event: NSEvent) {
        if isDrawingSpotROI {
            isDrawingSpotROI = false
            if model?.spotROIMode == true {
                model?.spotROIEnd(device: devicePoint(event))
            }
            return
        }
        if isMeasuring {
            isMeasuring = false
            if model?.rulerMode == true {
                model?.rulerReleaseUp(device: devicePoint(event))
            }
            return
        }
        lastDragPoint = nil
        let wasPanning = isPanning
        if isPanning {
            isPanning = false
            NSCursor.crosshair.set()
        }
        if !wasPanning, let click = pendingClickDevice {
            if model?.handleSeamPillClick(atDevice: click) != true,
               model?.handleSpotClick(atDevice: click) != true {
                model?.selectCell(atDevice: click)
            }
        }
        pendingClickDevice = nil
    }

    // MARK: Zoom

    override func magnify(with event: NSEvent) {
        model?.zoom(by: 1 + Double(event.magnification), anchor: devicePoint(event))
    }

    override func smartMagnify(with event: NSEvent) {
        guard let model else { return }
        if model.isFitMode { model.zoom(by: 1 / max(model.scale, 0.0001), anchor: devicePoint(event)) } else { model.fit() }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let model else { return }
        let zoomModifier = !event.modifierFlags.intersection([.command, .option]).isEmpty
        if !event.hasPreciseScrollingDeltas {
            // Classic mouse wheel: notch-based zoom anchored at the cursor.
            let dy = Double(event.scrollingDeltaY)
            guard dy != 0 else { return }
            model.zoom(by: exp(dy * 0.12), anchor: devicePoint(event))
        } else if zoomModifier {
            // Trackpad with ⌘/⌥: smooth zoom.
            let dy = Double(event.scrollingDeltaY)
            guard dy != 0 else { return }
            model.zoom(by: exp(dy * 0.01), anchor: devicePoint(event))
        } else {
            // Trackpad two-finger scroll: pan, content follows fingers.
            let s = backingScale
            model.pan(deviceDelta: CGPoint(x: event.scrollingDeltaX * s, y: event.scrollingDeltaY * s))
            model.updateCursor(device: devicePoint(event))
        }
    }

    // MARK: Keyboard fallbacks (menu key equivalents handle the rest)

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, model?.escapeAction() == true { return } // Esc: clear ruler / leave ruler mode
        switch event.charactersIgnoringModifiers {
        case "=", "+": model?.zoomStep(in: true)
        case "-", "_": model?.zoomStep(in: false)
        default: super.keyDown(with: event)
        }
    }

    // MARK: Drag & drop

    private func fileURLs(from info: NSDraggingInfo) -> [URL] {
        let objects = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                          options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty, let model else { return false }
        model.reload(urls: urls) // re-dropping the same file always reloads cleanly
        return true
    }
}
