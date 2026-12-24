# Security Policy

## Reporting a Vulnerability

If you discover a security issue in Fieldglass (for example, malformed TIFF/HDF5/Zarr/ROI/LUT parsing crashes, memory safety issues, or macro-escaping bugs in Fiji handoff), please report it privately via GitHub Security Advisories on this repository rather than opening a public issue.

## Security Design Principles

- **Offline-first & local execution**: Fieldglass makes zero network telemetry calls and never uploads images, metadata, or ROIs.
- **No silent external mutations**: Installing the optional Fiji bridge macro (`/Applications/Fiji.app/macros/AutoRun/Fieldglass_Bridge.ijm`) or CLI symlink requires an explicit user menu click.
- **Strict bounds checking**: Binary decoders (TIFF/BigTIFF, Imaris HDF5, ImageJ `.roi`/`RoiSet.zip`, Fiji `.lut`, NumPy `.npy`, NRRD, OME-Zarr, `FGPTS001` mapped buffers) validate lengths, offsets, and IFD cycle limits before allocation.
