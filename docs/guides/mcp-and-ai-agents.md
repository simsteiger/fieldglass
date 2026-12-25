# MCP Server & AI Agent Integration

Both **Fieldglass** (`fieldglass --mcp`) and **DIPS Studio** (`DIPSStudio --mcp`) ship native, zero-dependency **Model Context Protocol (MCP 2024-11-05)** servers over standard JSON-RPC 2.0 `stdio`.

Connect **Claude Desktop, Claude Code, Cursor, Antigravity, Orca, Gemini CLI, or Codex** directly to your local Apple Silicon microscopy & DIPS toolchain — letting AI agents inspect raw 16-bit images, visually examine fluorescence composites, measure ROIs, count particles, compute Costes colocalization, audit stitching seams & `.fgspatial` registration errors, author Fiji `RoiSet.zip` archives, and open live views straight inside Fieldglass.

---

## Quick Setup (`.mcp.json` / Claude Desktop / Cursor / Antigravity)

Copy the ready-to-use JSON from **Fieldglass › Copy MCP Server Config…** or paste directly into your MCP client config:

```json
{
  "mcpServers": {
    "fieldglass": {
      "command": "/Applications/Fieldglass.app/Contents/MacOS/Fieldglass",
      "args": ["--mcp"]
    },
    "dips-studio": {
      "command": "/Applications/DIPSStudio.app/Contents/MacOS/DIPSStudio",
      "args": ["--mcp"]
    }
  }
}
```

---

## Fieldglass MCP Tools (`fieldglass --mcp`)

| Tool | Description |
|---|---|
| `inspect_image` | Reads `.ims`, OME-TIFF/BigTIFF, OME-Zarr, `.npy`, `.nrrd`, PNG, or `.fgspatial`: dimensions, `µm/px`, Z/T stack info, per-channel 16-bit percentiles, saturation counts, Smart windows, DIPS stages, masks, seams & spots |
| `render_preview` | Exports composite, Split-Channel Grid, or Signed Residual PNG (with optional crop, MIP, scale bar, masks, seams, recipe) and returns an **inline base64 PNG image** so vision models can see the microscopy data directly |
| `measure_rois` | Exact raw 16-bit multi-channel quantification (`Area µm²`, `Mean`, `StdDev`, `Median`, `Min`, `Max`, `IntDen`, `RawIntDen`) from inline ROIs or `.roi` / `RoiSet.zip` |
| `threshold_and_particles` | Runs Otsu, Triangle, Yen, Li, Moments, or manual thresholding + 8-connected particle counting (optionally ROI-scoped & exporting detected particles to Fiji `RoiSet.zip`) |
| `colocalization` | Computes Pearson's $r$, $r_{>thr}$, Costes thresholded Manders' $tM_1/tM_2$, Li's ICQ, and Costes auto-thresholds across channels or cross-modality against a partner image |
| `inspect_stitch_seams` | Audits DIPS `stitching_metadata.json` (`coords-v2` / Huber IRLS) tile layout, mean/max residuals, and worst seams |
| `inspect_spotiflow` | Summarizes Spotiflow detections per channel, passing threshold counts, and run list |
| `inspect_spatial_bundle` | Audits `.fgspatial` cross-modality bundles (registration residuals, Z-alignment, dual-mask split/merge diff, top fragile cells, top reassigned genes, priority ROIs) |
| `record_spatial_adjudication` | Persists structured cell adjudications (`genuine`, `overlap`, `merge`, `expand`, `reg_err`, `unresolved`) to `adjudications.json` |
| `create_imagej_rois` | Writes lossless binary ImageJ `.roi` / `RoiSet.zip` files programmatically for Fieldglass & Fiji |
| `list_fiji_luts` | Lists installed `/Applications/Fiji.app/luts/*.lut` & user LUTs |
| `open_in_fieldglass` | Opens any image, `.fgspatial`, `.fgproject`, or ROI live inside `/Applications/Fieldglass.app` |

### Built-In MCP Prompts
- `microscopy_qc_audit` — Full automated saturation, calibration, seam, spot, and visual preview QC report
- `quantify_regions_and_coloc` — Auto-threshold + particle analysis + Costes 2D colocalization workflow
- `spatial_reimaging_forensics` — Cross-modality Xenium + Confocal registration & bleed-through audit

---

## DIPS Studio MCP Tools (`DIPSStudio --mcp`)

- `dips_list_environments` — Lists local `dips` installations + SSH aliases from `~/.ssh/config`
- `dips_introspect_schema` — Live Click CLI schema introspection (local or remote SSH host) so AI agents never hallucinate outdated DIPS flags
- `dips_scan_ims_folder` — Header-only `.ims` folder preflight (channels, tile grid, voxel sizes, `experiment.yaml`)
- `dips_write_experiment_yaml` — Generates/updates `experiment.yaml` for raw `.ims`-only folders
- `dips_build_pipeline_plan` — Builds validated bash / Slurm `sbatch` scripts (local or remote)
- `dips_run_pipeline` & `dips_detect_outputs` — Runs pipelines and surfaces exact stitches, masks & seams for Fieldglass inspection
