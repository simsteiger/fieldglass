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

    static func dismantleNSView(_ nsView: CompositorMTKView, coordinator: ()) {
        nsView.purgeGPUBuffers(skipDraw: true)
        nsView.detachFromModelIfOwned()
    }

    func updateNSView(_ nsView: CompositorMTKView, context: Context) {
        if model.canvas !== nsView { model.canvas = nsView }
        // Observe bundle identity, texture, pixel, and display revisions so every open/close/Z/T/display/gate
        // change triggers a guaranteed fresh Metal redraw (never showing a stale CAMetalLayer drawable).
        let _ = model.bundle?.title
        let _ = model.imagePixelGeneration
        let _ = model.displayRevision
        let _ = model.enhanceTextureGeneration
        let _ = model.enhanceBeforeAfterHold
        let _ = model.thresholdEnabled
        let _ = model.showClipOverlay
        let _ = model.gatedCellFilterToken
        let wasHidden = nsView.isHidden
        let hasBundle = model.bundle != nil
        if nsView.isHidden == hasBundle {
            nsView.isHidden = !hasBundle
        }
        // Reading textureGeneration registers observation: a new bundle (Finder double-click,
        // QuickView promotion, Sample Dataset) re-reports the viewport so fit() uses this view's real bounds.
        let generationChanged = nsView.noteTextureGeneration(model.textureGeneration)
        if hasBundle {
            nsView.pendingDrawableRetries = 0
            let needsImmediate = wasHidden || generationChanged || nsView.hasPendingDisplay
            nsView.requestMetalRedraw(immediate: needsImmediate)
            if wasHidden || generationChanged {
                DispatchQueue.main.async { [weak nsView] in
                    guard let nsView, !nsView.isHidden, nsView.hasModelBundle else { return }
                    nsView.requestMetalRedraw(immediate: true)
                }
            }
        }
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

    bool fg_isBorderStep(texture2d<uint, access::read> m, uint2 px, uint id, uint W, uint H, uint step) {
        uint s = max(1u, step);
        uint lx = px.x >= s ? px.x - s : 0u;
        uint rx = min(px.x + s, W - 1u);
        uint ty = px.y >= s ? px.y - s : 0u;
        uint by = min(px.y + s, H - 1u);
        uint l = m.read(uint2(lx, px.y)).r;
        uint r = m.read(uint2(rx, px.y)).r;
        uint t = m.read(uint2(px.x, ty)).r;
        uint b = m.read(uint2(px.x, by)).r;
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

    // Additive channel composite of one set of 12 textures with the live windows / gamma / LUTs.
    // clipKind: 0 none, 1 display black-crushed (<= B on all visible ch), 2 display white-clipped (>= W), 3 sensor 65535.
    float3 fg_composite(thread const array<texture2d<uint, access::read>, 12> &t, constant ChannelUniform *ch,
                        int n, int only, float2 img, uint2 px, uint lod, uint availMask,
                        bool checkClip, thread uint &clipKind,
                        texture2d<float, access::read> lutAtlas, uint lutRowOffset) {
        float3 sum = float3(0.0);
        float invSum = 0.0;
        int visibleCount = 0;
        int invCount = 0;
        int crushedCount = 0;
        int crushableCount = 0;
        uint hiClip = 0u;
        for (int i = 0; i < 12; ++i) {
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
            } else if (c.lutMode == 6u) {
                uint lx = uint(clamp(round(g * 255.0), 0.0, 255.0));
                sum += lutAtlas.read(uint2(lx, lutRowOffset + uint(i))).rgb;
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
    float fg_signedResidual(thread const array<texture2d<uint, access::read>, 12> &cur,
                            thread const array<texture2d<uint, access::read>, 12> &par,
                            constant ChannelUniform *ch, int n, int only, float2 img, uint2 px, uint lod,
                            uint availMask, float gain) {
        float best = 0.0;
        for (int i = 0; i < 12; ++i) {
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

    // Per-channel physical calibration & wavelength pairing uniform (buffer 6, 32-byte aligned) so external-partner
    // GPU residual matches `HeadlessExporter.DifferencePair` bit-for-bit regardless of partner display B/W/gamma.
    struct ResidualChannelUniform {
        int partnerIndex;
        float curScale;
        float curOffset;
        float parScale;
        float parOffset;
        float invRange;
        uint pad0;
        uint pad1;
    };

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

    // Spatial companion overlay uniform (buffer 3): dual-mask, registration error heatmap, exact 32-bit cell ID,
    // multi-channel partner overlay controls, 3x3 inverse-nudge matrix, independent partner dimensions, and GPU warp field toggle.
    struct SpatialOverlayUniform {
        uint dualMaskMode;          // 0 single mask, 1 dual mask (Cyan A, Gold B, Coral disagreement)
        uint showErrorHeatmap;      // 0 off, 1 on
        float errorHeatmapOpacity;
        float errorScaleMaxUm;
        uint selectedCellID32;      // exact 32-bit selected cell ID (>65,535 supported)
        uint partnerChannelCount;   // number of partner channels in ptex[0..11]
        float partnerOverlayAlpha;  // overall partner overlay opacity (0..1)
        uint partnerUseOwnUniforms; // 1 = use pch[] (external multi-channel partner), 0 = mirror primary ch[]
        float4 partnerNudgeRow0;    // 3x3 inverse-nudge row 0: (a00, a01, a02, 0)
        float4 partnerNudgeRow1;    // 3x3 inverse-nudge row 1: (a10, a11, a12, 0)
        float4 partnerNudgeRow2;    // 3x3 inverse-nudge row 2: (0,   0,   1,   0)
        uint partnerWidth;          // independent partner width in px (0 => primary W)
        uint partnerHeight;         // independent partner height in px (0 => primary H)
        uint partnerWarpFieldOn;    // 1 = sample partnerWarpFieldTex (rg32Float), 0 = 3x3 affine/nudge matrix
        uint filterBitCount;        // number of addressable cell-ID bits in matchBits[] (dynamic for 32-bit masks)
        uint cellHighlightEmphasis; // 0 = Subtle, 1 = Vivid (default), 2 = Spotlight (dims background)
        uint cellHighlightAccent;   // 0 = Gate emerald-mint, 1 = Flagged warm amber-gold
        uint cellHighlightPad0;
        uint cellHighlightPad1;
    };

    // Live GPU Interactive Thresholding uniform (buffer 5): 60 fps zero-copy mask preview over fluorescence.
    // roiShapeType: 0 = none/rect, 1 = exact oval ellipse, 2 = bounded r8Unorm ROI interior mask texture.
    // roiBounds = (minX, minY, maxX, maxY) in image px; when maxX > minX && maxY > minY, clips preview strictly to ROI.
    struct ThresholdOverlayUniform {
        uint enabled;       // 0 off, 1 active
        uint channelIndex;  // 0..11 primary channel
        uint mode;          // 0 red fill, 1 over/under (blue below lo, red above hi), 2 cyan outline
        float opacity;      // 0..1
        float lower;        // inclusive uint16 lower threshold
        float upper;        // inclusive uint16 upper threshold
        uint roiShapeType;  // 0 none/rect, 1 oval, 2 polygon/freehand mask texture
        uint pad1;
        float4 roiBounds;   // (minX, minY, maxX, maxY); zero = full image
    };

    // Full-32-bit-precision clamp-to-edge bilinear sampler over the RG32Float partner warp field lattice
    // mapping primary image pixel centers `img = (x + 0.5, y + 0.5)` cleanly onto normalized `[0, 1]`
    // so pixel `(0, 0)` center `(0.5, 0.5)` -> `(0, 0)` and `(W-1, H-1)` center `(W-0.5, H-0.5)` -> `(1, 1)`,
    // matching `WarpDisplacementField.sampleMovingCoord` bit-for-bit.
    float2 fg_sampleWarpField(texture2d<float, access::sample> warpTex, float2 img, float W, float H) {
        uint gw = warpTex.get_width();
        uint gh = warpTex.get_height();
        if (gw < 2u || gh < 2u) { return img - 0.5; }
        float2 norm = clamp((img - 0.5) / max(float2(W - 1.0, H - 1.0), float2(1.0)), float2(0.0), float2(1.0));
        float2 g = norm * float2(float(gw - 1u), float(gh - 1u));
        float2 f0 = floor(g);
        float2 fr = g - f0;
        int2 maxc = int2(int(gw) - 1, int(gh) - 1);
        int2 i0 = clamp(int2(f0), int2(0), maxc);
        int2 i1 = clamp(int2(f0) + 1, int2(0), maxc);
        float2 a = warpTex.read(uint2(i0.x, i0.y)).rg;
        float2 b = warpTex.read(uint2(i1.x, i0.y)).rg;
        float2 c = warpTex.read(uint2(i0.x, i1.y)).rg;
        float2 d = warpTex.read(uint2(i1.x, i1.y)).rg;
        return mix(mix(a, b, fr.x), mix(c, d, fr.x), fr.y);
    }

    float2 fg_nudgePartnerCoord(float2 img,
                                constant SpatialOverlayUniform &sp,
                                texture2d<float, access::sample> warpTex,
                                float W,
                                float H) {
        if (sp.partnerWarpFieldOn != 0u) {
            return fg_sampleWarpField(warpTex, img, W, H);
        }
        float3 h = float3(img.x, img.y, 1.0);
        float px = dot(sp.partnerNudgeRow0.xyz, h);
        float py = dot(sp.partnerNudgeRow1.xyz, h);
        float pw = dot(sp.partnerNudgeRow2.xyz, h);
        if (abs(pw) > 1e-6 && abs(pw - 1.0) > 1e-6) {
            px /= pw;
            py /= pw;
        }
        return float2(px, py);
    }

    // Subpixel-accurate partner sampler (exact at integer pixel centers when un-nudged, smooth bilinear when rotated/shifted/scaled).
    // When `isWarpField` is true, `pImg` is already a moving pixel-center index `(mx, my)` (no double `- 0.5` shift).
    float fg_sample_partner(texture2d<uint, access::read> t, float2 pImg, uint lod, uint W, uint H, bool isWarpField) {
        if (isWarpField) {
            if (pImg.x < -0.5 || pImg.y < -0.5 || pImg.x > float(W) - 0.5 || pImg.y > float(H) - 0.5) {
                return 0.0;
            }
        } else {
            if (pImg.x < 0.0 || pImg.y < 0.0 || pImg.x >= float(W) || pImg.y >= float(H)) {
                return 0.0;
            }
        }
        uint levels = t.get_num_mip_levels();
        uint l = min(lod, levels > 0u ? levels - 1u : 0u);
        if (l == 0u) {
            float2 p = isWarpField ? pImg : (pImg - 0.5);
            float2 f0 = floor(p);
            float2 fr = p - f0;
            int2 maxc = int2(int(W) - 1, int(H) - 1);
            int2 i0 = clamp(int2(f0), int2(0), maxc);
            int2 i1 = clamp(int2(f0) + 1, int2(0), maxc);
            float a = float(t.read(uint2(i0.x, i0.y)).r);
            float b = float(t.read(uint2(i1.x, i0.y)).r);
            float c = float(t.read(uint2(i0.x, i1.y)).r);
            float d = float(t.read(uint2(i1.x, i1.y)).r);
            return mix(mix(a, b, fr.x), mix(c, d, fr.x), fr.y);
        }
        uint lw = t.get_width(l);
        uint lh = t.get_height(l);
        float2 p = (isWarpField ? (pImg + 0.5) : pImg) / float(1u << l) - 0.5;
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

    // Additive multi-channel partner composite at GPU-nudged coordinate `pImg` using independent partner uniforms (tint.w = opacity).
    float3 fg_composite_partner(thread const array<texture2d<uint, access::read>, 12> &t,
                                constant ChannelUniform *ch,
                                int n, int only, float2 pImg, uint lod, uint availMask,
                                uint W, uint H, bool useOpacity,
                                texture2d<float, access::read> lutAtlas, uint lutRowOffset,
                                bool isWarpField) {
        if (isWarpField) {
            if (pImg.x < -0.5 || pImg.y < -0.5 || pImg.x > float(W) - 0.5 || pImg.y > float(H) - 0.5) {
                return float3(0.0);
            }
        } else {
            if (pImg.x < 0.0 || pImg.y < 0.0 || pImg.x >= float(W) || pImg.y >= float(H)) {
                return float3(0.0);
            }
        }
        float3 sum = float3(0.0);
        float invSum = 0.0;
        int visibleCount = 0;
        int invCount = 0;
        for (int i = 0; i < 12; ++i) {
            if (i >= n) { break; }
            ChannelUniform c = ch[i];
            if (only >= 0) {
                if (i != only) { continue; }
            } else if (c.visible == 0u) {
                continue;
            }
            if (((availMask >> uint(i)) & 1u) == 0u) { continue; }
            float v = fg_sample_partner(t[i], pImg, lod, W, H, isWarpField);
            float tt = clamp((v - c.black) / max(1.0, c.white - c.black), 0.0, 1.0);
            float g = pow(tt, c.gamma);
            float op = useOpacity ? clamp(c.tint.w, 0.0, 1.0) : 1.0;
            visibleCount += 1;
            if (c.lutMode == 1u) {
                sum += float3(g) * op;
            } else if (c.lutMode == 2u) {
                sum += fg_fire(g) * op;
            } else if (c.lutMode == 3u) {
                invCount += 1;
                invSum += g * op;
            } else if (c.lutMode == 4u) {
                sum += fg_viridis(g) * op;
            } else if (c.lutMode == 5u) {
                sum += fg_cyan_hot(g) * op;
            } else if (c.lutMode == 6u) {
                uint lx = uint(clamp(round(g * 255.0), 0.0, 255.0));
                sum += lutAtlas.read(uint2(lx, lutRowOffset + uint(i))).rgb * op;
            } else {
                sum += (g * op) * c.tint.rgb;
            }
        }
        if (invCount > 0) {
            if (invCount == visibleCount) {
                sum = float3(1.0 - clamp(invSum, 0.0, 1.0));
            } else {
                sum += float3(invSum);
            }
        }
        return clamp(sum, 0.0, 1.0);
    }

    bool fg_isPrimaryInvertedPaper(constant ChannelUniform *ch, int n, int only, uint availMask) {
        int vis = 0;
        int inv = 0;
        for (int i = 0; i < 12; ++i) {
            if (i >= n) { break; }
            ChannelUniform c = ch[i];
            if (only >= 0) {
                if (i != only) { continue; }
            } else if (c.visible == 0u) {
                continue;
            }
            if (((availMask >> uint(i)) & 1u) == 0u) { continue; }
            vis += 1;
            if (c.lutMode == 3u) { inv += 1; }
        }
        return vis > 0 && inv == vis;
    }

    float3 fg_blendPartnerOverlay(float3 curRGB, float3 parRGB, float alpha, bool primaryInverted) {
        float a = clamp(alpha, 0.0, 1.0);
        float3 additive = clamp(curRGB + parRGB * a, 0.0, 1.0);
        float parPeak = clamp(max(parRGB.r, max(parRGB.g, parRGB.b)), 0.0, 1.0);
        float3 alphaOver = mix(curRGB, parRGB, clamp(parPeak * a, 0.0, 1.0));
        if (primaryInverted) {
            return alphaOver;
        }
        float brightFloor = smoothstep(0.65, 0.85, min(curRGB.r, min(curRGB.g, curRGB.b)));
        return mix(additive, alphaOver, brightFloor);
    }

    // Frozen 32-byte GPU transcript record matching Python dips-spatial & Swift SpatialPointGPU bit-for-bit.
    struct SpatialPointGPU {
        float x;
        float y;
        float z;
        ushort geneId;
        ushort qv100;
        uint cellA;
        uint cellB;
        ushort stability1000;
        ushort flags;
        uint reserved;
    };

    struct PointCloudUniform {
        float4 viewportOriginScale; // (tileW, tileH, viewOriginX, viewOriginY)
        float4 scaleAndRadius;      // (scale, radiusPx, opacity, colorMode)
        uint minQV100;
        uint minStability1000;
        uint maxStability1000;
        uint onlyReassigned;
        uint geneBitmaskWords;
        uint genePaletteCount;
        uint filterFlagsMask;
        uint pad0;
    };

    struct PointVOut {
        float4 position [[position]];
        float2 uv;
        float4 color;
        uint flags;
    };

    float fg_sampleErrorMap(texture2d<float, access::read> errTex, float2 normUV) {
        uint ew = errTex.get_width();
        uint eh = errTex.get_height();
        if (ew == 0u || eh == 0u) { return 0.0; }
        float2 p = normUV * float2(float(ew), float(eh)) - 0.5;
        float2 f0 = floor(p);
        float2 fr = p - f0;
        int2 maxc = int2(int(ew) - 1, int(eh) - 1);
        int2 i0 = clamp(int2(f0), int2(0), maxc);
        int2 i1 = clamp(int2(f0) + 1, int2(0), maxc);
        float a = errTex.read(uint2(i0.x, i0.y)).r;
        float b = errTex.read(uint2(i1.x, i0.y)).r;
        float c = errTex.read(uint2(i0.x, i1.y)).r;
        float d = errTex.read(uint2(i1.x, i1.y)).r;
        if (isnan(a) || isnan(b) || isnan(c) || isnan(d) || a < 0.0 || b < 0.0 || c < 0.0 || d < 0.0) {
            return -1.0;
        }
        return mix(mix(a, b, fr.x), mix(c, d, fr.x), fr.y);
    }

    float3 fg_stabilityTraffic(float s) {
        float t = clamp(s, 0.0, 1.0);
        const float3 red = float3(1.00, 0.22, 0.22);
        const float3 amber = float3(1.00, 0.78, 0.16);
        const float3 green = float3(0.18, 0.88, 0.54);
        return t < 0.5 ? mix(red, amber, t * 2.0) : mix(amber, green, (t - 0.5) * 2.0);
    }

    // Signed physical residual for external partner images matching `HeadlessExporter.DifferencePair` bit-for-bit:
    // subtracts wavelength-matched channels in physical intensity space (completely invariant to partner display B/W/gamma).
    float fg_signedResidualExternal(thread const array<texture2d<uint, access::read>, 12> &cur,
                                    thread const array<texture2d<uint, access::read>, 12> &par,
                                    constant ChannelUniform *ch,
                                    constant ResidualChannelUniform *rc,
                                    int n, int only, float2 img, uint2 px, uint lod,
                                    float2 pImg, uint pLod, uint pW, uint pH, bool isWarpField,
                                    uint availMask, float gain,
                                    thread bool &anyMatched) {
        anyMatched = false;
        bool pInBounds = isWarpField
            ? (pImg.x >= -0.5 && pImg.y >= -0.5 && pImg.x <= float(pW) - 0.5 && pImg.y <= float(pH) - 0.5)
            : (pImg.x >= 0.0 && pImg.y >= 0.0 && pImg.x < float(pW) && pImg.y < float(pH));
        float best = 0.0;
        for (int i = 0; i < 12; ++i) {
            if (i >= n) { break; }
            ChannelUniform c = ch[i];
            if (only >= 0) {
                if (i != only) { continue; }
            } else if (c.visible == 0u) {
                continue;
            }
            int pIdx = rc[i].partnerIndex;
            if (pIdx < 0 || pIdx >= 12) { continue; }
            if (((availMask >> uint(pIdx)) & 1u) == 0u) { continue; }
            anyMatched = true;
            if (!pInBounds) { continue; }
            float a = fg_sample(cur[i], img, px, lod) * rc[i].curScale + rc[i].curOffset;
            float b = fg_sample_partner(par[pIdx], pImg, pLod, pW, pH, isWarpField) * rc[i].parScale + rc[i].parOffset;
            float d = (a - b) * rc[i].invRange * gain;
            if (abs(d) > abs(best)) { best = d; }
        }
        return best;
    }

    // Thick screen-constant border highlight for gated / flagged cells, legible at every zoom level.
    float3 fg_applyCellHighlightAccent(float3 color,
                                       texture2d<uint, access::read> maskTex,
                                       uint2 px, uint id, bool match,
                                       float scale, uint W, uint H,
                                       uint emphasis, uint accentKind) {
        if (emphasis == 2u && !match) {
            color *= 0.32;
        }
        if (!match || id == 0u) {
            return color;
        }
        float3 accent = (accentKind == 1u)
            ? float3(1.0, 0.76, 0.14)   // vivid warm amber-gold for Flagged cells
            : float3(0.22, 0.96, 0.62); // vivid emerald-mint for Gated cells
        float borderPx = (emphasis == 2u) ? 3.0 : ((emphasis == 1u) ? 2.2 : 1.4);
        uint thickStep = max(1u, uint(round(borderPx / max(scale, 0.04))));
        bool isThickBorder = fg_isBorderStep(maskTex, px, id, W, H, thickStep);
        if (isThickBorder) {
            float borderMix = (emphasis == 2u) ? 0.98 : ((emphasis == 1u) ? 0.94 : 0.86);
            color = mix(color, accent, borderMix);
        } else {
            float fillMix = (emphasis == 2u) ? 0.22 : ((emphasis == 1u) ? 0.24 : 0.12);
            color = mix(color, accent, fillMix);
        }
        return color;
    }

    // Uniform block (buffer 0):
    // u[4] = (compareMode 0 off / 1 wipe / 2 difference / 3 anaglyph / 4 partnerOverlay, wipeFragX, diffGain, selectedCellID)
    // u[5] = (signalFilterOn, maskTextureLive, partnerChannelMask, maskRenderStyle)
    // Textures: 0..11 primary channels, 12 label mask A (r32Uint), 13..24 partner channels,
    //           25 label mask B (r32Uint), 26 registration_error_um heatmap (r32Float).
    // Buffer 2: 65536-bit matching-cell bitmap for the active signal-profile filter.
    // Buffer 3: SpatialOverlayUniform (includes 3x3 inverse-nudge matrix & partner overlay settings).
    // Buffer 4: Partner ChannelUniform[12] (independent B/W, tint, LUT, visibility, opacity for multi-channel partner).
    // Buffer 5: ThresholdOverlayUniform (live GPU interactive threshold preview).
    // Texture 27: 256x24 RGBA8 custom Fiji .lut atlas (rows 0..11 primary, rows 12..23 partner).
    // Texture 28: RGBA8 premultiplied live multi-layer / custom-tinted mask overlay (maskMode == 3).
    // Texture 29: r8Unorm compact polygon/freehand ROI interior mask bounded to th.roiBounds (roiShapeType == 2).
    // Texture 30: rg32Float dense live TPS / bUnwarpJ warp displacement field mapping fixed -> moving pixel coords.
    fragment float4 fg_fragment(VOut in [[stage_in]],
                                constant float4 *u [[buffer(0)]],
                                constant ChannelUniform *ch [[buffer(1)]],
                                constant uint *matchBits [[buffer(2)]],
                                constant SpatialOverlayUniform &sp [[buffer(3)]],
                                constant ChannelUniform *pch [[buffer(4)]],
                                constant ThresholdOverlayUniform &th [[buffer(5)]],
                                constant ResidualChannelUniform *resCh [[buffer(6)]],
                                array<texture2d<uint, access::read>, 12> tex [[texture(0)]],
                                texture2d<uint, access::read> maskTex [[texture(12)]],
                                array<texture2d<uint, access::read>, 12> ptex [[texture(13)]],
                                texture2d<uint, access::read> maskBTex [[texture(25)]],
                                texture2d<float, access::read> errorTex [[texture(26)]],
                                texture2d<float, access::read> lutAtlas [[texture(27)]],
                                texture2d<float, access::read> multiMaskTex [[texture(28)]],
                                texture2d<float, access::read> roiMaskTex [[texture(29)]],
                                texture2d<float, access::sample> partnerWarpFieldTex [[texture(30)]]) {
        float2 frag = in.position.xy - u[3].xy;
        float scale = u[1].x;
        float2 img = (frag - u[0].zw) / scale;
        float W = u[2].x;
        float H = u[2].y;
        bool grid = u[1].w > 0.5;
        uint compareMode = uint(u[4].x + 0.5);
        float wipeX = u[4].y;
        float diffGain = u[4].z;
        uint selectedID = sp.selectedCellID32 > 0u ? sp.selectedCellID32 : uint(u[4].w + 0.5);
        bool filterOn = u[5].x > 0.5;
        bool hasMask = u[5].y > 0.5;
        uint partnerMask = uint(u[5].z + 0.5);
        uint maskStyle = uint(u[5].w + 0.5);

        if (img.x < 0.0 || img.y < 0.0 || img.x >= W || img.y >= H) {
            // Optical graphite surround #0D0D0E with a barely-there checker and a hairline frame.
            float3 base = float3(0.0510, 0.0510, 0.0549);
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
        uint borderStep = borders ? 1u : max(1u, uint(floor(1.0 / max(scale, 0.05))));

        // Standalone label mask: Glasbey-style cells with crisp bright 1-px borders on obsidian (always LOD 0).
        if (maskMode == 2u) {
            uint id = maskTex.read(px).r;
            float3 c = float3(0.0431, 0.0549, 0.0745);
            if (id != 0u) {
                float3 col = labelColor(id);
                c = (borders && fg_isBorder(maskTex, px, id, iW, iH)) ? mix(col, float3(1.0), 0.35) : col * 0.78;
                if (filterOn) {
                    bool match = (id < sp.filterBitCount) && (((matchBits[id >> 5u] >> (id & 31u)) & 1u) != 0u);
                    if (!match) { c *= 0.22; }
                }
            }
            if (selectedID > 0u && hasMask) { c = fg_cellHalo(c, maskTex, img, px, selectedID, scale, iW, iH); }
            return float4(fg_pixelGrid(c, img, scale, grid), 1.0);
        }

        // Zoomed out: read the pre-filtered mip level matching the footprint (no aliasing / shimmer).
        uint lod = 0u;
        if (scale < 0.85) {
            lod = uint(clamp(floor(log2(1.0 / scale)), 0.0, 15.0));
        }

        int n = int(u[1].y);
        int only = int(floor(u[3].z + 0.5));
        uint tileSource = uint(u[3].w + 0.5);
        bool clipOverlay = u[1].z > 0.5;
        uint clipKind = 0u;
        uint fullMask = 4095u;
        float3 color;

        bool usePartnerOwn = sp.partnerUseOwnUniforms != 0u;
        uint partnerLutRow = usePartnerOwn ? 12u : 0u;
        int partnerN = usePartnerOwn ? int(sp.partnerChannelCount) : n;
        constant ChannelUniform *parCh = usePartnerOwn ? pch : ch;
        uint pW = (usePartnerOwn && sp.partnerWidth > 0u) ? sp.partnerWidth : iW;
        uint pH = (usePartnerOwn && sp.partnerHeight > 0u) ? sp.partnerHeight : iH;
        uint pLod = lod;
        if (usePartnerOwn) {
            float pScale;
            if (sp.partnerWarpFieldOn != 0u) {
                pScale = scale * min(W / max(1.0, float(pW)), H / max(1.0, float(pH)));
            } else {
                float jac = max(length(sp.partnerNudgeRow0.xy), length(sp.partnerNudgeRow1.xy));
                pScale = scale / max(0.05, jac);
            }
            pLod = (pScale < 0.85) ? uint(clamp(floor(log2(1.0 / pScale)), 0.0, 15.0)) : 0u;
        }
        bool isPartnerWarp = ((compareMode != 0u || tileSource != 0u) && usePartnerOwn && sp.partnerWarpFieldOn != 0u);
        float2 pImg = ((compareMode != 0u || tileSource != 0u) && usePartnerOwn)
            ? fg_nudgePartnerCoord(img, sp, partnerWarpFieldTex, W, H)
            : img;

        if (tileSource == 1u) {
            // Cross-Modality Split Grid: dedicated Partner / Confocal channel (or partner composite) tile!
            color = fg_composite_partner(ptex, parCh, partnerN, only, pImg, pLod, partnerMask, pW, pH, only < 0 ? usePartnerOwn : false, lutAtlas, partnerLutRow, isPartnerWarp);
        } else if (tileSource == 2u) {
            // Cross-Modality Split Grid: Merged Primary + Partner Composite tile!
            float3 curRGB = fg_composite(tex, ch, n, -1, img, px, lod, fullMask, clipOverlay, clipKind, lutAtlas, 0u);
            float3 parRGB = fg_composite_partner(ptex, parCh, partnerN, -1, pImg, pLod, partnerMask, pW, pH, usePartnerOwn, lutAtlas, partnerLutRow, isPartnerWarp);
            bool primaryInverted = fg_isPrimaryInvertedPaper(ch, n, -1, fullMask);
            color = fg_blendPartnerOverlay(curRGB, parRGB, sp.partnerOverlayAlpha, primaryInverted);
        } else if (compareMode == 2u) {
            if (usePartnerOwn) {
                bool anyMatched = false;
                float d = fg_signedResidualExternal(tex, ptex, ch, resCh, n, only, img, px, lod, pImg, pLod, pW, pH, isPartnerWarp, partnerMask, diffGain, anyMatched);
                // Strictly match HeadlessExporter: disjoint wavelengths yield exact neutral obsidian (0.0 residual),
                // never subtracting mismatched fluorophores via display RGB luminance.
                color = fg_diverge(anyMatched ? d : 0.0);
            } else {
                float d = fg_signedResidual(tex, ptex, ch, n, only, img, px, lod, partnerMask, diffGain);
                color = fg_diverge(d);
            }
        } else if (compareMode == 3u) {
            // Cyan (primary) vs Magenta (partner) Anaglyph: aligned features read pure white/gray!
            uint ignoredClip = 0u;
            float3 curRGB = fg_composite(tex, ch, n, only, img, px, lod, fullMask, false, ignoredClip, lutAtlas, 0u);
            float3 parRGB = usePartnerOwn
                ? fg_composite_partner(ptex, parCh, partnerN, -1, pImg, pLod, partnerMask, pW, pH, true, lutAtlas, 12u, isPartnerWarp)
                : fg_composite(ptex, ch, n, only, img, px, lod, partnerMask, false, ignoredClip, lutAtlas, 0u);
            float lumCur = clamp(max(max(curRGB.r, curRGB.g), curRGB.b), 0.0, 1.0);
            float lumPar = clamp(max(max(parRGB.r, parRGB.g), parRGB.b), 0.0, 1.0);
            color = float3(lumPar, lumCur, max(lumCur, lumPar));
        } else if (compareMode == 5u) {
            // Spacebar full-frame Partner blink with independent partner contrast windowing & GPU nudge/warp.
            color = fg_composite_partner(ptex, parCh, partnerN, -1, pImg, pLod, partnerMask, pW, pH, usePartnerOwn, lutAtlas, partnerLutRow, isPartnerWarp);
        } else if (compareMode == 4u) {
            // Multi-channel Partner Composite Overlay (e.g. Dragonfly 405/488/561/637 on top of Xenium).
            float3 curRGB = fg_composite(tex, ch, n, only, img, px, lod, fullMask, clipOverlay, clipKind, lutAtlas, 0u);
            float3 parRGB = fg_composite_partner(ptex, parCh, partnerN, -1, pImg, pLod, partnerMask, pW, pH, usePartnerOwn, lutAtlas, partnerLutRow, isPartnerWarp);
            bool primaryInverted = fg_isPrimaryInvertedPaper(ch, n, only, fullMask);
            color = fg_blendPartnerOverlay(curRGB, parRGB, sp.partnerOverlayAlpha, primaryInverted);
        } else if (compareMode == 1u && in.position.x < wipeX) {
            if (usePartnerOwn) {
                color = fg_composite_partner(ptex, parCh, partnerN, -1, pImg, pLod, partnerMask, pW, pH, true, lutAtlas, 12u, isPartnerWarp);
            } else {
                color = fg_composite(ptex, ch, n, only, img, px, lod, partnerMask, clipOverlay, clipKind, lutAtlas, 0u);
            }
        } else {
            color = fg_composite(tex, ch, n, only, img, px, lod, fullMask, clipOverlay, clipKind, lutAtlas, 0u);
        }

        // Optional spatially resolved Registration Error Heatmap (r32Float µm) on Composite / Merged tiles.
        if (sp.showErrorHeatmap != 0u && only < 0 && tileSource != 1u) {
            float2 normUV = float2((img.x + 0.5) / max(1.0, W), (img.y + 0.5) / max(1.0, H));
            float errUm = fg_sampleErrorMap(errorTex, normUV);
            if (errUm < 0.0) {
                // Unresolved / uncalibrated region: subtle diagonal hatch tint.
                float hatch = fmod(floor((frag.x + frag.y) / 6.0), 2.0);
                float3 unres = mix(float3(0.24, 0.16, 0.34), float3(0.42, 0.24, 0.54), hatch);
                color = mix(color, unres, clamp(sp.errorHeatmapOpacity * 0.75, 0.0, 0.75));
            } else {
                float et = clamp(errUm / max(0.05, sp.errorScaleMaxUm), 0.0, 1.0);
                float3 heat = fg_fire(et);
                float alpha = clamp(sp.errorHeatmapOpacity, 0.0, 0.95) * smoothstep(0.01, 0.12, et);
                color = mix(color, heat, alpha);
            }
        }

        // Dual-Mask Bleed-Through & Disagreement overlay (Mask A Cyan outline, Mask B Gold outline, disagreement fill)
        // rendered on Composite / Merged tiles (and full-frame single view).
        if (sp.dualMaskMode == 1u && hasMask && only < 0 && tileSource != 1u) {
            uint idA = maskTex.read(px).r;
            uint idB = maskBTex.read(px).r;
            float k = clamp(maskOpacity, 0.0, 1.0);
            const float3 cyanA = float3(0.34, 0.71, 0.83);
            const float3 goldB = float3(1.00, 0.82, 0.22);
            const float3 disagreeFill = float3(1.00, 0.28, 0.52);
            bool bA = (idA > 0u) && fg_isBorderStep(maskTex, px, idA, iW, iH, borderStep);
            bool bB = (idB > 0u) && fg_isBorderStep(maskBTex, px, idB, iW, iH, borderStep);
            if (idA > 0u && idB == 0u) {
                color = mix(color, cyanA, 0.22 * k);
            } else if (idA == 0u && idB > 0u) {
                color = mix(color, goldB, 0.22 * k);
            } else if (idA > 0u && idB > 0u && idA != idB) {
                color = mix(color, disagreeFill, 0.16 * k);
            }
            if (bA && bB) {
                color = mix(color, float3(1.0, 0.96, 0.80), clamp(0.95 * k, 0.0, 1.0));
            } else if (bA) {
                color = mix(color, cyanA, clamp(0.92 * k, 0.0, 1.0));
            } else if (bB) {
                color = mix(color, goldB, clamp(0.92 * k, 0.0, 1.0));
            }
        } else if (maskMode == 3u) {
            // Live multi-layer / custom-tinted mask composite (premultiplied RGBA8 baked at k=1.0,
            // scaled linearly on GPU by maskOpacity for zero-rebuild 120 FPS opacity scrubbing).
            uint mw = multiMaskTex.get_width();
            uint mh = multiMaskTex.get_height();
            if (mw > 0u && mh > 0u) {
                uint2 mpx = uint2(min(floor(img * float2(float(mw), float(mh)) / float2(max(1.0, W), max(1.0, H))),
                                      float2(float(mw - 1u), float(mh - 1u))));
                float k = clamp(maskOpacity, 0.0, 1.0);
                uint hlID = 0u;
                bool hlMatch = false;
                if (filterOn && hasMask) {
                    hlID = maskTex.read(px).r;
                    hlMatch = (hlID > 0u && hlID < sp.filterBitCount) && (((matchBits[hlID >> 5u] >> (hlID & 31u)) & 1u) != 0u);
                    if (!hlMatch) { k *= (sp.cellHighlightEmphasis == 2u ? 0.12 : 0.18); }
                }
                float4 ov = multiMaskTex.read(mpx) * k;
                color = clamp(ov.rgb + color * (1.0 - ov.a), 0.0, 1.0);
                if (filterOn && hasMask) {
                    color = fg_applyCellHighlightAccent(color, maskTex, px, hlID, hlMatch, scale, iW, iH, sp.cellHighlightEmphasis, sp.cellHighlightAccent);
                }
            }
        } else {
            // Single-mask Cellpose / UInt32 overlay on fluorescence:
            // maskStyle: 0 = Outline + Fill (default), 1 = Outlines Only, 2 = Solid Fill.
            if (maskMode == 1u && hasMask) {
                uint id = maskTex.read(px).r;
                if (id > 0u) {
                    float3 col = labelColor(id);
                    float baseOp = clamp(maskOpacity, 0.0, 1.0);
                    float k = baseOp;
                    if (filterOn) {
                        bool match = (id < sp.filterBitCount) && (((matchBits[id >> 5u] >> (id & 31u)) & 1u) != 0u);
                        if (!match) {
                            k *= 0.2;
                            baseOp *= 0.2;
                        }
                    }
                    bool isEdge = (maskStyle == 1u)
                        ? fg_isBorderStep(maskTex, px, id, iW, iH, borderStep)
                        : (borders && fg_isBorder(maskTex, px, id, iW, iH));
                    if (maskStyle == 1u) {
                        if (isEdge) {
                            color = mix(color, col, clamp(0.90 * k, 0.0, 1.0));
                        }
                    } else if (maskStyle == 2u) {
                        if (isEdge) {
                            color = mix(color, mix(col, float3(1.0), 0.30), clamp(0.95 * k, 0.0, 1.0));
                        } else {
                            color = mix(color, col, clamp(0.52 * baseOp, 0.0, 0.90));
                        }
                    } else {
                        if (isEdge) {
                            color = mix(color, col, clamp(0.90 * k, 0.0, 1.0));
                        } else {
                            color = mix(color, col, clamp(0.14 * k, 0.0, 1.0));
                        }
                    }
                }
            }
            if (filterOn && hasMask) {
                uint hlID = maskTex.read(px).r;
                bool hlMatch = (hlID > 0u && hlID < sp.filterBitCount) && (((matchBits[hlID >> 5u] >> (hlID & 31u)) & 1u) != 0u);
                color = fg_applyCellHighlightAccent(color, maskTex, px, hlID, hlMatch, scale, iW, iH, sp.cellHighlightEmphasis, sp.cellHighlightAccent);
            }
        }

        if (selectedID > 0u && hasMask) { color = fg_cellHalo(color, maskTex, img, px, selectedID, scale, iW, iH); }

        // Live GPU Interactive Thresholding preview (Red fill / Over-Under / Cyan boundary outline).
        // Honors active ROI/Crop scope (Rect, exact Oval ellipse, or Polygon/Freehand mask texture) and never leaks onto Partner tiles!
        if (th.enabled != 0u && tileSource != 1u && compareMode != 2u && compareMode != 5u && !(compareMode == 1u && in.position.x < wipeX) && int(th.channelIndex) < n && (only < 0 || only == int(th.channelIndex))) {
            bool hasROI = (th.roiBounds.z > th.roiBounds.x && th.roiBounds.w > th.roiBounds.y);
            bool inROI = true;
            if (hasROI) {
                float2 pc = float2(px) + 0.5;
                bool inBBox = (pc.x >= th.roiBounds.x && pc.x <= th.roiBounds.z && pc.y >= th.roiBounds.y && pc.y <= th.roiBounds.w);
                if (!inBBox) {
                    inROI = false;
                } else if (th.roiShapeType == 1u) {
                    float2 center = 0.5 * (th.roiBounds.xy + th.roiBounds.zw);
                    float2 radii = max(float2(0.5), 0.5 * (th.roiBounds.zw - th.roiBounds.xy));
                    float2 rel = (pc - center) / radii;
                    inROI = dot(rel, rel) <= 1.0;
                } else if (th.roiShapeType == 2u) {
                    float2 span = max(float2(1.0), th.roiBounds.zw - th.roiBounds.xy);
                    float2 uv = (pc - th.roiBounds.xy) / span;
                    uint mw = roiMaskTex.get_width();
                    uint mh = roiMaskTex.get_height();
                    uint2 mpx = uint2(clamp(floor(uv * float2(float(mw), float(mh))),
                                            float2(0.0),
                                            float2(float(max(mw, 1u) - 1u), float(max(mh, 1u) - 1u))));
                    inROI = roiMaskTex.read(mpx).r > 0.5;
                }
            }
            if (inROI) {
                uint tc = min(th.channelIndex, 11u);
                float rawV = float(tex[tc].read(px).r);
                float op = clamp(th.opacity, 0.05, 0.95);
                if (th.mode == 1u) {
                    if (rawV < th.lower) {
                        color = mix(color, float3(0.14, 0.44, 1.0), op * 0.72);
                    } else if (rawV > th.upper) {
                        color = mix(color, float3(1.0, 0.22, 0.18), op * 0.85);
                    }
                } else if (rawV >= th.lower && rawV <= th.upper) {
                    if (th.mode == 2u) {
                        bool edge = false;
                        if (px.x > 0u) { float nv = float(tex[tc].read(uint2(px.x - 1u, px.y)).r); if (nv < th.lower || nv > th.upper) edge = true; }
                        if (!edge && px.x + 1u < iW) { float nv = float(tex[tc].read(uint2(px.x + 1u, px.y)).r); if (nv < th.lower || nv > th.upper) edge = true; }
                        if (!edge && px.y > 0u) { float nv = float(tex[tc].read(uint2(px.x, px.y - 1u)).r); if (nv < th.lower || nv > th.upper) edge = true; }
                        if (!edge && px.y + 1u < iH) { float nv = float(tex[tc].read(uint2(px.x, px.y + 1u)).r); if (nv < th.lower || nv > th.upper) edge = true; }
                        color = mix(color, float3(0.10, 0.94, 0.96), edge ? min(1.0, op * 1.45) : op * 0.18);
                    } else {
                        color = mix(color, float3(1.0, 0.22, 0.24), op);
                    }
                }
            }
        }

        if (clipOverlay && clipKind != 0u && compareMode != 2u && compareMode != 3u && compareMode != 5u) {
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

    // ---- GPU-Instanced Spatial Transcript Point Cloud (millions of 32-byte SpatialPointGPU records at 60 fps) ----

    vertex PointVOut fg_point_vertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     const device SpatialPointGPU *points [[buffer(0)]],
                                     constant PointCloudUniform &pu [[buffer(1)]],
                                     constant uint *geneMask [[buffer(2)]],
                                     const device float4 *genePalette [[buffer(3)]]) {
        PointVOut out;
        out.position = float4(2.0, 2.0, 2.0, 1.0);
        out.uv = float2(0.0);
        out.color = float4(0.0);
        out.flags = 0u;

        SpatialPointGPU p = points[iid];
        uint gid = uint(p.geneId);
        uint wordIdx = gid >> 5u;
        if (wordIdx >= pu.geneBitmaskWords) { return out; }
        if (((geneMask[wordIdx] >> (gid & 31u)) & 1u) == 0u) { return out; }
        if (uint(p.qv100) < pu.minQV100) { return out; }
        if (uint(p.stability1000) < pu.minStability1000 || uint(p.stability1000) > pu.maxStability1000) { return out; }
        bool reassigned = ((uint(p.flags) & 1u) != 0u);
        if (pu.onlyReassigned != 0u && !reassigned) { return out; }
        if (pu.filterFlagsMask != 0u && ((uint(p.flags) & pu.filterFlagsMask) != pu.filterFlagsMask)) { return out; }

        float tileW = max(1.0, pu.viewportOriginScale.x);
        float tileH = max(1.0, pu.viewportOriginScale.y);
        float2 origin = pu.viewportOriginScale.zw;
        float scale = pu.scaleAndRadius.x;
        float radius = max(0.9, pu.scaleAndRadius.y);
        float opacity = clamp(pu.scaleAndRadius.z, 0.05, 1.0);
        uint colorMode = uint(pu.scaleAndRadius.w + 0.5);

        float2 screen = float2(p.x, p.y) * scale + origin;
        if (screen.x < -radius || screen.y < -radius || screen.x > tileW + radius || screen.y > tileH + radius) {
            return out;
        }

        float2 quad = float2((vid & 1u) != 0u ? 1.0 : -1.0, (vid & 2u) != 0u ? 1.0 : -1.0);
        float2 posPx = screen + quad * radius;
        float2 ndc = float2((posPx.x / tileW) * 2.0 - 1.0, 1.0 - (posPx.y / tileH) * 2.0);

        float3 rgb;
        if (colorMode == 1u) {
            rgb = fg_stabilityTraffic(float(p.stability1000) / 1000.0);
        } else if (colorMode == 2u) {
            if (!reassigned) {
                if (p.cellA == 0u && p.cellB == 0u) {
                    rgb = float3(0.55, 0.60, 0.68);   // unassigned in both
                } else {
                    rgb = float3(0.20, 0.86, 0.56);   // invariant assignment
                }
            } else if (p.cellA > 0u && p.cellB > 0u) {
                rgb = float3(1.00, 0.76, 0.18);       // switched cell A -> B
            } else {
                rgb = float3(1.00, 0.24, 0.24);       // gained / lost cell ownership
            }
        } else if (colorMode == 3u) {
            rgb = fg_viridis(float(p.stability1000) / 1000.0);
        } else {
            rgb = (gid < pu.genePaletteCount) ? genePalette[gid].rgb : labelColor(gid + 1u);
        }

        out.position = float4(ndc, 0.0, 1.0);
        out.uv = quad;
        out.color = float4(rgb, opacity);
        out.flags = uint(p.flags);
        return out;
    }

    fragment float4 fg_point_fragment(PointVOut in [[stage_in]]) {
        float r = length(in.uv);
        if (r > 1.0) { discard_fragment(); }
        float edgeAlpha = 1.0 - smoothstep(0.76, 1.0, r);
        float3 col = in.color.rgb;
        if ((in.flags & 4u) != 0u) {
            // Vertical Z-conflict transcript: crisp ring highlight so stacked-nucleus conflicts pop out.
            if (r < 0.40) { return float4(0.06, 0.08, 0.11, in.color.a * 0.65); }
            if (r > 0.74) { col = mix(col, float3(1.0), 0.35); }
        } else if (r > 0.66) {
            col *= 0.45; // subtle dark rim so bright dots remain legible over bright DAPI
        }
        return float4(col, in.color.a * edgeAlpha);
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

/// Swift mirror of the MSL `SpatialOverlayUniform` (exact 112-byte stride, 16-byte aligned).
struct SpatialOverlayUniform {
    var dualMaskMode: UInt32 = 0
    var showErrorHeatmap: UInt32 = 0
    var errorHeatmapOpacity: Float = 0.48
    var errorScaleMaxUm: Float = 2.0
    var selectedCellID32: UInt32 = 0
    var partnerChannelCount: UInt32 = 0
    var partnerOverlayAlpha: Float = 0.85
    var partnerUseOwnUniforms: UInt32 = 0
    var partnerNudgeRow0: SIMD4<Float> = SIMD4<Float>(1, 0, 0, 0)
    var partnerNudgeRow1: SIMD4<Float> = SIMD4<Float>(0, 1, 0, 0)
    var partnerNudgeRow2: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 0)
    var partnerWidth: UInt32 = 0
    var partnerHeight: UInt32 = 0
    var partnerWarpFieldOn: UInt32 = 0
    var filterBitCount: UInt32 = 65536
    var cellHighlightEmphasis: UInt32 = 1
    var cellHighlightAccent: UInt32 = 0
    var cellHighlightPad0: UInt32 = 0
    var cellHighlightPad1: UInt32 = 0
}

/// Swift mirror of MSL `ResidualChannelUniform` (32-byte stride, buffer 6).
struct ResidualChannelUniform {
    var partnerIndex: Int32 = -1
    var curScale: Float = 1
    var curOffset: Float = 0
    var parScale: Float = 1
    var parOffset: Float = 0
    var invRange: Float = 1
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
}

/// Swift mirror of the MSL `ThresholdOverlayUniform` (48-byte stride, 16-byte aligned).
struct ThresholdOverlayUniform {
    var enabled: UInt32 = 0
    var channelIndex: UInt32 = 0
    var mode: UInt32 = 0
    var opacity: Float = 0.55
    var lower: Float = 0
    var upper: Float = 65535
    var roiShapeType: UInt32 = 0
    var pad1: UInt32 = 0
    var roiBounds: SIMD4<Float> = .zero
}

/// Swift mirror of the MSL `PointCloudUniform` (64-byte stride).
struct PointCloudUniform {
    var viewportOriginScale: SIMD4<Float> = .zero
    var scaleAndRadius: SIMD4<Float> = .zero
    var minQV100: UInt32 = 0
    var minStability1000: UInt32 = 0
    var maxStability1000: UInt32 = 1000
    var onlyReassigned: UInt32 = 0
    var geneBitmaskWords: UInt32 = 2048
    var genePaletteCount: UInt32 = 0
    var filterFlagsMask: UInt32 = 0
    var pad0: UInt32 = 0
}

/// What the uploaded 2D mask texture currently holds (Z/T scrubbing never re-uploads an unchanged mask).
private struct MaskIdentity: Equatable {
    let url: URL?
    let sourceLayerID: UUID?
    let activeLayerID: UUID?
    let maskLayerVersion: Int
    let width: Int
    let height: Int
    let cellCount: Int
    let isLabelMask: Bool
    let isDualOverlay: Bool
    let spatialGen: Int
}

fileprivate struct SendableMTLDevice: @unchecked Sendable {
    let device: MTLDevice
}

/// Compiled MSL compute + render PSOs shared by the main window, secondary windows, QuickView HUD, and offscreen self-test.
struct CompositorPipelines: @unchecked Sendable {
    let library: MTLLibrary
    let mipMean: MTLComputePipelineState
    let mipMax: MTLComputePipelineState
    let pipeline: MTLRenderPipelineState
    let pointPipeline: MTLRenderPipelineState

    enum AsyncAcquireResult: Sendable {
        case ready(CompositorPipelines)
        case compiling
        case failed(String)
    }

    private struct CacheKey: Hashable, Sendable {
        let deviceRegistryID: UInt64
        let pixelFormatRaw: UInt
    }

    private final class CacheStore: @unchecked Sendable {
        enum RequestAction {
            case ready(CompositorPipelines)
            case waiting
            case launchCompile
            case failed(String)
        }

        private let condition = NSCondition()
        private var entries: [CacheKey: CompositorPipelines] = [:]
        private var inFlight: Set<CacheKey> = []
        private var attemptedPrewarmKeys: Set<CacheKey> = []
        private var waiters: [CacheKey: [@Sendable () -> Void]] = [:]
        private var failedErrors: [CacheKey: String] = [:]

        func get(_ key: CacheKey) -> CompositorPipelines? {
            condition.lock()
            defer { condition.unlock() }
            return entries[key]
        }

        func beginPrewarmIfNeeded(_ key: CacheKey) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            if entries[key] != nil || inFlight.contains(key) || attemptedPrewarmKeys.contains(key) {
                return false
            }
            attemptedPrewarmKeys.insert(key)
            inFlight.insert(key)
            return true
        }

        func requestAsync(
            _ key: CacheKey,
            registerWaiter: Bool,
            onReady: @escaping @Sendable () -> Void
        ) -> RequestAction {
            condition.lock()
            defer { condition.unlock() }
            if let hit = entries[key] {
                return .ready(hit)
            }
            if inFlight.contains(key) {
                if registerWaiter {
                    waiters[key, default: []].append(onReady)
                }
                return .waiting
            }
            if let err = failedErrors[key] {
                return .failed(err)
            }
            inFlight.insert(key)
            attemptedPrewarmKeys.insert(key)
            if registerWaiter {
                waiters[key, default: []].append(onReady)
            }
            return .launchCompile
        }

        func acquireOrClaim(_ key: CacheKey) -> CompositorPipelines? {
            condition.lock()
            defer { condition.unlock() }
            while true {
                if let hit = entries[key] {
                    return hit
                }
                if !inFlight.contains(key) {
                    inFlight.insert(key)
                    return nil
                }
                condition.wait()
            }
        }

        func finish(_ key: CacheKey, result: CompositorPipelines?, error: (any Error)? = nil) {
            condition.lock()
            if let result {
                entries[key] = result
                failedErrors.removeValue(forKey: key)
                attemptedPrewarmKeys.insert(key)
            } else if let error {
                failedErrors[key] = error.localizedDescription
            }
            inFlight.remove(key)
            let callbacks = waiters.removeValue(forKey: key) ?? []
            condition.broadcast()
            condition.unlock()
            for callback in callbacks {
                callback()
            }
        }
    }

    private static let cacheStore = CacheStore()

    static func cachedIfReady(device: MTLDevice, pixelFormat: MTLPixelFormat) -> CompositorPipelines? {
        let key = CacheKey(deviceRegistryID: device.registryID, pixelFormatRaw: pixelFormat.rawValue)
        return cacheStore.get(key)
    }

    static func make(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) throws -> CompositorPipelines {
        let library = try device.makeLibrary(source: CompositorShader.source, options: nil)
        guard let mean = library.makeFunction(name: "fg_mip_mean"),
              let max = library.makeFunction(name: "fg_mip_max") else {
            throw FieldglassError.exportFailed("Metal: mip kernels missing from the compositor library")
        }
        let mipMean = try device.makeComputePipelineState(function: mean)
        let mipMax = try device.makeComputePipelineState(function: max)

        let desc = MTLRenderPipelineDescriptor()
        desc.label = "Fieldglass r16Uint+r32Uint compositor"
        desc.vertexFunction = library.makeFunction(name: "fg_vertex")
        desc.fragmentFunction = library.makeFunction(name: "fg_fragment")
        desc.colorAttachments[0].pixelFormat = pixelFormat
        let pipeline = try device.makeRenderPipelineState(descriptor: desc)

        let pDesc = MTLRenderPipelineDescriptor()
        pDesc.label = "Fieldglass instanced transcript point cloud"
        pDesc.vertexFunction = library.makeFunction(name: "fg_point_vertex")
        pDesc.fragmentFunction = library.makeFunction(name: "fg_point_fragment")
        pDesc.colorAttachments[0].pixelFormat = pixelFormat
        pDesc.colorAttachments[0].isBlendingEnabled = true
        pDesc.colorAttachments[0].rgbBlendOperation = .add
        pDesc.colorAttachments[0].alphaBlendOperation = .add
        pDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        pDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        pDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        pDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let pointPipeline = try device.makeRenderPipelineState(descriptor: pDesc)

        return CompositorPipelines(
            library: library,
            mipMean: mipMean,
            mipMax: mipMax,
            pipeline: pipeline,
            pointPipeline: pointPipeline
        )
    }

    static func cachedOrMake(device: MTLDevice, pixelFormat: MTLPixelFormat) throws -> CompositorPipelines {
        let key = CacheKey(deviceRegistryID: device.registryID, pixelFormatRaw: pixelFormat.rawValue)
        if let hit = cacheStore.acquireOrClaim(key) { return hit }
        var built: CompositorPipelines? = nil
        var compileError: (any Error)? = nil
        defer { cacheStore.finish(key, result: built, error: compileError) }
        do {
            let compiled = try make(device: device, pixelFormat: pixelFormat)
            built = compiled
            return compiled
        } catch {
            compileError = error
            throw error
        }
    }

    /// Non-blocking shader acquisition: returns `.ready` immediately when cached, or registers a one-shot
    /// completion callback and ensures off-main compilation is running without ever stalling `@MainActor`.
    static func requestAsync(
        device: MTLDevice,
        pixelFormat: MTLPixelFormat,
        registerWaiter: Bool,
        onReady: @escaping @Sendable () -> Void
    ) -> AsyncAcquireResult {
        let key = CacheKey(deviceRegistryID: device.registryID, pixelFormatRaw: pixelFormat.rawValue)
        switch cacheStore.requestAsync(key, registerWaiter: registerWaiter, onReady: onReady) {
        case .ready(let hit):
            return .ready(hit)
        case .waiting:
            return .compiling
        case .failed(let message):
            return .failed(message)
        case .launchCompile:
            let deviceBox = SendableMTLDevice(device: device)
            Task.detached(priority: .userInitiated) {
                var built: CompositorPipelines? = nil
                var compileError: (any Error)? = nil
                defer { cacheStore.finish(key, result: built, error: compileError) }
                do {
                    built = try CompositorPipelines.make(device: deviceBox.device, pixelFormat: pixelFormat)
                } catch {
                    compileError = error
                }
            }
            return .compiling
        }
    }

    /// Pre-compiles the ~780-line MSL library and all compute + render PSOs off `@MainActor` on launch.
    static func prewarmAsync(device explicitDevice: MTLDevice? = nil, pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        guard let device = explicitDevice ?? MTLCreateSystemDefaultDevice() else { return }
        let key = CacheKey(deviceRegistryID: device.registryID, pixelFormatRaw: pixelFormat.rawValue)
        guard cacheStore.beginPrewarmIfNeeded(key) else { return }
        let deviceBox = SendableMTLDevice(device: device)
        Task.detached(priority: .userInitiated) {
            var built: CompositorPipelines? = nil
            var compileError: (any Error)? = nil
            defer { cacheStore.finish(key, result: built, error: compileError) }
            do {
                built = try CompositorPipelines.make(device: deviceBox.device, pixelFormat: pixelFormat)
            } catch {
                compileError = error
            }
        }
    }
}

@MainActor
final class MetalCompositor {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pixelFormat: MTLPixelFormat
    private var pipelines: CompositorPipelines?
    private let placeholder: MTLTexture
    private let placeholderU32: MTLTexture
    private let placeholderF32: MTLTexture
    private let placeholderRG32F: MTLTexture
    private let placeholderRGBA8: MTLTexture
    private let placeholderR8White: MTLTexture

    private var correctedTextures: [MTLTexture?] = []
    private var rawTextures: [MTLTexture?] = []
    /// Mask A texture (`.r32Uint`, supporting >65,535 cells).
    private var maskTexture: MTLTexture?
    /// Optional Mask B texture (`.r32Uint`) for live Dual-Mask Bleed-Through & Disagreement overlay.
    private var maskBTexture: MTLTexture?
    /// Optional premultiplied RGBA8 composite of multiple visible / custom-tinted mask layers.
    private var multiMaskTexture: MTLTexture?
    private var multiMaskKey: MultiMaskKey?
    /// Reusable scratch buffer for zero-allocation UInt16 -> UInt32 mask texture upload.
    private var maskUploadScratchU32: [UInt32] = []
    private var maskIdentity: MaskIdentity?
    private var uploadedSpatialMaskGen = -1
    /// Optional spatially resolved Registration Error Heatmap (`.r32Float` µm).
    private var errorMapTexture: MTLTexture?
    /// GPU-instanced transcript point cloud buffer (`SpatialPointGPU` 32B records, zero-copy uploaded from mapped `.fgpts`).
    private var pointBuffer: MTLBuffer?
    private var pointCount: Int = 0
    private var geneMaskBuffer: MTLBuffer
    private var genePaletteBuffer: MTLBuffer?
    private var genePaletteCount: UInt32 = 0
    private var uploadedSpatialGen = -1
    private var uploadedGeneFilterGen = -1

    private var uploadedGeneration = -1
    private var uploadedEnhanceGen = -1
    private var uploadedEnhanceActive = false
    private var rawUploadedGeneration = -1
    private var mipModeIsMax = false
    /// Partner-stage textures (texture 13…24), only alive while a compare mode or cross-modality split grid is active.
    private var partnerTextures: [MTLTexture?] = []
    private var partnerKey: PartnerKey?
    /// Live GPU TPS / bUnwarpJ dense warp field texture (`rg32Float`, texture 30), re-uploaded only on generation bump.
    private var partnerWarpFieldTexture: MTLTexture?
    private var uploadedWarpFieldGen = -1
    /// Dynamic matching-cell bitmap for scatter gating & signal-profile filtering (buffer 2; >= 65536 bits).
    private var filterBuffer: MTLBuffer
    private var filterBitCount: UInt32 = 65536
    private var filterKey: String?
    /// 256×24 RGBA8 1D lookup-table atlas for native Fiji `.lut` rendering (`texture(27)`):
    /// rows `0..<12` = primary channels, rows `12..<24` = partner channels.
    private var lutAtlasTexture: MTLTexture
    private var uploadedLUTSignature: [String] = []
    /// Compact `.r8Unorm` ROI interior mask for polygon/freehand threshold clipping (`texture(29)`).
    private var thresholdROIMaskTexture: MTLTexture?
    private var thresholdROIMaskKey: ThresholdROIMaskKey?
    private var thresholdROIMaskBounds: SIMD4<Float> = .zero

    private struct ThresholdROIMaskKey: Equatable {
        let roiID: UUID
        let roiType: ImageJROI.ShapeType
        let points: [CGPoint]
        let imageWidth: Int
        let imageHeight: Int
    }

    private struct PartnerKey: Equatable {
        let isExternal: Bool
        let compare: Int
        let texture: Int
        let raw: Bool
        let externalChannelIDs: [UUID]
        let externalWidth: Int
        let externalHeight: Int
        let allowMipmaps: Bool
    }

    private struct MultiMaskLayerKey: Equatable {
        let id: UUID
        let objectCount: Int
        let excludedCount: Int
        let colorARGB: UInt32
        let urlPath: String?
        let classSignature: Int
    }

    private struct MultiMaskKey: Equatable {
        let maskLayerVersion: Int
        let width: Int
        let height: Int
        let style: Int
        let layers: [MultiMaskLayerKey]
    }

    private struct ChannelUploadKey: Equatable, Sendable {
        let textureGeneration: Int
        let enhanceGeneration: Int
        let useEnhanced: Bool
        let allowMipmaps: Bool
    }

    private struct ChannelUploadResult: @unchecked Sendable {
        let textures: [MTLTexture?]
        let allUploaded: Bool
    }

    private final class UploadTokenGate: @unchecked Sendable {
        private let lock = NSLock()
        private var current: UInt64 = 0

        @discardableResult
        func advance() -> UInt64 {
            lock.withLock {
                current &+= 1
                return current
            }
        }

        func isCurrent(_ token: UInt64) -> Bool {
            lock.withLock { current == token }
        }
    }

    /// Channels totaling > 16 MP (32 MB, e.g. > 2048×2048×4) upload off `@MainActor` on a serial queue
    /// in interactive mode; standard 1k–2k 4-channel FOVs and the 1024×1024×4 Sample Dataset upload synchronously
    /// in a few milliseconds on frame 0 with zero blank/stale frame bounce.
    private static let asyncChannelUploadPixelThreshold = 16_000_000
    private let channelUploadQueue = DispatchQueue(label: "com.fieldglass.metal.channelUpload", qos: .userInitiated)
    private let channelUploadGate = UploadTokenGate()
    private var inFlightChannelUploadKey: ChannelUploadKey?
    private var failedChannelUploadKey: ChannelUploadKey?
    private var uploadedSourceKey: String?
    private var waitingForPipelineRedraw = false

    static var isDeterministicSelfTestMode: Bool {
        if AppDelegate.shared?.isRunningSelfTest == true { return true }
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--gui-self-test") || args.contains("--capture-design-audit")
    }

    init(device: MTLDevice, pixelFormat: MTLPixelFormat, deferCompileIfUnwarmed: Bool = false) throws {
        self.device = device
        self.pixelFormat = pixelFormat
        guard let queue = device.makeCommandQueue() else {
            throw FieldglassError.exportFailed("Metal: could not create command queue")
        }
        self.queue = queue

        if let ready = CompositorPipelines.cachedIfReady(device: device, pixelFormat: pixelFormat) {
            self.pipelines = ready
        } else if deferCompileIfUnwarmed {
            self.pipelines = nil
            CompositorPipelines.prewarmAsync(device: device, pixelFormat: pixelFormat)
        } else {
            self.pipelines = try CompositorPipelines.cachedOrMake(device: device, pixelFormat: pixelFormat)
        }

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: 1, height: 1, mipmapped: false)
        td.usage = .shaderRead
        guard let ph = device.makeTexture(descriptor: td) else {
            throw FieldglassError.exportFailed("Metal: could not allocate placeholder texture")
        }
        var zero16: UInt16 = 0
        ph.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero16, bytesPerRow: 2)
        placeholder = ph

        let td32 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Uint, width: 1, height: 1, mipmapped: false)
        td32.usage = .shaderRead
        guard let ph32 = device.makeTexture(descriptor: td32) else {
            throw FieldglassError.exportFailed("Metal: could not allocate r32Uint placeholder texture")
        }
        var zero32: UInt32 = 0
        ph32.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero32, bytesPerRow: 4)
        placeholderU32 = ph32

        let tdf32 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        tdf32.usage = .shaderRead
        guard let phf32 = device.makeTexture(descriptor: tdf32) else {
            throw FieldglassError.exportFailed("Metal: could not allocate r32Float placeholder texture")
        }
        var zeroF: Float = 0
        phf32.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroF, bytesPerRow: 4)
        placeholderF32 = phf32

        let tdRG32F = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: 1, height: 1, mipmapped: false)
        tdRG32F.usage = .shaderRead
        guard let phRG32F = device.makeTexture(descriptor: tdRG32F) else {
            throw FieldglassError.exportFailed("Metal: could not allocate rg32Float placeholder texture")
        }
        var zeroRG: [Float] = [0, 0]
        phRG32F.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroRG, bytesPerRow: 8)
        placeholderRG32F = phRG32F

        let tdRGBA = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        tdRGBA.usage = .shaderRead
        guard let phRGBA = device.makeTexture(descriptor: tdRGBA) else {
            throw FieldglassError.exportFailed("Metal: could not allocate rgba8 placeholder texture")
        }
        var zeroRGBA: [UInt8] = [0, 0, 0, 0]
        phRGBA.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroRGBA, bytesPerRow: 4)
        placeholderRGBA8 = phRGBA

        let tdR8 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        tdR8.usage = .shaderRead
        guard let phR8 = device.makeTexture(descriptor: tdR8) else {
            throw FieldglassError.exportFailed("Metal: could not allocate r8Unorm placeholder texture")
        }
        var whiteR8: UInt8 = 255
        phR8.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &whiteR8, bytesPerRow: 1)
        placeholderR8White = phR8

        guard let fb = device.makeBuffer(length: 8192, options: .storageModeShared),
              let gb = device.makeBuffer(length: 8192, options: .storageModeShared) else {
            throw FieldglassError.exportFailed("Metal: could not allocate filter buffers")
        }
        memset(fb.contents(), 0, 8192)
        memset(gb.contents(), 0xFF, 8192)
        filterBuffer = fb
        geneMaskBuffer = gb

        guard let lutTex = Self.makeLUTAtlasTexture(device: device) else {
            throw FieldglassError.exportFailed("Metal: could not allocate 256×24 LUT atlas texture")
        }
        lutAtlasTexture = lutTex
    }

    private static func makeLUTAtlasTexture(device: MTLDevice, resolvedLUTs: [FijiLUT?] = []) -> MTLTexture? {
        let rows = AppModel.maxChannels * 2
        let lutDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 256, height: rows, mipmapped: false
        )
        lutDesc.usage = .shaderRead
        lutDesc.storageMode = .shared
        guard let lutTex = device.makeTexture(descriptor: lutDesc) else { return nil }
        var atlasBytes = [UInt8](repeating: 255, count: 256 * rows * 4)
        for row in 0..<rows {
            if row < resolvedLUTs.count, let lut = resolvedLUTs[row], lut.rgba256.count >= 256 * 4 {
                let rowStart = row * 256 * 4
                atlasBytes.replaceSubrange(rowStart..<(rowStart + 256 * 4), with: lut.rgba256.prefix(256 * 4))
            } else {
                for x in 0..<256 {
                    let off = (row * 256 + x) * 4
                    atlasBytes[off + 0] = UInt8(x)
                    atlasBytes[off + 1] = UInt8(x)
                    atlasBytes[off + 2] = UInt8(x)
                    atlasBytes[off + 3] = 255
                }
            }
        }
        atlasBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            lutTex.replace(
                region: MTLRegionMake2D(0, 0, 256, rows),
                mipmapLevel: 0, withBytes: base, bytesPerRow: 256 * 4
            )
        }
        return lutTex
    }

    /// Drops every GPU texture and point buffer immediately (window closed / new image opening): zero stale pixels remain.
    func purge() {
        channelUploadGate.advance()
        inFlightChannelUploadKey = nil
        failedChannelUploadKey = nil
        uploadedSourceKey = nil
        correctedTextures = []
        rawTextures = []
        maskTexture = nil
        maskBTexture = nil
        multiMaskTexture = nil
        multiMaskKey = nil
        maskUploadScratchU32.removeAll(keepingCapacity: false)
        thresholdROIMaskTexture = nil
        thresholdROIMaskKey = nil
        thresholdROIMaskBounds = .zero
        maskIdentity = nil
        errorMapTexture = nil
        pointBuffer = nil
        pointCount = 0
        genePaletteBuffer = nil
        genePaletteCount = 0
        partnerTextures = []
        partnerKey = nil
        partnerWarpFieldTexture = nil
        uploadedWarpFieldGen = -1
        uploadedGeneration = -1
        uploadedEnhanceGen = -1
        uploadedEnhanceActive = false
        rawUploadedGeneration = -1
        uploadedSpatialGen = -1
        uploadedSpatialMaskGen = -1
        uploadedGeneFilterGen = -1
        if filterKey != nil {
            if let (freshBuf, freshBitCount) = makeFreshFilterBuffer(maxCellID: 65535) {
                filterBuffer = freshBuf
                filterBitCount = freshBitCount
            }
            filterKey = nil
        }
    }

    var hasLiveTextures: Bool {
        !correctedTextures.isEmpty || !rawTextures.isEmpty || maskTexture != nil || maskBTexture != nil
            || !partnerTextures.isEmpty || errorMapTexture != nil || pointBuffer != nil
    }

    // MARK: Uploads

    /// Checks `device.recommendedMaxWorkingSetSize` and current GPU allocations so 12-channel huge stacks
    /// gracefully skip mipmaps instead of triggering memory pressure / jetsam.
    private func shouldAllocateMipmaps(width: Int, height: Int, channelCount: Int) -> Bool {
        let workingSet = device.recommendedMaxWorkingSetSize > 0 ? device.recommendedMaxWorkingSetSize : 4_000_000_000
        let singlePlaneBytes = UInt64(max(1, width)) * UInt64(max(1, height)) * 2
        let estimatedWithMips = UInt64(max(1, channelCount)) * ((singlePlaneBytes * 4) / 3)
        let currentAlloc = UInt64(max(0, device.currentAllocatedSize))
        if estimatedWithMips > workingSet / 2 { return false }
        if currentAlloc + estimatedWithMips > (workingSet * 7) / 10 { return false }
        return true
    }

    /// Allocates and uploads `plane` into a Metal `.r16Uint` texture (thread-safe when `existing == nil`).
    /// Falls back cleanly to `mipmapped = false` if a huge mipmapped allocation fails.
    nonisolated private static func makeAndUploadTexture(
        device: MTLDevice,
        plane: TIFFPlane,
        reusing existing: MTLTexture?,
        mipmapped: Bool
    ) -> MTLTexture? {
        let w = plane.width
        let h = plane.height
        guard w > 0, h > 0, w <= AppModel.maxTextureDimension, h <= AppModel.maxTextureDimension,
              plane.pixels.count >= w * h else { return nil }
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
            if tex == nil && wantsLevels {
                let fallback = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: w, height: h, mipmapped: false)
                fallback.usage = .shaderRead
                fallback.storageMode = device.hasUnifiedMemory ? .shared : .managed
                tex = device.makeTexture(descriptor: fallback)
            }
        }
        guard let tex else { return nil }
        plane.pixels.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 2)
        }
        return tex
    }

    /// Uploads `plane` into `existing` when the size matches (no reallocation), else allocates a new texture.
    /// Falls back cleanly to `mipmapped = false` if a huge mipmapped allocation fails.
    private func upload(_ plane: TIFFPlane, reusing existing: MTLTexture?, mipmapped: Bool) -> MTLTexture? {
        Self.makeAndUploadTexture(device: device, plane: plane, reusing: existing, mipmapped: mipmapped)
    }

    /// Uploads a 32-bit `MaskPlane` into an `.r32Uint` texture (supports >65,535 cells cleanly).
    private func uploadMaskUInt32(_ mask: MaskPlane, reusing existing: MTLTexture?) -> MTLTexture? {
        let w = mask.width
        let h = mask.height
        guard w > 0, h > 0, mask.labels.count >= w * h else { return nil }
        var tex = existing
        if let t = tex, t.width != w || t.height != h || t.pixelFormat != .r32Uint {
            tex = nil
        }
        if tex == nil {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Uint, width: w, height: h, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            tex = device.makeTexture(descriptor: td)
        }
        guard let tex else { return nil }
        mask.labels.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
        }
        return tex
    }

    /// Promotes a legacy 16-bit `TIFFPlane` label mask directly into an `.r32Uint` texture via a reusable scratch buffer
    /// (zero unique-label rescan and zero per-upload 32 MB allocation).
    private func uploadMaskFromUInt16(_ plane: TIFFPlane, reusing existing: MTLTexture?) -> MTLTexture? {
        let w = plane.width
        let h = plane.height
        let count = w * h
        guard w > 0, h > 0, plane.pixels.count >= count else { return nil }
        var tex = existing
        if let t = tex, t.width != w || t.height != h || t.pixelFormat != .r32Uint {
            tex = nil
        }
        if tex == nil {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Uint, width: w, height: h, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            tex = device.makeTexture(descriptor: td)
        }
        guard let tex else { return nil }
        if maskUploadScratchU32.count < count {
            maskUploadScratchU32 = [UInt32](repeating: 0, count: count)
        }
        plane.pixels.withUnsafeBufferPointer { srcBuf in
            maskUploadScratchU32.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                for i in 0..<count {
                    dst[i] = UInt32(src[i])
                }
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: dst, bytesPerRow: w * 4)
            }
        }
        return tex
    }

    /// Uploads a dense `WarpDisplacementField` (`gridWidth × gridHeight` `(mx, my)` float pairs) into an `.rg32Float` texture.
    private func uploadWarpField(_ field: WarpDisplacementField, reusing existing: MTLTexture?) -> MTLTexture? {
        let w = field.gridWidth
        let h = field.gridHeight
        guard w >= 2, h >= 2, field.packedRG32.count >= w * h * 2 else { return nil }
        var tex = existing
        if let t = tex, t.width != w || t.height != h || t.pixelFormat != .rg32Float {
            tex = nil
        }
        if tex == nil {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: w, height: h, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            tex = device.makeTexture(descriptor: td)
        }
        guard let tex else { return nil }
        field.packedRG32.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 8)
        }
        return tex
    }

    /// Uploads a float32 `SpatialErrorMap` (`registration_error_um.f32bin`) into an `.r32Float` texture.
    private func uploadErrorMap(_ errorMap: SpatialErrorMap, reusing existing: MTLTexture?) -> MTLTexture? {
        let w = errorMap.width
        let h = errorMap.height
        guard w > 0, h > 0, errorMap.valuesUm.count >= w * h else { return nil }
        var tex = existing
        if let t = tex, t.width != w || t.height != h || t.pixelFormat != .r32Float {
            tex = nil
        }
        if tex == nil {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            tex = device.makeTexture(descriptor: td)
        }
        guard let tex else { return nil }
        errorMap.valuesUm.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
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

    private func ensurePipelines(
        model: AppModel,
        view: MTKView? = nil,
        allowBlocking: Bool
    ) -> CompositorPipelines? {
        if let pipelines { return pipelines }
        if let ready = CompositorPipelines.cachedIfReady(device: device, pixelFormat: pixelFormat) {
            pipelines = ready
            waitingForPipelineRedraw = false
            return ready
        }
        if !allowBlocking {
            let result = CompositorPipelines.requestAsync(
                device: device,
                pixelFormat: pixelFormat,
                registerWaiter: !waitingForPipelineRedraw
            ) { [weak self, weak view, weak model] in
                Task { @MainActor [weak self, weak view, weak model] in
                    guard let self else { return }
                    self.waitingForPipelineRedraw = false
                    if let ready = CompositorPipelines.cachedIfReady(device: self.device, pixelFormat: self.pixelFormat) {
                        self.pipelines = ready
                    }
                    if let cv = view as? CompositorMTKView {
                        cv.requestMetalRedraw(immediate: true)
                    } else if let view {
                        view.needsDisplay = true
                        view.layer?.setNeedsDisplay()
                    }
                    model?.requestRedraw()
                }
            }
            switch result {
            case .ready(let built):
                pipelines = built
                waitingForPipelineRedraw = false
                return built
            case .compiling:
                waitingForPipelineRedraw = true
                return nil
            case .failed(let message):
                waitingForPipelineRedraw = false
                if model.errorMessage == nil {
                    model.errorMessage = "Metal compositor shader failed to compile: \(message)"
                }
                return nil
            }
        }
        do {
            let built = try CompositorPipelines.cachedOrMake(device: device, pixelFormat: pixelFormat)
            pipelines = built
            waitingForPipelineRedraw = false
            return built
        } catch {
            if model.errorMessage == nil {
                model.errorMessage = "Metal compositor shader failed to compile: \(error.localizedDescription)"
            }
            return nil
        }
    }

    private static func bundleSourceKey(for bundle: ChannelBundle) -> String {
        let geometry = "\(bundle.width)x\(bundle.height)x\(bundle.channels.count)"
        if bundle.dipsStages.count > 1 {
            // Canonical FOV/geometry identity shared across Raw / Uncorrected / Corrected / Denoised
            // stages of the exact same FOV so >4 MP stage toggles keep prior pixels bound during async
            // upload instead of flashing blank, while switching to a different FOV clears immediately.
            let stageFamilyPaths = Set(
                bundle.dipsStages.flatMap { stage in
                    stage.urls.map { $0.standardizedFileURL.path }
                }
            )
            if !stageFamilyPaths.isEmpty {
                return "fov-stages://\(geometry)/" + stageFamilyPaths.sorted().joined(separator: "\u{0}")
            }
        }
        if !bundle.sourceURLs.isEmpty {
            return "src://\(geometry)/" + bundle.sourceURLs
                .map { $0.standardizedFileURL.path }
                .joined(separator: "\u{0}")
        }
        if let firstChannelURL = bundle.channels.first?.plane.url {
            return "ch0://\(geometry)/" + firstChannelURL.standardizedFileURL.path
        }
        return "memory://\(geometry)/\(bundle.sourceDirectory.standardizedFileURL.path)/\(bundle.title)"
    }

    /// Clears any latched channel-upload failure state and forces a fresh upload attempt on the next draw.
    func retryFailedChannelUpload(view: MTKView? = nil, model: AppModel? = nil) {
        channelUploadGate.advance()
        inFlightChannelUploadKey = nil
        failedChannelUploadKey = nil
        uploadedGeneration = -1
        uploadedEnhanceGen = -1
        if let view {
            view.needsDisplay = true
        }
        model?.requestRedraw()
    }

    /// Uploads corrected planes once per bundle (off `@MainActor` for large >4 MP images in interactive mode,
    /// synchronously for small images / self-test / offscreen snapshots), raw planes lazily while raw blink is on,
    /// and masks/partners only when their own keys change. Mips are generated on the GPU in a command buffer
    /// committed before the frame's render pass.
    private func syncTextures(
        _ model: AppModel,
        _ bundle: ChannelBundle,
        pipelines: CompositorPipelines,
        view: MTKView? = nil,
        allowAsyncUpload: Bool = false
    ) {
        // When Clip is on, build the peak-preserving max mip pyramid so saturated / >= W pixels
        // never get averaged away at zoomed-out Fit scale.
        let peak = model.peakPreservingMip || model.showClipOverlay
        let channels = Array(bundle.channels.prefix(AppModel.maxChannels))
        let allowMipmaps = shouldAllocateMipmaps(width: bundle.width, height: bundle.height, channelCount: channels.count)
        var needMips: [MTLTexture] = []

        let useEnhanced = model.enhanceConfig.isActive
            && !model.showRaw
            && !model.enhanceBeforeAfterHold
            && !model.thresholdEnabled
            && !model.showClipOverlay
            && !model.enhancedPlanesByChannel.isEmpty

        if uploadedGeneration != model.textureGeneration
            || uploadedEnhanceGen != model.enhanceTextureGeneration
            || uploadedEnhanceActive != useEnhanced {
            if !allowMipmaps {
                // Free inactive auxiliary textures before allocating a large multi-channel stack.
                if !model.showRaw { rawTextures = [] }
                if model.gpuCompareCode == 0 && !(model.splitGrid && model.hasExternalPartnerChannels) {
                    partnerTextures = []
                    partnerKey = nil
                }
            }
            let generationChanged = (uploadedGeneration != model.textureGeneration)
            let targetSourceKey = Self.bundleSourceKey(for: bundle)
            let sourcePlanes: [TIFFPlane] = channels.enumerated().map { i, ch in
                guard useEnhanced,
                      let enh = model.enhancedPlanesByChannel[i],
                      enh.width == ch.plane.width,
                      enh.height == ch.plane.height else {
                    return ch.plane
                }
                return enh
            }
            let totalPixels = sourcePlanes.reduce(0) { $0 + ($1.width * $1.height) }
            let shouldUploadAsync = allowAsyncUpload
                && !Self.isDeterministicSelfTestMode
                && totalPixels > Self.asyncChannelUploadPixelThreshold
            let targetKey = ChannelUploadKey(
                textureGeneration: model.textureGeneration,
                enhanceGeneration: model.enhanceTextureGeneration,
                useEnhanced: useEnhanced,
                allowMipmaps: allowMipmaps
            )
            if failedChannelUploadKey != targetKey {
                failedChannelUploadKey = nil
            }

            if shouldUploadAsync {
                if inFlightChannelUploadKey != targetKey && failedChannelUploadKey != targetKey {
                    // Switching to a different source file clears stale FOV pixels immediately even when
                    // dimensions & channel count match; only Z/T slices within the same source file keep
                    // existing textures bound during async upload.
                    let sameSourceFile = (uploadedSourceKey != nil && uploadedSourceKey == targetSourceKey)
                    let existingMatchesShape = sameSourceFile
                        && correctedTextures.count == sourcePlanes.count
                        && correctedTextures.allSatisfy { tex in
                            guard let tex else { return true }
                            return tex.width == bundle.width && tex.height == bundle.height
                        }
                    if !existingMatchesShape {
                        correctedTextures = []
                        uploadedSourceKey = nil
                    }
                    if generationChanged {
                        rawUploadedGeneration = -1
                        if !model.showRaw { rawTextures = [] }
                    }
                    inFlightChannelUploadKey = targetKey
                    let token = channelUploadGate.advance()
                    let gate = channelUploadGate
                    let deviceBox = SendableMTLDevice(device: device)
                    let targetTextureGen = model.textureGeneration
                    let targetEnhanceGen = model.enhanceTextureGeneration
                    let bundleTitle = bundle.title
                    let bundleW = bundle.width
                    let bundleH = bundle.height

                    channelUploadQueue.async { [weak self, weak view, weak model] in
                        guard gate.isCurrent(token) else { return }
                        var next: [MTLTexture?] = []
                        next.reserveCapacity(sourcePlanes.count)
                        var allUploaded = true
                        for sourcePlane in sourcePlanes {
                            guard gate.isCurrent(token) else { return }
                            let hasValidPixels = sourcePlane.width > 0
                                && sourcePlane.height > 0
                                && sourcePlane.pixels.count >= sourcePlane.width * sourcePlane.height
                            let tex = Self.makeAndUploadTexture(
                                device: deviceBox.device,
                                plane: sourcePlane,
                                reusing: nil,
                                mipmapped: allowMipmaps
                            )
                            if hasValidPixels && tex == nil {
                                allUploaded = false
                            }
                            next.append(tex)
                        }
                        guard gate.isCurrent(token) else { return }
                        let result = ChannelUploadResult(textures: next, allUploaded: allUploaded)
                        Task { @MainActor [weak self, weak view, weak model] in
                            guard let self, gate.isCurrent(token) else { return }
                            self.inFlightChannelUploadKey = nil
                            // Guard against stale async completion landing after a new bundle/generation arrived.
                            if let model {
                                guard let liveBundle = model.bundle,
                                      model.textureGeneration == targetTextureGen,
                                      Self.bundleSourceKey(for: liveBundle) == targetSourceKey else {
                                    return
                                }
                            }
                            if result.allUploaded {
                                self.correctedTextures = result.textures
                                self.failedChannelUploadKey = nil
                                self.uploadedGeneration = targetTextureGen
                                self.uploadedEnhanceGen = targetEnhanceGen
                                self.uploadedEnhanceActive = useEnhanced
                                self.uploadedSourceKey = targetSourceKey
                                if let activePipelines = self.pipelines {
                                    let currentPeak = (model?.peakPreservingMip ?? false) || (model?.showClipOverlay ?? false)
                                    var mipsToBuild = result.textures.compactMap { $0 }.filter { $0.mipmapLevelCount > 1 }
                                    if self.mipModeIsMax != currentPeak {
                                        mipsToBuild.append(contentsOf: self.rawTextures.compactMap { $0 }.filter { $0.mipmapLevelCount > 1 })
                                        mipsToBuild.append(contentsOf: self.partnerTextures.compactMap { $0 }.filter { $0.mipmapLevelCount > 1 })
                                    }
                                    if !mipsToBuild.isEmpty, let cmd = self.queue.makeCommandBuffer() {
                                        cmd.label = "Fieldglass mip pyramid (async)"
                                        for tex in mipsToBuild {
                                            Self.encodeMips(tex, peak: currentPeak, pipelines: activePipelines, into: cmd)
                                        }
                                        cmd.commit()
                                    }
                                    self.mipModeIsMax = currentPeak
                                }
                                if let cv = view as? CompositorMTKView {
                                    cv.requestMetalRedraw(immediate: true)
                                } else if let view {
                                    view.needsDisplay = true
                                    view.layer?.setNeedsDisplay()
                                } else {
                                    model?.requestRedraw()
                                }
                            } else {
                                self.correctedTextures = []
                                self.failedChannelUploadKey = targetKey
                                self.uploadedGeneration = -1
                                self.uploadedEnhanceGen = -1
                                self.uploadedSourceKey = nil
                                if let model, model.errorMessage == nil {
                                    model.setError(
                                        "Metal GPU texture allocation failed for \(bundleTitle) (\(bundleW)×\(bundleH)). Close other images or reduce memory pressure, then click Retry.",
                                        actionTitle: "Retry"
                                    ) { [weak self, weak view, weak model] in
                                        model?.dismissError()
                                        self?.retryFailedChannelUpload(view: view, model: model)
                                    }
                                }
                                if let cv = view as? CompositorMTKView {
                                    cv.requestMetalRedraw(immediate: true)
                                } else if let view {
                                    view.needsDisplay = true
                                    view.layer?.setNeedsDisplay()
                                } else {
                                    model?.requestRedraw()
                                }
                            }
                        }
                    }
                }
            } else {
                // Cancel any superseded async upload when fulfilling synchronously.
                if inFlightChannelUploadKey != nil {
                    channelUploadGate.advance()
                    inFlightChannelUploadKey = nil
                }
                if failedChannelUploadKey != targetKey {
                    var next: [MTLTexture?] = []
                    var allUploaded = true
                    for sourcePlane in sourcePlanes {
                        let hasValidPixels = sourcePlane.width > 0
                            && sourcePlane.height > 0
                            && sourcePlane.pixels.count >= sourcePlane.width * sourcePlane.height
                        // Allocate fresh MTLTexture on generation/enhance change so CPU uploads never race an in-flight GPU scanout on .shared memory.
                        let tex = upload(sourcePlane, reusing: nil, mipmapped: allowMipmaps)
                        if hasValidPixels && tex == nil {
                            allUploaded = false
                        }
                        if let tex, tex.mipmapLevelCount > 1 { needMips.append(tex) }
                        next.append(tex)
                    }
                    if allUploaded {
                        correctedTextures = next
                        failedChannelUploadKey = nil
                        uploadedGeneration = model.textureGeneration
                        uploadedEnhanceGen = model.enhanceTextureGeneration
                        uploadedEnhanceActive = useEnhanced
                        uploadedSourceKey = targetSourceKey
                    } else {
                        correctedTextures = []
                        failedChannelUploadKey = targetKey
                        uploadedGeneration = -1
                        uploadedEnhanceGen = -1
                        uploadedSourceKey = nil
                        if model.errorMessage == nil {
                            model.setError(
                                "Metal GPU texture allocation failed for \(bundle.title) (\(bundle.width)×\(bundle.height)). Close other images or reduce memory pressure, then click Retry.",
                                actionTitle: "Retry"
                            ) { [weak self, weak view, weak model] in
                                model?.dismissError()
                                self?.retryFailedChannelUpload(view: view, model: model)
                            }
                        }
                    }
                    if generationChanged {
                        rawUploadedGeneration = -1
                        if !model.showRaw { rawTextures = [] } // raw planes upload lazily; never hold a stale bundle's raws
                    }
                    mipModeIsMax = peak
                }
            }
        } else {
            // Cancel any superseded async upload when live state reverted back to the already-uploaded
            // textures (e.g. toggling Enhance off mid-upload) so the stale upload never overwrites them.
            if inFlightChannelUploadKey != nil {
                channelUploadGate.advance()
                inFlightChannelUploadKey = nil
            }
            failedChannelUploadKey = nil
            if mipModeIsMax != peak {
                needMips.append(contentsOf: correctedTextures.compactMap { $0 }.filter { $0.mipmapLevelCount > 1 })
                needMips.append(contentsOf: rawTextures.compactMap { $0 }.filter { $0.mipmapLevelCount > 1 })
                needMips.append(contentsOf: partnerTextures.compactMap { $0 }.filter { $0.mipmapLevelCount > 1 })
                mipModeIsMax = peak
            }
        }

        // Primary label mask texture sync: respects active mask layer (Cellpose, Threshold, Clean, Merged,
        // Imported, or Spatial Mask A) so `spatialMaskA != nil` NEVER locks out other mask layers, and
        // `url == nil` layers with identical cell counts ALWAYS re-upload on layer switch / mutation.
        if model.showDualMaskOverlay,
           let mA = model.spatialMaskA,
           mA.width == bundle.width, mA.height == bundle.height {
            let id = MaskIdentity(
                url: mA.url,
                sourceLayerID: nil,
                activeLayerID: model.activeMaskLayerID,
                maskLayerVersion: model.maskLayerVersionToken,
                width: mA.width,
                height: mA.height,
                cellCount: mA.uniqueCellCount,
                isLabelMask: false,
                isDualOverlay: true,
                spatialGen: model.spatialMaskGeneration
            )
            if maskIdentity != id || maskTexture == nil {
                maskTexture = uploadMaskUInt32(mA, reusing: nil)
                maskIdentity = id
            }
        } else if let m32 = model.activeMask32Plane(for: bundle),
                  m32.width == bundle.width, m32.height == bundle.height {
            let id = MaskIdentity(
                url: m32.url,
                sourceLayerID: model.bundleMaskSourceLayerID,
                activeLayerID: model.activeMaskLayerID,
                maskLayerVersion: model.maskLayerVersionToken,
                width: m32.width,
                height: m32.height,
                cellCount: m32.uniqueCellCount,
                isLabelMask: false,
                isDualOverlay: false,
                spatialGen: model.spatialMaskGeneration
            )
            if maskIdentity != id || maskTexture == nil {
                maskTexture = uploadMaskUInt32(m32, reusing: nil)
                maskIdentity = id
            }
        } else if bundle.isLabelMask, let first = bundle.channels.first {
            let id = MaskIdentity(
                url: first.plane.url,
                sourceLayerID: model.bundleMaskSourceLayerID,
                activeLayerID: model.activeMaskLayerID,
                maskLayerVersion: model.maskLayerVersionToken,
                width: first.plane.width,
                height: first.plane.height,
                cellCount: bundle.maskCellCount,
                isLabelMask: true,
                isDualOverlay: false,
                spatialGen: model.textureGeneration
            )
            if maskIdentity != id || maskTexture == nil {
                maskTexture = uploadMaskFromUInt16(first.plane, reusing: nil)
                maskIdentity = id
            }
        } else if let mask = bundle.maskPlane, mask.width == bundle.width, mask.height == bundle.height {
            let id = MaskIdentity(
                url: bundle.maskURL,
                sourceLayerID: model.bundleMaskSourceLayerID,
                activeLayerID: model.activeMaskLayerID,
                maskLayerVersion: model.maskLayerVersionToken,
                width: mask.width,
                height: mask.height,
                cellCount: bundle.maskCellCount,
                isLabelMask: false,
                isDualOverlay: false,
                spatialGen: model.spatialMaskGeneration
            )
            if maskIdentity != id || maskTexture == nil {
                maskTexture = uploadMaskFromUInt16(mask, reusing: nil)
                maskIdentity = id
            }
        } else if maskTexture != nil || maskIdentity != nil {
            maskTexture = nil
            maskIdentity = nil
        }

        // Spatial companion 32-bit Mask B texture for Dual-Mask Bleed-Through overlay (identity-harmonized onto Mask A).
        if uploadedSpatialMaskGen != model.spatialMaskGeneration {
            if let mB = model.effectiveHarmonizedSpatialMaskB() ?? model.spatialMaskB,
               mB.width == bundle.width, mB.height == bundle.height {
                maskBTexture = uploadMaskUInt32(mB, reusing: nil)
            } else {
                maskBTexture = nil
            }
            uploadedSpatialMaskGen = model.spatialMaskGeneration
        }

        // Spatial companion error map, mapped FGPTS001 point cloud buffer & gene palette.
        if uploadedSpatialGen != model.spatialGeneration {
            if let errMap = model.activeErrorMap {
                errorMapTexture = uploadErrorMap(errMap, reusing: nil)
            } else {
                errorMapTexture = nil
            }

            if let mapped = model.spatialBundle?.points, mapped.pointCount > 0 {
                pointBuffer = mapped.withRawPointBytes { slice in
                    guard let base = slice.baseAddress, slice.count > 0 else { return nil }
                    return device.makeBuffer(bytes: base, length: slice.count, options: .storageModeShared)
                }
                pointCount = pointBuffer != nil ? mapped.pointCount : 0
            } else {
                pointBuffer = nil
                pointCount = 0
            }

            if let genes = model.spatialBundle?.genes, !genes.isEmpty {
                let maxID = Int(genes.map(\.id).max() ?? 0)
                let tableCount = max(1, maxID + 1)
                var palette = [SIMD4<Float>](repeating: SIMD4<Float>(0.35, 0.90, 0.72, 1.0), count: tableCount)
                for g in genes {
                    let c = g.rgbFloat
                    palette[Int(g.id)] = SIMD4<Float>(c.x, c.y, c.z, 1.0)
                }
                genePaletteBuffer = palette.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress, raw.count > 0 else { return nil }
                    return device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
                }
                genePaletteCount = UInt32(tableCount)
            } else {
                var fallback = SIMD4<Float>(0.35, 0.90, 0.72, 1.0)
                genePaletteBuffer = device.makeBuffer(bytes: &fallback, length: MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
                genePaletteCount = 0
            }
            uploadedSpatialGen = model.spatialGeneration
        }

        if uploadedGeneFilterGen != model.spatialGeneFilterGeneration {
            if let fresh = device.makeBuffer(length: 8192, options: .storageModeShared) {
                let bits = fresh.contents().bindMemory(to: UInt32.self, capacity: 2048)
                memset(bits, 0xFF, 8192)
                for hiddenID in model.spatialHiddenGeneIDs {
                    let idx = Int(hiddenID)
                    if idx >= 0 && (idx >> 5) < 2048 {
                        bits[idx >> 5] &= ~(UInt32(1) << UInt32(idx & 31))
                    }
                }
                geneMaskBuffer = fresh
                uploadedGeneFilterGen = model.spatialGeneFilterGeneration
            }
        }

        // Partner stage for W / D compare or Cross-Modality Split Grid: kept alive while either needs it, freed once idle.
        // External partners are keyed on their own channel identities + dimensions so stepping primary Z/T never re-uploads them.
        let wantsPartnerTextures = model.gpuCompareCode != 0 || (model.splitGrid && model.hasExternalPartnerChannels)
        if wantsPartnerTextures {
            let isExternal = (model.compareSource == .externalPartner)
            let key: PartnerKey = {
                if isExternal {
                    let cb = model.compareBundle
                    return PartnerKey(
                        isExternal: true,
                        compare: 0,
                        texture: 0,
                        raw: false,
                        externalChannelIDs: cb?.channels.prefix(AppModel.maxChannels).map(\.id) ?? [],
                        externalWidth: cb?.width ?? 0,
                        externalHeight: cb?.height ?? 0,
                        allowMipmaps: allowMipmaps
                    )
                }
                return PartnerKey(
                    isExternal: false,
                    compare: model.compareGeneration,
                    texture: model.textureGeneration,
                    raw: model.showRaw,
                    externalChannelIDs: [],
                    externalWidth: 0,
                    externalHeight: 0,
                    allowMipmaps: allowMipmaps
                )
            }()
            if key != partnerKey {
                let planes = model.partnerPlanes()
                var next: [MTLTexture?] = []
                for i in 0..<AppModel.maxChannels {
                    guard i < planes.count, let plane = planes[i],
                          (isExternal ? (plane.width > 0 && plane.height > 0) : (plane.width == bundle.width && plane.height == bundle.height)) else {
                        next.append(nil)
                        continue
                    }
                    let tex = upload(plane, reusing: nil, mipmapped: allowMipmaps)
                    if let tex, tex.mipmapLevelCount > 1 { needMips.append(tex) }
                    next.append(tex)
                }
                partnerTextures = next
                partnerKey = key
            }
        } else if !partnerTextures.isEmpty {
            partnerTextures = []
            partnerKey = nil
        }

        // Dense live GPU warp field (TPS / bUnwarpJ): upload only on generation change (zero per-frame overhead).
        if uploadedWarpFieldGen != model.warpFieldGeneration {
            if model.isPartnerWarpFieldActive, let field = model.activeWarpField {
                partnerWarpFieldTexture = uploadWarpField(field, reusing: nil)
            } else {
                partnerWarpFieldTexture = nil
            }
            uploadedWarpFieldGen = model.warpFieldGeneration
        }

        syncFilterBuffer(model)
        syncMultiMaskTexture(model, bundle)

        if model.showRaw, bundle.hasAnyRawSibling, rawUploadedGeneration != model.textureGeneration {
            var next: [MTLTexture?] = []
            for ch in channels {
                guard let raw = ch.rawPlane, raw.width == bundle.width, raw.height == bundle.height else {
                    next.append(nil)
                    continue
                }
                let tex = upload(raw, reusing: nil, mipmapped: allowMipmaps)
                if let tex, tex.mipmapLevelCount > 1 { needMips.append(tex) }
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

    private static func maskClassSignature(_ cellClasses: [UInt32: Int]) -> Int {
        guard !cellClasses.isEmpty else { return 0 }
        var xorAcc: UInt64 = 0
        var sumAcc: UInt64 = 0
        for (cid, cls) in cellClasses {
            let mixed = (UInt64(cid) &* 0x9E3779B97F4A7C15) ^ (UInt64(bitPattern: Int64(cls)) &* 0xBF58476D1CE4E5B9)
            xorAcc ^= mixed
            sumAcc &+= mixed
        }
        var h = UInt64(cellClasses.count) &* 0x94D049BB133111EB
        h ^= xorAcc
        h &*= 0x9E3779B97F4A7C15
        h ^= sumAcc
        return Int(truncatingIfNeeded: h)
    }

    /// Bakes a cached premultiplied RGBA8 texture compositing every visible mask layer in its chosen `colorARGB`
    /// at reference opacity (`k = 1.0`) and `maskRenderStyle`; live `maskOpacity` multiplies in `fg_fragment`
    /// so scrubbing mask opacity runs at 120 FPS with zero CPU rebuilds.
    private func syncMultiMaskTexture(_ model: AppModel, _ bundle: ChannelBundle) {
        guard model.usesMultiLayerMaskComposite else {
            if multiMaskTexture != nil || multiMaskKey != nil {
                multiMaskTexture = nil
                multiMaskKey = nil
            }
            return
        }
        let layers = model.visibleMaskLayersForLiveComposite
        let key = MultiMaskKey(
            maskLayerVersion: model.maskLayerVersionToken,
            width: bundle.width,
            height: bundle.height,
            style: model.maskRenderStyle,
            layers: layers.map {
                MultiMaskLayerKey(
                    id: $0.id,
                    objectCount: $0.objectCount,
                    excludedCount: $0.excludedCellIDs.count,
                    colorARGB: $0.colorARGB,
                    urlPath: $0.url?.path,
                    classSignature: Self.maskClassSignature($0.cellClasses)
                )
            }
        )
        guard key != multiMaskKey else { return }

        let srcW = bundle.width
        let srcH = bundle.height
        let maxEdge = 4096
        let scaleDown = max(srcW, srcH) > maxEdge ? Double(maxEdge) / Double(max(srcW, srcH)) : 1.0
        let dstW = max(1, Int((Double(srcW) * scaleDown).rounded()))
        let dstH = max(1, Int((Double(srcH) * scaleDown).rounded()))
        let is1to1 = (dstW == srcW && dstH == srcH)
        let dstCount = dstW * dstH
        let style = model.maskRenderStyle
        let outlinesOnly = (style == 1)

        var rgba = [UInt8](repeating: 0, count: dstCount * 4)

        let clsEdgeA: Float = 0.96
        let clsFillA: Float = outlinesOnly ? 0.18 : (style == 2 ? 0.52 : 0.24)
        let clsEdgeInvA: Float = 1.0 - clsEdgeA
        let clsFillInvA: Float = 1.0 - clsFillA

        if layers.count == 1 {
            // Fast direct-to-RGBA8 path for a single custom-tinted or class-tagged layer (skips 131 MB Float scratch allocation).
            let layer = layers[0]
            let eff32 = model.effectiveMask32Plane(for: layer)
            let tr = Float((layer.colorARGB >> 16) & 0xFF) / 255.0
            let tg = Float((layer.colorARGB >> 8) & 0xFF) / 255.0
            let tb = Float(layer.colorARGB & 0xFF) / 255.0
            let edgeR: Float = (style == 2) ? (tr * 0.75 + 0.25) : tr
            let edgeG: Float = (style == 2) ? (tg * 0.75 + 0.25) : tg
            let edgeB: Float = (style == 2) ? (tb * 0.75 + 0.25) : tb
            let edgeA: Float = (style == 1) ? 0.92 : (style == 2 ? 0.95 : 0.90)
            let fillA: Float = (style == 1) ? 0.0 : (style == 2 ? 0.50 : 0.14)

            let eR8 = UInt8(min(255, max(0, Int(edgeR * edgeA * 255.0 + 0.5))))
            let eG8 = UInt8(min(255, max(0, Int(edgeG * edgeA * 255.0 + 0.5))))
            let eB8 = UInt8(min(255, max(0, Int(edgeB * edgeA * 255.0 + 0.5))))
            let eA8 = UInt8(min(255, max(0, Int(edgeA * 255.0 + 0.5))))
            let fR8 = UInt8(min(255, max(0, Int(tr * fillA * 255.0 + 0.5))))
            let fG8 = UInt8(min(255, max(0, Int(tg * fillA * 255.0 + 0.5))))
            let fB8 = UInt8(min(255, max(0, Int(tb * fillA * 255.0 + 0.5))))
            let fA8 = UInt8(min(255, max(0, Int(fillA * 255.0 + 0.5))))

            let cellClasses = layer.cellClasses
            let hasClasses = !cellClasses.isEmpty
            var clsEdgeRGBA8 = [UInt8](repeating: 0, count: 9 * 4)
            var clsFillRGBA8 = [UInt8](repeating: 0, count: 9 * 4)
            let maxClassID: UInt32 = hasClasses ? (cellClasses.keys.max() ?? 0) : 0
            let useClassLUT = hasClasses && maxClassID <= 262_144
            var classLUT = [UInt8](repeating: 0, count: useClassLUT ? (Int(maxClassID) + 1) : 1)
            if hasClasses {
                for c in 1...8 {
                    let argb = CellCounterClassSummary.defaultColorARGB(forClass: c)
                    let cr = Float((argb >> 16) & 0xFF) / 255.0
                    let cg = Float((argb >> 8) & 0xFF) / 255.0
                    let cb = Float(argb & 0xFF) / 255.0
                    let ceR: Float = (style == 2) ? (cr * 0.75 + 0.25) : cr
                    let ceG: Float = (style == 2) ? (cg * 0.75 + 0.25) : cg
                    let ceB: Float = (style == 2) ? (cb * 0.75 + 0.25) : cb
                    let co = c * 4
                    clsEdgeRGBA8[co + 0] = UInt8(min(255, max(0, Int(ceR * clsEdgeA * 255.0 + 0.5))))
                    clsEdgeRGBA8[co + 1] = UInt8(min(255, max(0, Int(ceG * clsEdgeA * 255.0 + 0.5))))
                    clsEdgeRGBA8[co + 2] = UInt8(min(255, max(0, Int(ceB * clsEdgeA * 255.0 + 0.5))))
                    clsEdgeRGBA8[co + 3] = UInt8(min(255, max(0, Int(clsEdgeA * 255.0 + 0.5))))
                    clsFillRGBA8[co + 0] = UInt8(min(255, max(0, Int(cr * clsFillA * 255.0 + 0.5))))
                    clsFillRGBA8[co + 1] = UInt8(min(255, max(0, Int(cg * clsFillA * 255.0 + 0.5))))
                    clsFillRGBA8[co + 2] = UInt8(min(255, max(0, Int(cb * clsFillA * 255.0 + 0.5))))
                    clsFillRGBA8[co + 3] = UInt8(min(255, max(0, Int(clsFillA * 255.0 + 0.5))))
                }
                if useClassLUT {
                    for (cid, cls) in cellClasses where (1...8).contains(cls) {
                        classLUT[Int(cid)] = UInt8(cls)
                    }
                }
            }

            if let eff32, eff32.labels.count >= srcW * srcH {
                eff32.labels.withUnsafeBufferPointer { srcBuf in
                    rgba.withUnsafeMutableBufferPointer { dstBuf in
                        classLUT.withUnsafeBufferPointer { lutBuf in
                            clsEdgeRGBA8.withUnsafeBufferPointer { ceBuf in
                                clsFillRGBA8.withUnsafeBufferPointer { cfBuf in
                                    guard let labels = srcBuf.baseAddress,
                                          let out = dstBuf.baseAddress,
                                          let lutPtr = lutBuf.baseAddress,
                                          let cePtr = ceBuf.baseAddress,
                                          let cfPtr = cfBuf.baseAddress else { return }
                                    for dy in 0..<dstH {
                                        let sy = is1to1 ? dy : min(srcH - 1, (dy * srcH) / dstH)
                                        let srcRow = sy * srcW
                                        let dstRow = dy * dstW
                                        for dx in 0..<dstW {
                                            let sx = is1to1 ? dx : min(srcW - 1, (dx * srcW) / dstW)
                                            let idx = srcRow + sx
                                            let id = labels[idx]
                                            guard id > 0 else { continue }
                                            let cls: Int = {
                                                guard hasClasses else { return 0 }
                                                if useClassLUT {
                                                    return id <= maxClassID ? Int(lutPtr[Int(id)]) : 0
                                                }
                                                let v = cellClasses[id] ?? 0
                                                return (1...8).contains(v) ? v : 0
                                            }()
                                            let isEdge = (sx == 0 || labels[idx - 1] != id)
                                                || (sx + 1 >= srcW || labels[idx + 1] != id)
                                                || (sy == 0 || labels[idx - srcW] != id)
                                                || (sy + 1 >= srcH || labels[idx + srcW] != id)
                                            if cls == 0 && outlinesOnly && !isEdge { continue }
                                            let o = (dstRow + dx) * 4
                                            if cls > 0 {
                                                let co = cls * 4
                                                if isEdge {
                                                    out[o + 0] = cePtr[co + 0]; out[o + 1] = cePtr[co + 1]; out[o + 2] = cePtr[co + 2]; out[o + 3] = cePtr[co + 3]
                                                } else {
                                                    out[o + 0] = cfPtr[co + 0]; out[o + 1] = cfPtr[co + 1]; out[o + 2] = cfPtr[co + 2]; out[o + 3] = cfPtr[co + 3]
                                                }
                                            } else if isEdge {
                                                out[o + 0] = eR8; out[o + 1] = eG8; out[o + 2] = eB8; out[o + 3] = eA8
                                            } else {
                                                out[o + 0] = fR8; out[o + 1] = fG8; out[o + 2] = fB8; out[o + 3] = fA8
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                let pixels = layer.excludedCellIDs.isEmpty ? layer.plane.pixels : layer.effectivePlane().pixels
                if pixels.count >= srcW * srcH {
                    pixels.withUnsafeBufferPointer { srcBuf in
                        rgba.withUnsafeMutableBufferPointer { dstBuf in
                            classLUT.withUnsafeBufferPointer { lutBuf in
                                clsEdgeRGBA8.withUnsafeBufferPointer { ceBuf in
                                    clsFillRGBA8.withUnsafeBufferPointer { cfBuf in
                                        guard let px = srcBuf.baseAddress,
                                              let out = dstBuf.baseAddress,
                                              let lutPtr = lutBuf.baseAddress,
                                              let cePtr = ceBuf.baseAddress,
                                              let cfPtr = cfBuf.baseAddress else { return }
                                        for dy in 0..<dstH {
                                            let sy = is1to1 ? dy : min(srcH - 1, (dy * srcH) / dstH)
                                            let srcRow = sy * srcW
                                            let dstRow = dy * dstW
                                            for dx in 0..<dstW {
                                                let sx = is1to1 ? dx : min(srcW - 1, (dx * srcW) / dstW)
                                                let idx = srcRow + sx
                                                let id = px[idx]
                                                guard id > 0 else { continue }
                                                let id32 = UInt32(id)
                                                let cls: Int = {
                                                    guard hasClasses else { return 0 }
                                                    if useClassLUT {
                                                        return id32 <= maxClassID ? Int(lutPtr[Int(id32)]) : 0
                                                    }
                                                    let v = cellClasses[id32] ?? 0
                                                    return (1...8).contains(v) ? v : 0
                                                }()
                                                let isEdge = (sx == 0 || px[idx - 1] != id)
                                                    || (sx + 1 >= srcW || px[idx + 1] != id)
                                                    || (sy == 0 || px[idx - srcW] != id)
                                                    || (sy + 1 >= srcH || px[idx + srcW] != id)
                                                if cls == 0 && outlinesOnly && !isEdge { continue }
                                                let o = (dstRow + dx) * 4
                                                if cls > 0 {
                                                    let co = cls * 4
                                                    if isEdge {
                                                        out[o + 0] = cePtr[co + 0]; out[o + 1] = cePtr[co + 1]; out[o + 2] = cePtr[co + 2]; out[o + 3] = cePtr[co + 3]
                                                    } else {
                                                        out[o + 0] = cfPtr[co + 0]; out[o + 1] = cfPtr[co + 1]; out[o + 2] = cfPtr[co + 2]; out[o + 3] = cfPtr[co + 3]
                                                    }
                                                } else if isEdge {
                                                    out[o + 0] = eR8; out[o + 1] = eG8; out[o + 2] = eB8; out[o + 3] = eA8
                                                } else {
                                                    out[o + 0] = fR8; out[o + 1] = fG8; out[o + 2] = fB8; out[o + 3] = fA8
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else {
            var premulR = [Float](repeating: 0, count: dstCount)
            var premulG = [Float](repeating: 0, count: dstCount)
            var premulB = [Float](repeating: 0, count: dstCount)
            var alphaBuf = [Float](repeating: 0, count: dstCount)

            var clsEdgePR = [Float](repeating: 0, count: 9)
            var clsEdgePG = [Float](repeating: 0, count: 9)
            var clsEdgePB = [Float](repeating: 0, count: 9)
            var clsFillPR = [Float](repeating: 0, count: 9)
            var clsFillPG = [Float](repeating: 0, count: 9)
            var clsFillPB = [Float](repeating: 0, count: 9)
            for c in 1...8 {
                let argb = CellCounterClassSummary.defaultColorARGB(forClass: c)
                let cr = Float((argb >> 16) & 0xFF) / 255.0
                let cg = Float((argb >> 8) & 0xFF) / 255.0
                let cb = Float(argb & 0xFF) / 255.0
                let ceR: Float = (style == 2) ? (cr * 0.75 + 0.25) : cr
                let ceG: Float = (style == 2) ? (cg * 0.75 + 0.25) : cg
                let ceB: Float = (style == 2) ? (cb * 0.75 + 0.25) : cb
                clsEdgePR[c] = ceR * clsEdgeA
                clsEdgePG[c] = ceG * clsEdgeA
                clsEdgePB[c] = ceB * clsEdgeA
                clsFillPR[c] = cr * clsFillA
                clsFillPG[c] = cg * clsFillA
                clsFillPB[c] = cb * clsFillA
            }

            premulR.withUnsafeMutableBufferPointer { rBuf in
                premulG.withUnsafeMutableBufferPointer { gBuf in
                    premulB.withUnsafeMutableBufferPointer { bBuf in
                        alphaBuf.withUnsafeMutableBufferPointer { aBuf in
                            guard let pR = rBuf.baseAddress, let pG = gBuf.baseAddress,
                                  let pB = bBuf.baseAddress, let pA = aBuf.baseAddress else { return }

                            for layer in layers {
                                let eff32 = model.effectiveMask32Plane(for: layer)
                                let tr = Float((layer.colorARGB >> 16) & 0xFF) / 255.0
                                let tg = Float((layer.colorARGB >> 8) & 0xFF) / 255.0
                                let tb = Float(layer.colorARGB & 0xFF) / 255.0
                                let edgeR: Float = (style == 2) ? (tr * 0.75 + 0.25) : tr
                                let edgeG: Float = (style == 2) ? (tg * 0.75 + 0.25) : tg
                                let edgeB: Float = (style == 2) ? (tb * 0.75 + 0.25) : tb
                                let edgeA: Float = (style == 1) ? 0.92 : (style == 2 ? 0.95 : 0.90)
                                let fillA: Float = (style == 1) ? 0.0 : (style == 2 ? 0.50 : 0.14)
                                let edgePR = edgeR * edgeA
                                let edgePG = edgeG * edgeA
                                let edgePB = edgeB * edgeA
                                let edgeInvA = 1.0 - edgeA
                                let fillPR = tr * fillA
                                let fillPG = tg * fillA
                                let fillPB = tb * fillA
                                let fillInvA = 1.0 - fillA

                                let cellClasses = layer.cellClasses
                                let hasClasses = !cellClasses.isEmpty
                                let maxClassID: UInt32 = hasClasses ? (cellClasses.keys.max() ?? 0) : 0
                                let useClassLUT = hasClasses && maxClassID <= 262_144
                                var classLUT = [UInt8](repeating: 0, count: useClassLUT ? (Int(maxClassID) + 1) : 1)
                                if useClassLUT {
                                    for (cid, cls) in cellClasses where (1...8).contains(cls) {
                                        classLUT[Int(cid)] = UInt8(cls)
                                    }
                                }

                                if let eff32, eff32.labels.count >= srcW * srcH {
                                    eff32.labels.withUnsafeBufferPointer { srcBuf in
                                        classLUT.withUnsafeBufferPointer { lutBuf in
                                            guard let labels = srcBuf.baseAddress,
                                                  let lutPtr = lutBuf.baseAddress else { return }
                                            for dy in 0..<dstH {
                                                let sy = is1to1 ? dy : min(srcH - 1, (dy * srcH) / dstH)
                                                let srcRow = sy * srcW
                                                let dstRow = dy * dstW
                                                for dx in 0..<dstW {
                                                    let sx = is1to1 ? dx : min(srcW - 1, (dx * srcW) / dstW)
                                                    let idx = srcRow + sx
                                                    let id = labels[idx]
                                                    guard id > 0 else { continue }
                                                    let cls: Int = {
                                                        guard hasClasses else { return 0 }
                                                        if useClassLUT {
                                                            return id <= maxClassID ? Int(lutPtr[Int(id)]) : 0
                                                        }
                                                        let v = cellClasses[id] ?? 0
                                                        return (1...8).contains(v) ? v : 0
                                                    }()
                                                    let isEdge = (sx == 0 || labels[idx - 1] != id)
                                                        || (sx + 1 >= srcW || labels[idx + 1] != id)
                                                        || (sy == 0 || labels[idx - srcW] != id)
                                                        || (sy + 1 >= srcH || labels[idx + srcW] != id)
                                                    if cls == 0 && outlinesOnly && !isEdge { continue }
                                                    let di = dstRow + dx
                                                    if cls > 0 {
                                                        if isEdge {
                                                            pR[di] = clsEdgePR[cls] + pR[di] * clsEdgeInvA
                                                            pG[di] = clsEdgePG[cls] + pG[di] * clsEdgeInvA
                                                            pB[di] = clsEdgePB[cls] + pB[di] * clsEdgeInvA
                                                            pA[di] = clsEdgeA + pA[di] * clsEdgeInvA
                                                        } else {
                                                            pR[di] = clsFillPR[cls] + pR[di] * clsFillInvA
                                                            pG[di] = clsFillPG[cls] + pG[di] * clsFillInvA
                                                            pB[di] = clsFillPB[cls] + pB[di] * clsFillInvA
                                                            pA[di] = clsFillA + pA[di] * clsFillInvA
                                                        }
                                                    } else if isEdge {
                                                        pR[di] = edgePR + pR[di] * edgeInvA
                                                        pG[di] = edgePG + pG[di] * edgeInvA
                                                        pB[di] = edgePB + pB[di] * edgeInvA
                                                        pA[di] = edgeA + pA[di] * edgeInvA
                                                    } else {
                                                        pR[di] = fillPR + pR[di] * fillInvA
                                                        pG[di] = fillPG + pG[di] * fillInvA
                                                        pB[di] = fillPB + pB[di] * fillInvA
                                                        pA[di] = fillA + pA[di] * fillInvA
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    let pixels = layer.excludedCellIDs.isEmpty ? layer.plane.pixels : layer.effectivePlane().pixels
                                    guard pixels.count >= srcW * srcH else { continue }
                                    pixels.withUnsafeBufferPointer { srcBuf in
                                        classLUT.withUnsafeBufferPointer { lutBuf in
                                            guard let px = srcBuf.baseAddress,
                                                  let lutPtr = lutBuf.baseAddress else { return }
                                            for dy in 0..<dstH {
                                                let sy = is1to1 ? dy : min(srcH - 1, (dy * srcH) / dstH)
                                                let srcRow = sy * srcW
                                                let dstRow = dy * dstW
                                                for dx in 0..<dstW {
                                                    let sx = is1to1 ? dx : min(srcW - 1, (dx * srcW) / dstW)
                                                    let idx = srcRow + sx
                                                    let id = px[idx]
                                                    guard id > 0 else { continue }
                                                    let id32 = UInt32(id)
                                                    let cls: Int = {
                                                        guard hasClasses else { return 0 }
                                                        if useClassLUT {
                                                            return id32 <= maxClassID ? Int(lutPtr[Int(id32)]) : 0
                                                        }
                                                        let v = cellClasses[id32] ?? 0
                                                        return (1...8).contains(v) ? v : 0
                                                    }()
                                                    let isEdge = (sx == 0 || px[idx - 1] != id)
                                                        || (sx + 1 >= srcW || px[idx + 1] != id)
                                                        || (sy == 0 || px[idx - srcW] != id)
                                                        || (sy + 1 >= srcH || px[idx + srcW] != id)
                                                    if cls == 0 && outlinesOnly && !isEdge { continue }
                                                    let di = dstRow + dx
                                                    if cls > 0 {
                                                        if isEdge {
                                                            pR[di] = clsEdgePR[cls] + pR[di] * clsEdgeInvA
                                                            pG[di] = clsEdgePG[cls] + pG[di] * clsEdgeInvA
                                                            pB[di] = clsEdgePB[cls] + pB[di] * clsEdgeInvA
                                                            pA[di] = clsEdgeA + pA[di] * clsEdgeInvA
                                                        } else {
                                                            pR[di] = clsFillPR[cls] + pR[di] * clsFillInvA
                                                            pG[di] = clsFillPG[cls] + pG[di] * clsFillInvA
                                                            pB[di] = clsFillPB[cls] + pB[di] * clsFillInvA
                                                            pA[di] = clsFillA + pA[di] * clsFillInvA
                                                        }
                                                    } else if isEdge {
                                                        pR[di] = edgePR + pR[di] * edgeInvA
                                                        pG[di] = edgePG + pG[di] * edgeInvA
                                                        pB[di] = edgePB + pB[di] * edgeInvA
                                                        pA[di] = edgeA + pA[di] * edgeInvA
                                                    } else {
                                                        pR[di] = fillPR + pR[di] * fillInvA
                                                        pG[di] = fillPG + pG[di] * fillInvA
                                                        pB[di] = fillPB + pB[di] * fillInvA
                                                        pA[di] = fillA + pA[di] * fillInvA
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            rgba.withUnsafeMutableBufferPointer { dstBuf in
                                guard let out = dstBuf.baseAddress else { return }
                                for i in 0..<dstCount {
                                    let a = pA[i]
                                    guard a > 0 else { continue }
                                    let o = i * 4
                                    out[o + 0] = UInt8(min(255, max(0, Int(pR[i] * 255.0 + 0.5))))
                                    out[o + 1] = UInt8(min(255, max(0, Int(pG[i] * 255.0 + 0.5))))
                                    out[o + 2] = UInt8(min(255, max(0, Int(pB[i] * 255.0 + 0.5))))
                                    out[o + 3] = UInt8(min(255, max(0, Int(a * 255.0 + 0.5))))
                                }
                            }
                        }
                    }
                }
            }
        }

        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: dstW, height: dstH, mipmapped: false)
        td.usage = .shaderRead
        td.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let tex = device.makeTexture(descriptor: td) else { return }
        rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, dstW, dstH), mipmapLevel: 0, withBytes: base, bytesPerRow: dstW * 4)
        }
        multiMaskTexture = tex
        multiMaskKey = key
    }

    /// Resolves the active analysis ROI shape for the live GPU threshold overlay:
    /// - `0`: Full image or rectangular bounding box
    /// - `1`: Exact analytic ellipse inside `roiBounds` (zero texture allocation)
    /// - `2`: Compact cached `.r8Unorm` polygon/freehand/traced interior mask texture bounded to `roiBounds`
    private func resolveThresholdROI(
        model: AppModel,
        bundle: ChannelBundle
    ) -> (shapeType: UInt32, bounds: SIMD4<Float>, maskTexture: MTLTexture) {
        guard model.thresholdEnabled, !model.isDepthColorProjectionActive, let roi = model.resolvedAnalysisROI else {
            if !model.thresholdEnabled || model.isDepthColorProjectionActive {
                thresholdROIMaskTexture = nil
                thresholdROIMaskKey = nil
                thresholdROIMaskBounds = .zero
            }
            return (0, .zero, placeholderR8White)
        }
        switch roi.type {
        case .oval:
            let r = roi.bounds
            guard r.width > 0.5, r.height > 0.5 else { return (0, .zero, placeholderR8White) }
            return (1, SIMD4<Float>(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY)), placeholderR8White)

        case .polygon, .freehand, .traced:
            if roi.points.count >= 3 {
                let key = ThresholdROIMaskKey(
                    roiID: roi.id,
                    roiType: roi.type,
                    points: roi.points,
                    imageWidth: bundle.width,
                    imageHeight: bundle.height
                )
                if thresholdROIMaskKey == key, let cached = thresholdROIMaskTexture {
                    return (2, thresholdROIMaskBounds, cached)
                }
                if let built = buildPolygonROIMaskTexture(points: roi.points, imageWidth: bundle.width, imageHeight: bundle.height) {
                    thresholdROIMaskTexture = built.texture
                    thresholdROIMaskKey = key
                    thresholdROIMaskBounds = built.bounds
                    return (2, built.bounds, built.texture)
                }
            }
            let r = roi.bounds
            guard r.width > 0.5, r.height > 0.5 else { return (0, .zero, placeholderR8White) }
            return (0, SIMD4<Float>(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY)), placeholderR8White)

        default:
            let r = roi.bounds
            guard r.width > 0.5, r.height > 0.5 else { return (0, .zero, placeholderR8White) }
            return (0, SIMD4<Float>(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY)), placeholderR8White)
        }
    }

    /// Rasterizes a polygon/freehand/traced ROI into a compact `.r8Unorm` texture bounded to its clamped
    /// integer bounding box (1:1 pixel-exact up to 4096 px per side), matching `ROIMeasurementEngine` scanlines.
    private func buildPolygonROIMaskTexture(
        points: [CGPoint],
        imageWidth: Int,
        imageHeight: Int
    ) -> (texture: MTLTexture, bounds: SIMD4<Float>)? {
        guard points.count >= 3, imageWidth > 0, imageHeight > 0 else { return nil }
        let bb = ImageJROI.boundingBox(of: points)
        let bx0 = max(0, min(imageWidth, Int(floor(bb.minX))))
        let by0 = max(0, min(imageHeight, Int(floor(bb.minY))))
        let bx1 = max(bx0, min(imageWidth, Int(ceil(bb.maxX))))
        let by1 = max(by0, min(imageHeight, Int(ceil(bb.maxY))))
        let bw = bx1 - bx0
        let bh = by1 - by0
        guard bw > 0, bh > 0 else { return nil }

        let maxDim = 4096
        let scaleDown = max(1.0, max(Double(bw), Double(bh)) / Double(maxDim))
        let texW = max(1, min(maxDim, Int((Double(bw) / scaleDown).rounded(.up))))
        let texH = max(1, min(maxDim, Int((Double(bh) / scaleDown).rounded(.up))))

        var bytes = [UInt8](repeating: 0, count: texW * texH)
        var intersections: [Double] = []
        intersections.reserveCapacity(points.count)
        let n = points.count
        let stepY = Double(bh) / Double(texH)
        let invScaleX = Double(texW) / Double(bw)

        for my in 0..<texH {
            let py = Double(by0) + (Double(my) + 0.5) * stepY
            intersections.removeAll(keepingCapacity: true)
            var j = n - 1
            for i in 0..<n {
                let yi = Double(points[i].y), yj = Double(points[j].y)
                if (yi > py) != (yj > py) {
                    let xi = Double(points[i].x), xj = Double(points[j].x)
                    let xInt = xi + (py - yi) * (xj - xi) / (yj - yi)
                    intersections.append(xInt)
                }
                j = i
            }
            if intersections.count < 2 { continue }
            intersections.sort()
            let rowOffset = my * texW
            var k = 0
            while k + 1 < intersections.count {
                let mx0 = max(0, Int(ceil((intersections[k] - Double(bx0)) * invScaleX - 0.5)))
                let mx1 = min(texW - 1, Int(floor((intersections[k + 1] - Double(bx0)) * invScaleX - 0.5)))
                if mx0 <= mx1 {
                    for mx in mx0...mx1 {
                        bytes[rowOffset + mx] = 255
                    }
                }
                k += 2
            }
        }

        let tex: MTLTexture
        if let existing = thresholdROIMaskTexture, existing.width == texW, existing.height == texH {
            tex = existing
        } else {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: texW, height: texH, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = device.hasUnifiedMemory ? .shared : .managed
            guard let created = device.makeTexture(descriptor: td) else { return nil }
            tex = created
        }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, texW, texH), mipmapLevel: 0, withBytes: base, bytesPerRow: texW)
        }
        let bounds = SIMD4<Float>(Float(bx0), Float(by0), Float(bx1), Float(by1))
        return (tex, bounds)
    }

    /// Allocates a fresh zeroed `.storageModeShared` filter bitmap buffer capable of indexing `maxCellID`
    /// (minimum 8192 bytes / 65,536 bits; safe 8 MB cap) so CPU writes never race an in-flight GPU frame.
    private func makeFreshFilterBuffer(maxCellID: UInt32) -> (buffer: MTLBuffer, bitCount: UInt32)? {
        let maxSupportedBits: UInt64 = 67_108_864
        let neededBits = min(maxSupportedBits, max(65536, UInt64(maxCellID) + 1))
        let wordCount = Int((neededBits + 31) / 32)
        let requiredBytes = max(8192, wordCount * 4)
        guard let buf = device.makeBuffer(length: requiredBytes, options: .storageModeShared) else {
            return nil
        }
        memset(buf.contents(), 0, requiredBytes)
        let bitCount = UInt32(min(UInt64(buf.length) * 8, UInt64(UInt32.max)))
        return (buf, bitCount)
    }

    /// Rebuilds the dynamic matching-cell bitmap only when the live scatter gate or signal-profile filter changes.
    private func syncFilterBuffer(_ model: AppModel) {
        if let gated = model.gatedCellHighlightIDs {
            let key = "gate|\(model.gatedCellFilterToken)|\(gated.count)"
            guard key != filterKey else { return }
            let maxSupportedID: UInt32 = 67_108_863
            var maxID: UInt32 = 0
            for id in gated where id <= maxSupportedID {
                if id > maxID { maxID = id }
            }
            guard let (freshBuf, freshBitCount) = makeFreshFilterBuffer(maxCellID: maxID) else { return }
            let wordCapacity = freshBuf.length / 4
            let bits = freshBuf.contents().bindMemory(to: UInt32.self, capacity: wordCapacity)
            for id in gated where id < freshBitCount {
                let idx = Int(id)
                bits[idx >> 5] |= UInt32(1) << UInt32(idx & 31)
            }
            filterBuffer = freshBuf
            filterBitCount = freshBitCount
            filterKey = key
            return
        }
        guard let filter = model.activeSignalProfileFilter, let table = model.bundle?.cellTable else {
            if filterKey != nil {
                if let (freshBuf, freshBitCount) = makeFreshFilterBuffer(maxCellID: 65535) {
                    filterBuffer = freshBuf
                    filterBitCount = freshBitCount
                }
                filterKey = nil
            }
            return
        }
        let key = "\(filter)|\(table.csvURL.path)|\(table.cellCount)"
        guard key != filterKey else { return }
        guard let (freshBuf, freshBitCount) = makeFreshFilterBuffer(maxCellID: 65535) else { return }
        let wordCapacity = freshBuf.length / 4
        let bits = freshBuf.contents().bindMemory(to: UInt32.self, capacity: wordCapacity)
        for id in model.matchingCellIDs() {
            let idx = Int(id)
            if idx >= 0 && UInt32(idx) < freshBitCount {
                bits[idx >> 5] |= UInt32(1) << UInt32(idx & 31)
            }
        }
        filterBuffer = freshBuf
        filterBitCount = freshBitCount
        filterKey = key
    }

    // MARK: Draw

    func draw(in view: MTKView, model: AppModel) {
        guard let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else {
            if let cv = view as? CompositorMTKView {
                cv.hasPendingDisplay = true
                if !cv.isHidden, cv.pendingDrawableRetries < 12 {
                    cv.pendingDrawableRetries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak cv] in
                        cv?.requestMetalRedraw(immediate: false)
                    }
                }
            }
            return
        }
        let activeBundle = model.bundle
        let allowBlockingPipelines = Self.isDeterministicSelfTestMode
        let activePipelines: CompositorPipelines? = activeBundle != nil
            ? ensurePipelines(model: model, view: view, allowBlocking: allowBlockingPipelines)
            : nil
        if let bundle = activeBundle, let activePipelines {
            syncTextures(model, bundle, pipelines: activePipelines, view: view, allowAsyncUpload: !allowBlockingPipelines)
        }
        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            if let cv = view as? CompositorMTKView {
                cv.hasPendingDisplay = true
                if !cv.isHidden, cv.pendingDrawableRetries < 12 {
                    cv.pendingDrawableRetries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak cv] in
                        cv?.requestMetalRedraw(immediate: false)
                    }
                }
            }
            return
        }
        defer {
            enc.endEncoding()
            if let cv = view as? CompositorMTKView {
                cv.pendingDrawableRetries = 0
                let texturesCurrent = (activeBundle == nil) || (uploadedGeneration == model.textureGeneration && activePipelines != nil)
                cv.hasPendingDisplay = !texturesCurrent
            }
            cmd.present(drawable)
            cmd.commit()
        }
        // When `model.bundle == nil`, the render pass still clears cleanly to Darkroom canvas color (`clearColor`).
        guard let bundle = activeBundle, let activePipelines else { return }

        let targetW = drawable.texture.width
        let targetH = drawable.texture.height
        enc.setRenderPipelineState(activePipelines.pipeline)
        encodeScene(into: enc, model: model, bundle: bundle, pipelines: activePipelines, targetW: targetW, targetH: targetH)
    }

    /// Renders the exact same live Metal compositor pipeline into a CPU-readable BGRA8 image
    /// for deterministic GPU self-testing and pixel verification.
    func renderOffscreenCGImage(size: CGSize, model: AppModel) -> CGImage? {
        let targetW = max(1, Int(size.width.rounded()))
        let targetH = max(1, Int(size.height.rounded()))
        let activeBundle = model.bundle
        let activePipelines: CompositorPipelines? = activeBundle != nil
            ? ensurePipelines(model: model, allowBlocking: true)
            : nil
        if let bundle = activeBundle, let activePipelines {
            syncTextures(model, bundle, pipelines: activePipelines, allowAsyncUpload: false)
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: targetW, height: targetH, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let target = device.makeTexture(descriptor: td),
              let cmd = queue.makeCommandBuffer() else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0x0D / 255.0, green: 0x0D / 255.0, blue: 0x0E / 255.0, alpha: 1)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }
        if let bundle = activeBundle, let activePipelines {
            enc.setRenderPipelineState(activePipelines.pipeline)
            encodeScene(into: enc, model: model, bundle: bundle, pipelines: activePipelines, targetW: targetW, targetH: targetH)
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

    /// Content-sensitive cache key so re-importing a modified `.lut` with the same name/path always refreshes GPU LUT rows.
    private static func lutSignature(for lut: FijiLUT) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in lut.rgba256 {
            h ^= UInt64(b)
            h &*= 0x100000001b3
        }
        return "\(lut.id)#\(String(h, radix: 16))"
    }

    private func encodeScene(into enc: MTLRenderCommandEncoder, model: AppModel, bundle: ChannelBundle, pipelines: CompositorPipelines, targetW: Int, targetH: Int) {
        let channels = Array(bundle.channels.prefix(AppModel.maxChannels))
        // Never bind stale textures belonging to a different source image if an async upload is still in flight.
        let texturesValidForBundle = (uploadedGeneration == model.textureGeneration)
            || (uploadedSourceKey != nil && uploadedSourceKey == Self.bundleSourceKey(for: bundle))
        var params = [ChannelUniform](repeating: ChannelUniform(), count: AppModel.maxChannels)
        var textures: [MTLTexture?] = Array(repeating: placeholder, count: AppModel.maxChannels)
        var nextLUTSig = [String](repeating: "", count: AppModel.maxChannels * 2)
        var resolvedLUTs = [FijiLUT?](repeating: nil, count: AppModel.maxChannels * 2)
        for (i, ch) in channels.enumerated() {
            let d = ch.display
            var tex = (texturesValidForBundle && i < correctedTextures.count) ? correctedTextures[i] : nil
            if texturesValidForBundle, model.showRaw, rawUploadedGeneration == model.textureGeneration,
               i < rawTextures.count, let raw = rawTextures[i] { tex = raw }
            let visible = d.isVisible && tex != nil
            let customLUT = FijiLUTLibrary.lookup(name: d.customLUTName, path: d.customLUTPath)
            if let customLUT {
                nextLUTSig[i] = Self.lutSignature(for: customLUT)
                resolvedLUTs[i] = customLUT
            }
            params[i] = ChannelUniform(
                black: Float(d.blackPoint), white: Float(d.whitePoint), gamma: max(0.01, d.gamma),
                visible: visible ? 1 : 0, tint: SIMD4(d.tint.r, d.tint.g, d.tint.b, 0),
                lutMode: customLUT != nil ? 6 : d.lut.gpuCode
            )
            textures[i] = tex ?? placeholder
        }

        params.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        enc.setFragmentTextures(textures, range: 0..<AppModel.maxChannels)
        enc.setFragmentTexture(maskTexture ?? placeholderU32, index: AppModel.maxChannels)
        enc.setFragmentBuffer(filterBuffer, offset: 0, index: 2)

        // Partner stage (texture 7…12): placeholders when compare & cross-modality split grid are off.
        var partner: [MTLTexture?] = Array(repeating: placeholder, count: AppModel.maxChannels)
        var partnerMask: UInt32 = 0
        var compareCode = model.gpuCompareCode
        let needsPartner = compareCode != 0 || (model.splitGrid && model.hasExternalPartnerChannels)
        if needsPartner {
            for i in 0..<AppModel.maxChannels where i < partnerTextures.count {
                if let t = partnerTextures[i] {
                    partner[i] = t
                    partnerMask |= UInt32(1) << UInt32(i)
                }
            }
            if partnerMask == 0 { compareCode = 0 }
        }
        enc.setFragmentTextures(partner, range: (AppModel.maxChannels + 1)..<(2 * AppModel.maxChannels + 1))
        enc.setFragmentTexture(maskBTexture ?? placeholderU32, index: 2 * AppModel.maxChannels + 1)
        enc.setFragmentTexture(errorMapTexture ?? placeholderF32, index: 2 * AppModel.maxChannels + 2)

        // Partner channel uniforms (buffer 4): independent B/W, tint, LUT, visibility, opacity for multi-channel partner,
        // or 60 fps locked mirror of matched primary channels during Synced 2-Up Folder Compare.
        var partnerParams = [ChannelUniform](repeating: ChannelUniform(), count: AppModel.maxChannels)
        let partnerStates = Array(model.partnerChannelStates.prefix(AppModel.maxChannels))
        let usePartnerOwnUniforms = (model.compareSource == .externalPartner && !partnerStates.isEmpty)
        let lockPartnerToPrimary = model.isSideBySideCompareActive && model.syncPartnerContrastWithPrimary
        for (i, st) in partnerStates.enumerated() {
            let hasTex = i < partnerTextures.count && partnerTextures[i] != nil
            if lockPartnerToPrimary, !channels.isEmpty {
                let matchedPrimaryIndex: Int? = {
                    if let nm = st.wavelengthNm,
                       let wlMatch = channels.firstIndex(where: { $0.wavelengthNm == nm }) {
                        return wlMatch
                    }
                    if channels.indices.contains(i) { return i }
                    return nil
                }()
                if let pIdx = matchedPrimaryIndex {
                    let pd = channels[pIdx].display
                    let primaryCustomLUT = resolvedLUTs[pIdx]
                    if let primaryCustomLUT {
                        nextLUTSig[AppModel.maxChannels + i] = nextLUTSig[pIdx]
                        resolvedLUTs[AppModel.maxChannels + i] = primaryCustomLUT
                    }
                    partnerParams[i] = ChannelUniform(
                        black: Float(pd.blackPoint),
                        white: Float(pd.whitePoint),
                        gamma: max(0.01, pd.gamma),
                        visible: (pd.isVisible && hasTex) ? 1 : 0,
                        tint: SIMD4(pd.tint.r, pd.tint.g, pd.tint.b, 1.0),
                        lutMode: primaryCustomLUT != nil ? 6 : pd.lut.gpuCode
                    )
                    continue
                }
            }
            let customLUT = FijiLUTLibrary.lookup(name: st.customLUTName, path: st.customLUTPath)
            if let customLUT {
                nextLUTSig[AppModel.maxChannels + i] = Self.lutSignature(for: customLUT)
                resolvedLUTs[AppModel.maxChannels + i] = customLUT
            }
            partnerParams[i] = ChannelUniform(
                black: Float(st.blackPoint),
                white: Float(st.whitePoint),
                gamma: max(0.01, st.gamma),
                visible: (st.isVisible && hasTex) ? 1 : 0,
                tint: SIMD4(st.tint.r, st.tint.g, st.tint.b, st.opacity),
                lutMode: customLUT != nil ? 6 : st.lut.gpuCode
            )
        }
        partnerParams.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 4) }

        if nextLUTSig != uploadedLUTSignature {
            if let freshAtlas = Self.makeLUTAtlasTexture(device: device, resolvedLUTs: resolvedLUTs) {
                lutAtlasTexture = freshAtlas
                uploadedLUTSignature = nextLUTSig
            }
        }
        enc.setFragmentTexture(lutAtlasTexture, index: 2 * AppModel.maxChannels + 3)
        enc.setFragmentTexture(multiMaskTexture ?? placeholderRGBA8, index: 2 * AppModel.maxChannels + 4)

        let thROI = resolveThresholdROI(model: model, bundle: bundle)
        enc.setFragmentTexture(thROI.maskTexture, index: 2 * AppModel.maxChannels + 5)
        enc.setFragmentTexture(partnerWarpFieldTexture ?? placeholderRG32F, index: 2 * AppModel.maxChannels + 6)
        let threshActive = model.thresholdEnabled && !model.isDepthColorProjectionActive
        var threshU = ThresholdOverlayUniform(
            enabled: threshActive ? 1 : 0,
            channelIndex: UInt32(max(0, min(channels.count - 1, model.thresholdChannelIndex))),
            mode: UInt32(max(0, min(2, model.thresholdOverlayMode))),
            opacity: model.thresholdOpacity,
            lower: Float(min(model.thresholdLower, model.thresholdUpper)),
            upper: Float(max(model.thresholdLower, model.thresholdUpper)),
            roiShapeType: thROI.shapeType,
            roiBounds: thROI.bounds
        )
        withUnsafeBytes(of: &threshU) { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 5) }

        let dualMaskOn: UInt32 = (model.showMasks && model.showDualMaskOverlay && !model.splitGrid && maskTexture != nil && maskBTexture != nil) ? 1 : 0
        let allowCellHalo = maskTexture != nil && (model.showMasks || bundle.isLabelMask || (dualMaskOn != 0))
        let selected32: UInt32 = allowCellHalo ? model.activeSelectedCellID32 : 0
        let selected: Float = allowCellHalo ? Float(model.selectedCellID ?? 0) : 0
        let activeMaskLayerVisible = bundle.isLabelMask || model.maskLayers.isEmpty || (model.activeMaskLayer?.isVisible == true)
        let filterVisible = (model.showMasks || bundle.isLabelMask) && activeMaskLayerVisible
        // Explicit Gate / Flagged cell highlights stay visible even when general masks are hidden!
        let explicitCellHighlightOn = (model.gatedCellHighlightIDs != nil) && maskTexture != nil && filterKey != nil
        let profileFilterOn = filterVisible && (model.activeSignalProfileFilter != nil) && maskTexture != nil && filterKey != nil
        let filterOn: Float = (explicitCellHighlightOn || profileFilterOn) ? 1 : 0
        let errHeatmapOn: UInt32 = (model.showRegistrationErrorHeatmap && errorMapTexture != nil) ? 1 : 0
        let nudgeRows = model.partnerNudgeMatrix3x3()
        let partnerW: UInt32 = UInt32(max(0, usePartnerOwnUniforms ? (model.compareBundle?.width ?? bundle.width) : bundle.width))
        let partnerH: UInt32 = UInt32(max(0, usePartnerOwnUniforms ? (model.compareBundle?.height ?? bundle.height) : bundle.height))
        let warpFieldOn: UInt32 = (usePartnerOwnUniforms && model.isPartnerWarpFieldActive && partnerWarpFieldTexture != nil) ? 1 : 0

        // Shared physical residual channel map (buffer 6) matching `HeadlessExporter.DifferencePair` bit-for-bit.
        var residualParams = [ResidualChannelUniform](repeating: ResidualChannelUniform(), count: AppModel.maxChannels)
        if usePartnerOwnUniforms, let pBundle = model.compareBundle {
            for (i, ch) in channels.enumerated() {
                guard let pIdx = HeadlessExporter.matchingDifferencePartnerChannelIndex(for: ch, at: i, in: pBundle),
                      pIdx >= 0, pIdx < AppModel.maxChannels,
                      pBundle.channels.indices.contains(pIdx) else { continue }
                let curPlane = (model.showRaw ? ch.rawPlane : nil) ?? ch.plane
                let parCh = pBundle.channels[pIdx]
                let parDisp: ChannelDisplaySettings = {
                    if partnerStates.indices.contains(pIdx) {
                        let st = partnerStates[pIdx]
                        return ChannelDisplaySettings(
                            blackPoint: st.blackPoint, whitePoint: st.whitePoint,
                            gamma: st.gamma, tint: st.tint, lut: st.lut, isVisible: st.isVisible
                        )
                    }
                    return parCh.display
                }()
                let cal = HeadlessExporter.residualCalibrationParams(
                    curPlane: curPlane, curDisplay: ch.display,
                    parPlane: parCh.plane, parDisplay: parDisp
                )
                residualParams[i] = ResidualChannelUniform(
                    partnerIndex: Int32(pIdx),
                    curScale: Float(cal.curScale),
                    curOffset: Float(cal.curOffset),
                    parScale: Float(cal.parScale),
                    parOffset: Float(cal.parOffset),
                    invRange: Float(cal.invRange)
                )
            }
        }
        residualParams.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 6) }

        var spatialU = SpatialOverlayUniform(
            dualMaskMode: dualMaskOn,
            showErrorHeatmap: errHeatmapOn,
            errorHeatmapOpacity: model.registrationErrorOpacity,
            errorScaleMaxUm: max(0.05, model.registrationErrorMaxUm),
            selectedCellID32: selected32,
            partnerChannelCount: UInt32(partnerStates.count),
            partnerOverlayAlpha: model.partnerOverlayOpacity,
            partnerUseOwnUniforms: usePartnerOwnUniforms ? 1 : 0,
            partnerNudgeRow0: nudgeRows.0,
            partnerNudgeRow1: nudgeRows.1,
            partnerNudgeRow2: nudgeRows.2,
            partnerWidth: partnerW,
            partnerHeight: partnerH,
            partnerWarpFieldOn: warpFieldOn,
            filterBitCount: filterBitCount,
            cellHighlightEmphasis: UInt32(model.cellHighlightEmphasis.rawValue),
            cellHighlightAccent: model.cellHighlightSource?.accentKind ?? 0
        )
        withUnsafeBytes(of: &spatialU) { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }

        let origin = model.viewOrigin
        let content = model.contentPixelSize
        let rawMaskMode = model.maskOverlayMode
        let maskMode: Float = (rawMaskMode == 3 && multiMaskTexture != nil) ? 3 : (maskTexture == nil ? 0 : Float(rawMaskMode == 3 ? 1 : rawMaskMode))
        let drawPoints = model.showSpatialPoints && pointCount > 0 && pointBuffer != nil

        for tile in model.renderTiles {
            let x0 = min(max(Int(tile.rect.minX.rounded()), 0), targetW)
            let y0 = min(max(Int(tile.rect.minY.rounded()), 0), targetH)
            let x1 = min(max(Int(tile.rect.maxX.rounded()), 0), targetW)
            let y1 = min(max(Int(tile.rect.maxY.rounded()), 0), targetH)
            guard x1 > x0, y1 > y0 else { continue }
            enc.setRenderPipelineState(pipelines.pipeline)
            enc.setViewport(MTLViewport(originX: Double(x0), originY: Double(y0),
                                        width: Double(x1 - x0), height: Double(y1 - y0), znear: 0, zfar: 1))
            enc.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            let uniforms: [SIMD4<Float>] = [
                SIMD4(Float(content.width), Float(content.height), Float(origin.x), Float(origin.y)),
                SIMD4(Float(model.scale), Float(channels.count), model.showClipOverlay ? 1 : 0, model.showPixelGrid ? 1 : 0),
                SIMD4(Float(bundle.width), Float(bundle.height), maskMode, Float(model.maskOpacity)),
                SIMD4(Float(x0), Float(y0), Float(tile.channelIndex), Float(tile.source.rawValue)),
                SIMD4(Float(compareCode), Float((model.wipePosition * Double(targetW)).rounded(.down) + 0.5), model.diffGain, selected),
                SIMD4(filterOn, maskTexture == nil ? 0 : 1, Float(partnerMask), Float(model.maskRenderStyle)),
            ]
            uniforms.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

            // True Metal GPU-instanced transcript point cloud pass (reads mapped 32-byte SpatialPointGPU buffer).
            if drawPoints, tile.channelIndex == -1, tile.source != .partner, let ptBuf = pointBuffer, let palBuf = genePaletteBuffer {
                enc.setRenderPipelineState(pipelines.pointPipeline)
                // Zoom-adaptive radius & opacity so overview zoom never turns 280k points into confetti soup.
                let zoomScaleFactor = Float(max(0.32, min(2.0, sqrt(max(0.01, model.scale)))))
                let adaptiveRadius = max(1.0, min(12.0, model.spatialPointRadiusPx * zoomScaleFactor))
                let zoomOpacityFactor: Float = model.scale < 0.6
                    ? Float(max(0.28, min(1.0, 0.25 + model.scale * 1.25)))
                    : 1.0
                let adaptiveOpacity = min(1.0, max(0.08, model.spatialPointOpacity * zoomOpacityFactor))
                var pu = PointCloudUniform(
                    viewportOriginScale: SIMD4(Float(x1 - x0), Float(y1 - y0), Float(origin.x), Float(origin.y)),
                    scaleAndRadius: SIMD4(Float(model.scale), adaptiveRadius, adaptiveOpacity, Float(model.spatialPointColorMode.gpuCode)),
                    minQV100: UInt32(max(0, min(65535, Int((model.spatialMinQV * 100.0).rounded())))),
                    minStability1000: UInt32(max(0, min(1000, Int((model.spatialMinStability * 1000.0).rounded())))),
                    maxStability1000: UInt32(max(0, min(1000, Int((model.spatialMaxStability * 1000.0).rounded())))),
                    onlyReassigned: model.spatialOnlyReassigned ? 1 : 0,
                    geneBitmaskWords: 2048,
                    genePaletteCount: genePaletteCount,
                    filterFlagsMask: model.spatialOnlyZConflict ? UInt32(SpatialPointGPU.flagVerticalZConflict) : 0
                )
                enc.setVertexBuffer(ptBuf, offset: 0, index: 0)
                withUnsafeBytes(of: &pu) { enc.setVertexBytes($0.baseAddress!, length: $0.count, index: 1) }
                enc.setVertexBuffer(geneMaskBuffer, offset: 0, index: 2)
                enc.setVertexBuffer(palBuf, offset: 0, index: 3)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: pointCount)
            }
        }
    }
}

// MARK: - MTKView subclass: on-demand drawing + native gestures

final class CompositorMTKView: MTKView {
    private enum ScrollGestureMode {
        case pan
        case zoom
    }

    private weak var model: AppModel?
    private var renderer: MetalCompositor?
    private var trackingAreaRef: NSTrackingArea?
    private var lastDragPoint: NSPoint?
    private var lastMouseDevicePoint: CGPoint?
    private var isPanning = false
    private var isMeasuring = false
    private var isDraggingRulerEndpoint = false
    private var isDrawingSpotROI = false
    private var isMovingSpotROI = false
    private var isResizingSpotROI = false
    private var isDrawingManagedROI = false
    private var isMovingManagedROI = false
    private var isResizingManagedROI = false
    private var lockedScrollMode: ScrollGestureMode?
    private var lastEndedScrollMode: (mode: ScrollGestureMode, timestamp: CFAbsoluteTime)?
    /// Device point of a mouse-down that may still turn into a click (cell/spot selection) if it never drags.
    private var pendingClickDevice: CGPoint?
    /// Bounded retry counter so transient nil drawables after `isHidden` flip, Space switch, or resize never stick stale.
    var pendingDrawableRetries: Int = 0
    /// Remains true until a live `cmd.present(drawable)` commits with up-to-date textures for the current bundle.
    var hasPendingDisplay: Bool = false
    private var isDrawingNow: Bool = false
    private nonisolated(unsafe) var windowObservers: [any NSObjectProtocol] = []

    deinit {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())
        colorPixelFormat = .bgra8Unorm
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        framebufferOnly = true
        clearColor = MTLClearColor(red: 0x0D / 255.0, green: 0x0D / 255.0, blue: 0x0E / 255.0, alpha: 1)
        enableSetNeedsDisplay = true
        isPaused = true
        autoResizeDrawable = true
        layer?.isOpaque = true
        registerForDraggedTypes([.fileURL])

        if let device {
            do {
                renderer = try MetalCompositor(
                    device: device,
                    pixelFormat: colorPixelFormat,
                    deferCompileIfUnwarmed: !MetalCompositor.isDeterministicSelfTestMode
                )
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
        guard !isDrawingNow, let model, let renderer else { return }
        isDrawingNow = true
        defer { isDrawingNow = false }
        renderer.draw(in: self, model: model)
    }

    func detachFromModelIfOwned() {
        if model?.canvas === self {
            model?.canvas = nil
        }
    }

    /// Reliably triggers a Metal redraw across `CAMetalLayer`, SwiftUI `NSHostingView`, `isHidden` flips,
    /// and window reopen cycles (where bare `needsDisplay = true` on `MTKView` can be dropped by AppKit).
    func requestMetalRedraw(immediate: Bool = false) {
        hasPendingDisplay = true
        pendingDrawableRetries = 0
        if bounds.width > 0, bounds.height > 0 {
            let s = backingScale
            let expected = CGSize(width: (bounds.width * s).rounded(), height: (bounds.height * s).rounded())
            if (drawableSize.width <= 0 || drawableSize.height <= 0) && expected.width > 0 && expected.height > 0 {
                drawableSize = expected
            }
        }
        needsDisplay = true
        layer?.setNeedsDisplay()
        if immediate, !isHidden, window != nil, bounds.width > 0, bounds.height > 0, !isDrawingNow {
            self.draw()
        }
    }

    /// Drops every GPU texture and immediately presents a clean clear-colour frame when visible so
    /// the `CAMetalLayer` swapchain can never keep showing a closed/replaced image's pixels.
    /// NEVER assign `layer?.contents = nil` on a `CAMetalLayer` — CoreAnimation flags that as
    /// undefined behavior and can permanently detach the Metal drawable swapchain (black canvas).
    func purgeGPUBuffers(skipDraw: Bool = false) {
        resetAllDragStates()
        renderer?.purge()
        lastSeenGeneration = -1
        pendingDrawableRetries = 0
        hasPendingDisplay = true
        if !skipDraw && !isHidden && window != nil && bounds.width > 0 && bounds.height > 0 {
            if !isDrawingNow && model?.bundle == nil {
                self.draw()
            }
            needsDisplay = true
            layer?.setNeedsDisplay()
        }
    }

    var hasLiveTextures: Bool { renderer?.hasLiveTextures == true }

    func retryFailedChannelUpload() {
        renderer?.retryFailedChannelUpload(view: self, model: model)
    }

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
        let expected = CGSize(width: (bounds.width * s).rounded(), height: (bounds.height * s).rounded())
        var size = drawableSize
        if size.width <= 0 || size.height <= 0 || size != expected {
            size = expected
        }
        model?.viewportDidChange(pixelSize: size, backingScale: Double(s), force: force)
    }

    /// Force a viewport report (re-fits when the model is in Fit mode).
    func reportViewportNow() {
        reportViewport(force: true)
        requestMetalRedraw(immediate: false)
    }

    @discardableResult
    func noteTextureGeneration(_ generation: Int) -> Bool {
        guard generation != lastSeenGeneration else { return false }
        lastSeenGeneration = generation
        if bounds.width > 0, bounds.height > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.bounds.width > 0, self.bounds.height > 0 else { return }
                self.reportViewport(force: true)
            }
        }
        return true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportViewport()
            if self.hasPendingDisplay && !self.isHidden && self.hasModelBundle {
                self.requestMetalRedraw(immediate: true)
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width > 0, newSize.height > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportViewport()
            if self.hasPendingDisplay && !self.isHidden && self.hasModelBundle {
                self.requestMetalRedraw(immediate: true)
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportViewport()
            if !self.isHidden && self.hasModelBundle {
                self.requestMetalRedraw(immediate: true)
            }
        }
    }

    private func teardownWindowObservers() {
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        teardownWindowObservers()
        if let win = window {
            let occObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          let currentWin = self.window,
                          currentWin.occlusionState.contains(.visible),
                          !self.isHidden,
                          self.hasModelBundle else { return }
                    self.requestMetalRedraw(immediate: true)
                }
            }
            let keyObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden, self.hasPendingDisplay, self.hasModelBundle else { return }
                    self.requestMetalRedraw(immediate: true)
                }
            }
            let deminObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didDeminiaturizeNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          !self.isHidden,
                          self.hasModelBundle else { return }
                    self.requestMetalRedraw(immediate: true)
                }
            }
            let screenObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.requestMetalRedraw(immediate: self.hasModelBundle)
                }
            }
            let exposeObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didExposeNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.requestMetalRedraw(immediate: self.hasModelBundle)
                }
            }
            windowObservers = [occObs, keyObs, deminObs, screenObs, exposeObs]
        }
        reportViewport()
        if !isHidden && hasModelBundle {
            requestMetalRedraw(immediate: true)
        }
        window?.makeFirstResponder(self)
    }

    /// True when the attached model currently holds a loaded image bundle.
    var hasModelBundle: Bool { model?.bundle != nil }

    /// Screen point (AppKit, bottom-left origin) → drawable pixel (top-left origin).
    private func devicePoint(screenPoint: NSPoint) -> CGPoint {
        guard let win = window else { return .zero }
        let p = convert(win.convertPoint(fromScreen: screenPoint), from: nil)
        let s = backingScale
        return CGPoint(x: p.x * s, y: (bounds.height - p.y) * s)
    }

    /// View point (AppKit, bottom-left origin) → drawable pixel (top-left origin).
    private func devicePoint(_ event: NSEvent) -> CGPoint {
        let winPt: NSPoint
        if event.window === self.window {
            winPt = event.locationInWindow
        } else if let win = self.window {
            winPt = win.convertPoint(fromScreen: NSEvent.mouseLocation)
        } else {
            winPt = event.locationInWindow
        }
        let p = convert(winPt, from: nil)
        let s = backingScale
        return CGPoint(x: p.x * s, y: (bounds.height - p.y) * s)
    }

    // MARK: Cursor tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    /// Resets every transient drag, resize, pan, measurement, and scroll-lock flag on the MTKView
    /// so interrupted gestures (window resign, `Esc`, buffer purge, mode switch) never stick.
    func resetAllDragStates() {
        isPanning = false
        isMeasuring = false
        isDraggingRulerEndpoint = false
        isDrawingSpotROI = false
        isMovingSpotROI = false
        isResizingSpotROI = false
        isDrawingManagedROI = false
        isMovingManagedROI = false
        isResizingManagedROI = false
        lastDragPoint = nil
        pendingClickDevice = nil
        lockedScrollMode = nil
        lastEndedScrollMode = nil
        refreshCanvasCursor()
    }

    /// Forwarding alias preserved for ROI rollback callers.
    func clearActiveROIDragFlags() {
        resetAllDragStates()
    }

    private func resizeCursor(for handle: ROICornerHandle?) -> NSCursor {
        switch handle {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        case .topLeft, .topRight, .bottomLeft, .bottomRight, .lineStart, .lineEnd, .none:
            return .crosshair
        }
    }

    func refreshCanvasCursor() {
        updateCanvasCursor(device: lastMouseDevicePoint, modifiers: NSEvent.modifierFlags)
    }

    private func updateCanvasCursor(device: CGPoint?, modifiers: NSEvent.ModifierFlags) {
        if isPanning || isMovingManagedROI || isMovingSpotROI || isDraggingRulerEndpoint {
            NSCursor.closedHand.set()
            return
        }
        if isResizingManagedROI {
            resizeCursor(for: model?.resizingROICorner).set()
            return
        }
        if isResizingSpotROI {
            resizeCursor(for: model?.activeSpotROIResizeCorner).set()
            return
        }
        if modifiers.contains(.option) || model?.isSpacePanning == true {
            NSCursor.openHand.set()
            return
        }
        guard let model else {
            NSCursor.arrow.set()
            return
        }
        if let dp = device {
            if !model.isPlacingLandmark && model.roiDrawTool == .none && !model.spotROIMode,
               model.hitTestRulerEndpoint(atDevice: dp) != nil {
                NSCursor.openHand.set()
                return
            }
            if model.hasActiveDrawTool {
                NSCursor.crosshair.set()
                return
            }
            if !model.isPlacingLandmark, let spotCorner = model.hitTestSpotROICornerHandle(atDevice: dp) {
                resizeCursor(for: spotCorner).set()
                return
            }
            if !model.isPlacingLandmark, model.hitTestSpotROI(atDevice: dp) {
                NSCursor.openHand.set()
                return
            }
            if model.showManagedROIs, let (_, corner) = model.hitTestROICornerHandle(atDevice: dp) {
                resizeCursor(for: corner).set()
                return
            }
            if model.showManagedROIs && !model.managedROIs.isEmpty && model.hoveredROIID != nil {
                NSCursor.openHand.set()
                return
            }
            if model.hoveredSpotID != nil || model.hitTestSeamPill(atDevice: dp) != nil {
                NSCursor.pointingHand.set()
                return
            }
        } else if model.hasActiveDrawTool {
            NSCursor.crosshair.set()
            return
        }
        NSCursor.arrow.set()
    }

    override func mouseMoved(with event: NSEvent) {
        guard model?.bundle != nil else { return }
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        model?.updateCursor(device: dp)
        model?.rulerHoverMove(device: dp, snapAngle: event.modifierFlags.contains(.shift))
        updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
    }

    override func mouseEntered(with event: NSEvent) {
        guard model?.bundle != nil else { return }
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        model?.updateCursor(device: dp)
        updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
    }

    override func mouseExited(with event: NSEvent) {
        lastMouseDevicePoint = nil
        model?.updateCursor(device: nil)
        NSCursor.arrow.set()
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard model?.bundle != nil else { return }
        updateCanvasCursor(device: lastMouseDevicePoint, modifiers: event.modifierFlags)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard model?.bundle != nil else { return }
        updateCanvasCursor(device: lastMouseDevicePoint, modifiers: event.modifierFlags)
    }

    // MARK: Pan / ruler

    /// ⌥-drag or Space-drag always pans, even in ruler/ROI/crop/landmark mode (explicit state, no CGEventSource polling).
    private func wantsPan(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.option) || (model?.isSpacePanning == true)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let model else { return nil }
        return model.buildCanvasContextMenu(atDevice: devicePoint(event))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        resetAllDragStates()
        let panMod = wantsPan(event)
        if let model, model.roiDrawTool != .none, !panMod {
            isDrawingManagedROI = true
            model.roiToolMouseDown(device: dp, clickCount: event.clickCount)
            return
        }
        if let model, model.spotROIMode, !panMod {
            isDrawingSpotROI = true
            model.spotROIBegin(device: dp)
            return
        }
        // Draggable ruler endpoints (works both inside and outside rulerMode while a ruler line is present!)
        if let model, !panMod, !model.isPlacingLandmark,
           let ep = model.hitTestRulerEndpoint(atDevice: dp) {
            isDraggingRulerEndpoint = true
            model.beginDraggingRulerEndpoint(ep)
            NSCursor.closedHand.set()
            return
        }
        if let model, model.rulerMode, !panMod {
            isMeasuring = true
            model.rulerPressDown(device: dp, snapAngle: event.modifierFlags.contains(.shift))
            return
        }
        // Active Crop Box (`spotROIRect`) corner/edge resize handles & interior drag-move take priority while visible.
        if let model, !panMod, !model.isPlacingLandmark,
           let spotCorner = model.hitTestSpotROICornerHandle(atDevice: dp) {
            model.beginResizingSpotROI(corner: spotCorner)
            isResizingSpotROI = true
            resizeCursor(for: spotCorner).set()
            return
        }
        if let model, !panMod, !model.isPlacingLandmark,
           model.hitTestSpotROI(atDevice: dp) {
            model.beginDraggingSpotROI(atDevice: dp)
            isMovingSpotROI = true
            NSCursor.openHand.set()
            return
        }
        // Corner/edge/endpoint resize handles for the currently selected Rect/Oval/Line ROI take priority over whole-ROI drag!
        if let model, !panMod, !model.isPlacingLandmark, model.showManagedROIs,
           let (hitID, corner) = model.hitTestROICornerHandle(atDevice: dp) {
            model.beginResizingManagedROI(hitID, corner: corner)
            isResizingManagedROI = true
            resizeCursor(for: corner).set()
            return
        }
        // Direct on-canvas click-to-select (with ⌘-toggle / ⇧-extend multi-select) & drag-to-move for managed ROIs.
        let cmdDown = event.modifierFlags.contains(.command)
        let shiftDown = event.modifierFlags.contains(.shift)
        if let model, !panMod, !model.isPlacingLandmark, model.showManagedROIs, !model.managedROIs.isEmpty,
           let hitID = model.hitTestManagedROI(atDevice: dp, includeLargeUnselectedInterior: cmdDown || shiftDown) {
            if cmdDown || shiftDown {
                model.selectManagedROI(hitID, toggle: cmdDown, extend: shiftDown && !cmdDown)
                return
            }
            if event.clickCount == 2 {
                model.zoomToManagedROI(hitID)
                return
            }
            model.beginDraggingManagedROI(hitID, atDevice: dp)
            isMovingManagedROI = true
            NSCursor.openHand.set()
            return
        }
        // Double-click in Split Grid expands the clicked tile (individual channel soloed, or Composite/Merged);
        // outside image bounds or in single view, double-click fits to window (never during landmark/spot/seam/cell hits).
        if event.clickCount == 2, !panMod,
           model?.isPlacingLandmark != true,
           model?.hitTestSpot(atDevice: dp) == nil,
           model?.hitTestSeamPill(atDevice: dp) == nil,
           model?.hasCellAt(device: dp) != true {
            if let model, model.splitGrid, model.handleSplitGridDoubleClick(atDevice: dp) {
                return
            }
            model?.fit()
            return
        }
        lastDragPoint = convert(event.locationInWindow, from: nil)
        // Option/Space-click pans only — never fire cell/spot selection on a pan-modified click!
        pendingClickDevice = panMod ? nil : dp
    }

    override func mouseDragged(with event: NSEvent) {
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        if isDraggingRulerEndpoint {
            model?.dragRulerEndpoint(toDevice: dp, snapAngle: event.modifierFlags.contains(.shift))
            model?.updateCursor(device: dp, skipHitTest: true)
            NSCursor.closedHand.set()
            return
        }
        if isResizingSpotROI {
            model?.resizeSpotROI(toDevice: dp, constrainSquare: event.modifierFlags.contains(.shift))
            model?.updateCursor(device: dp, skipHitTest: true)
            return
        }
        if isMovingSpotROI {
            model?.dragSpotROI(toDevice: dp)
            model?.updateCursor(device: dp, skipHitTest: true)
            if model?.isDraggingSpotROIMutated == true {
                NSCursor.closedHand.set()
            }
            return
        }
        if isResizingManagedROI {
            model?.resizeManagedROI(toDevice: dp, constrainSquare: event.modifierFlags.contains(.shift))
            model?.updateCursor(device: dp, skipHitTest: true)
            return
        }
        if isMovingManagedROI {
            model?.dragManagedROI(toDevice: dp)
            model?.updateCursor(device: dp, skipHitTest: true)
            if model?.draggingROIDidMutate == true {
                NSCursor.closedHand.set()
            }
            return
        }
        if isDrawingManagedROI {
            guard let model, model.roiDrawTool != .none else { isDrawingManagedROI = false; return }
            model.roiToolMouseDragged(atDevice: dp, constrainSquare: event.modifierFlags.contains(.shift))
            model.updateCursor(device: dp, skipHitTest: true)
            return
        }
        if isDrawingSpotROI {
            guard model?.spotROIMode == true else { isDrawingSpotROI = false; return }
            model?.spotROIDragConstrained(device: dp, constrainSquare: event.modifierFlags.contains(.shift))
            model?.updateCursor(device: dp, skipHitTest: true)
            return
        }
        if isMeasuring {
            guard model?.rulerMode == true else { isMeasuring = false; return }
            model?.rulerDrag(device: dp, snapAngle: event.modifierFlags.contains(.shift))
            model?.updateCursor(device: dp, skipHitTest: true)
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
        model?.updateCursor(device: dp, skipHitTest: true)
    }

    override func mouseUp(with event: NSEvent) {
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        if isDraggingRulerEndpoint {
            isDraggingRulerEndpoint = false
            model?.endDraggingRulerEndpoint()
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isResizingSpotROI {
            isResizingSpotROI = false
            model?.endResizingSpotROI()
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isMovingSpotROI {
            isMovingSpotROI = false
            model?.endDraggingSpotROI()
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isResizingManagedROI {
            isResizingManagedROI = false
            model?.endResizingManagedROI()
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isMovingManagedROI {
            isMovingManagedROI = false
            model?.endDraggingManagedROI()
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isDrawingManagedROI {
            isDrawingManagedROI = false
            if let model, model.roiDrawTool != .none {
                model.roiToolMouseUp(atDevice: dp, constrainSquare: event.modifierFlags.contains(.shift))
            }
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isDrawingSpotROI {
            isDrawingSpotROI = false
            if model?.spotROIMode == true {
                model?.spotROIEndConstrained(device: dp, constrainSquare: event.modifierFlags.contains(.shift))
            }
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        if isMeasuring {
            isMeasuring = false
            if model?.rulerMode == true {
                model?.rulerReleaseUp(device: dp, snapAngle: event.modifierFlags.contains(.shift))
            }
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
            return
        }
        lastDragPoint = nil
        let wasPanning = isPanning
        if isPanning {
            isPanning = false
            model?.updateCursor(device: dp)
            updateCanvasCursor(device: dp, modifiers: event.modifierFlags)
        }
        if !wasPanning, let click = pendingClickDevice, let model {
            if !model.handleLandmarkClick(atDevice: click),
               !model.handleSeamPillClick(atDevice: click),
               !model.handleSpotClick(atDevice: click) {
                let hitCell = model.hasCellAt(device: click)
                model.selectCell(atDevice: click)
                if !hitCell {
                    var changed = false
                    if model.selectedROIID != nil || !model.selectedROIIDs.isEmpty {
                        model.selectedROIID = nil
                        model.selectedROIIDs.removeAll()
                        changed = true
                    }
                    if model.selectedSpotID != nil {
                        model.selectedSpotID = nil
                        changed = true
                    }
                    if changed { model.requestRedraw() }
                }
            }
        }
        pendingClickDevice = nil
    }

    // MARK: Zoom (works both in key windows and background/inactive windows under pointer)

    func handleMagnify(magnification: Double, screenPoint: NSPoint) {
        let dp = devicePoint(screenPoint: screenPoint)
        lastMouseDevicePoint = dp
        model?.zoom(by: exp(magnification), anchor: dp)
        model?.updateCursor(device: dp, skipHitTest: true)
    }

    func handleSmartMagnify(screenPoint: NSPoint) {
        guard let model else { return }
        let dp = devicePoint(screenPoint: screenPoint)
        lastMouseDevicePoint = dp
        if model.isFitMode {
            // On small images where Fit is already >= 100%, zoom IN to 2x Fit rather than zooming out to 100%!
            let target = max(1.0, model.scale >= 1.0 ? model.scale * 2.0 : 1.0)
            model.zoom(by: target / max(model.scale, 0.0001), anchor: dp)
        } else {
            model.fit()
        }
        model.updateCursor(device: dp)
    }

    func handleScrollWheel(_ event: NSEvent, screenPoint: NSPoint? = nil) {
        guard let model else { return }
        let dp = screenPoint.map { devicePoint(screenPoint: $0) } ?? devicePoint(event)
        lastMouseDevicePoint = dp
        let zoomModifier = !event.modifierFlags.intersection([.command, .option]).isEmpty
        if !event.hasPreciseScrollingDeltas {
            // Classic mouse wheel: notch-based zoom anchored at the cursor.
            lockedScrollMode = nil
            lastEndedScrollMode = nil
            let dy = Double(event.scrollingDeltaY)
            guard dy != 0 else { return }
            model.zoom(by: exp(dy * 0.12), anchor: dp)
            model.updateCursor(device: dp, skipHitTest: true)
            return
        }

        // Lock trackpad gesture mode on `.mayBegin`/`.began` so momentum coasting never flips mid-scroll
        // between pan and zoom; unphased precise events resolve fresh from `zoomModifier` without sticking.
        let mode: ScrollGestureMode
        if event.phase == [] && event.momentumPhase == [] {
            lockedScrollMode = nil
            lastEndedScrollMode = nil
            mode = zoomModifier ? .zoom : .pan
        } else {
            if event.phase == .mayBegin || event.phase == .began {
                lastEndedScrollMode = nil
                lockedScrollMode = zoomModifier ? .zoom : .pan
            } else if event.phase != [] && lockedScrollMode == nil {
                lockedScrollMode = zoomModifier ? .zoom : .pan
            } else if event.momentumPhase == .began && lockedScrollMode == nil {
                if let ended = lastEndedScrollMode, CFAbsoluteTimeGetCurrent() - ended.timestamp <= 0.2 {
                    lockedScrollMode = ended.mode
                }
                lastEndedScrollMode = nil
            }
            mode = lockedScrollMode ?? (zoomModifier ? .zoom : .pan)
        }
        if mode == .zoom {
            let dy = Double(event.scrollingDeltaY)
            if dy != 0 {
                model.zoom(by: exp(dy * 0.01), anchor: dp)
                model.updateCursor(device: dp, skipHitTest: true)
            }
        } else {
            // Trackpad two-finger scroll: pan, content follows fingers.
            let s = backingScale
            model.pan(deviceDelta: CGPoint(x: event.scrollingDeltaX * s, y: event.scrollingDeltaY * s))
            model.updateCursor(device: dp, skipHitTest: true)
        }
        if event.phase == .ended && event.momentumPhase == [] {
            lastEndedScrollMode = (mode, CFAbsoluteTimeGetCurrent())
            lockedScrollMode = nil
        } else if event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            lockedScrollMode = nil
            lastEndedScrollMode = nil
        }
    }

    override func magnify(with event: NSEvent) {
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        model?.zoom(by: exp(Double(event.magnification)), anchor: dp)
        model?.updateCursor(device: dp, skipHitTest: true)
    }

    override func smartMagnify(with event: NSEvent) {
        guard let model else { return }
        let dp = devicePoint(event)
        lastMouseDevicePoint = dp
        if model.isFitMode {
            // On small images where Fit is already >= 100%, zoom IN to 2x Fit rather than zooming out to 100%!
            let target = max(1.0, model.scale >= 1.0 ? model.scale * 2.0 : 1.0)
            model.zoom(by: target / max(model.scale, 0.0001), anchor: dp)
        } else {
            model.fit()
        }
        model.updateCursor(device: dp)
    }

    override func scrollWheel(with event: NSEvent) {
        handleScrollWheel(event)
    }

    // MARK: Keyboard fallbacks (FieldglassApp.mainKeyMonitor handles Esc/Return/Delete/Arrow/folder shortcuts uniformly)

    override func keyDown(with event: NSEvent) {
        let nonShiftMods = event.modifierFlags.intersection([.command, .option, .control])
        guard nonShiftMods.isEmpty else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 {
            if model?.isLoading == true { model?.cancelLoad(); return }
            if model?.escapeAction() == true { return }
        }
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
        model.handleDroppedURLs(urls)
        return true
    }
}
