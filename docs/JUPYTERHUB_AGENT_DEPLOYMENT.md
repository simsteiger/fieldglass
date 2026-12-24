# Fieldglass Web (DIPS + Spatial) — Multi-User JupyterHub Deployment Guide (Agent README)

> **Audience:** Cluster administrators or infrastructure automation agents deploying **Fieldglass Web** (`dips-spatial[web]`) site-wide into a shared **JupyterHub + JupyterLab** environment (including Slurm / `batchspawner` HPC clusters with `jupyter-server-proxy` and optional `jupyterlab-lmod`).
>
> **Goal:** Give every JupyterHub user a 1-click **"Fieldglass Spatial"** Launcher tile (next to `napari` / `Fiji` / `RStudio`) that runs on the user's own compute node over a private **`0600` Unix domain socket** (zero TCP ports exposed), proxied transparently through JupyterHub's existing HTTPS/SSO authentication, for exploring both **DIPS microscopy** (`.ims`, DIPS stitched/corrected/denoised TIFFs, `dips-coords/v2`, Cellpose masks, Z-stacks) and **paired spatial transcriptomics + re-imaging** (`.fgspatial`, `SpatialData` `.zarr`, 10x Xenium) directly off shared cluster storage with **zero data downloads**.

---

## 1. Architecture & Multi-User Security Model

| Property | Design |
|---|---|
| **Process isolation** | Runs inside the user's own single-user Jupyter server / Slurm job under the user's own UNIX UID/GID (standard POSIX / ACL file permissions apply automatically). |
| **Network exposure** | **Zero TCP ports opened.** Uses `uvicorn --uds {unix_socket}` with `jupyter-server-proxy` `"unix_socket": True` (private `0600` socket inside `$JUPYTER_RUNTIME_DIR`). |
| **Authentication** | Delegates auth to JupyterHub's reverse proxy (`--jupyter-proxy-mode`). Refuses `--jupyter-proxy-mode` on any non-loopback TCP host. |
| **Path sandboxing** | Canonical `Path.resolve()` sandbox (`--root ...`) rejects directory traversal (`..`) and symlink escapes outside configured roots (`403 Forbidden`). |
| **Zero external requests** | All WebGL2 darkroom JS/CSS assets are bundled inside `dips_spatial/web/static/` with strict `Content-Security-Policy` (`default-src 'self'`). Works completely air-gapped / behind institutional firewalls. |
| **NFS / parallel-FS safety** | Bounded LRU tile/pyramid cache (`--cache-mb 512`) + `1.5 s` time-budgeted dataset discovery + direct **Open Path…** bar so huge shared storage mounts never stall server startup. |
| **Environment isolation** | Installed in a dedicated read-only venv (e.g. `/opt/tools/fieldglass-web/venv`), completely decoupled from the JupyterLab single-user Python environment. |

---

## 2. Step-by-Step Installation Checklist (for an Infrastructure Agent)

### Step 1 — Create an Isolated Read-Only Environment

Install `dips-spatial` with its `[web]` (and optionally `[spatialdata]`) extras into a dedicated system prefix so it never alters or conflicts with the JupyterHub single-user environment:

```bash
export FG_PREFIX="/opt/tools/fieldglass-web"
mkdir -p "${FG_PREFIX}"

# Python 3.11 or 3.12 recommended (uv or python -m venv)
python3.11 -m venv "${FG_PREFIX}/venv"
"${FG_PREFIX}/venv/bin/pip" install --upgrade pip

# Install from your internal wheel/git mirror or local checkout of dips-spatial:
"${FG_PREFIX}/venv/bin/pip" install \
  "/path/to/dips-spatial[web]" \
  # optional: add "[web,spatialdata]" to open raw SpatialData .zarr stores directly

# Ensure world-readable / executable for all cluster users:
chmod -R a+rX "${FG_PREFIX}"
```

Verify the installed CLI & UDS flag:
```bash
"${FG_PREFIX}/venv/bin/python" -m dips_spatial.web.app --help | grep -E "uds|jupyter-proxy-mode|root"
```

### Step 2 — Install the Launcher SVG Icon

Write a clean icon readable by all users to `${FG_PREFIX}/share/fieldglass-icon.svg`:

```bash
mkdir -p "${FG_PREFIX}/share"
cat > "${FG_PREFIX}/share/fieldglass-icon.svg" << 'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">
  <defs>
    <linearGradient id="fgBg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#0b1020"/>
      <stop offset="100%" stop-color="#17233d"/>
    </linearGradient>
    <linearGradient id="fgRing" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#38bdf8"/>
      <stop offset="50%" stop-color="#34d399"/>
      <stop offset="100%" stop-color="#f472b6"/>
    </linearGradient>
  </defs>
  <rect x="2" y="2" width="60" height="60" rx="14" fill="url(#fgBg)" stroke="#334155" stroke-width="2"/>
  <circle cx="32" cy="32" r="17" fill="none" stroke="url(#fgRing)" stroke-width="3.5"/>
  <line x1="32" y1="11" x2="32" y2="53" stroke="#38bdf8" stroke-width="1.5" stroke-dasharray="3 2" opacity="0.85"/>
  <circle cx="24" cy="28" r="3.2" fill="#38bdf8"/>
  <circle cx="39" cy="26" r="2.6" fill="#34d399"/>
  <circle cx="37" cy="39" r="3.0" fill="#f472b6"/>
  <circle cx="25" cy="38" r="2.0" fill="#facc15"/>
</svg>
EOF
chmod 644 "${FG_PREFIX}/share/fieldglass-icon.svg"
```

### Step 3 — Register the Site-Wide Tile in `jupyter_server_config.py`

Locate the single-user environment's system config file (typically `<USER_ENV>/etc/jupyter/jupyter_server_config.py`, **after** existing `c.ServerProxy.servers` and `c.Lmod.launcher_pins` blocks!).

**CRITICAL RULES:**
1. Always **merge** into `c.ServerProxy.servers` (`c.ServerProxy.servers["fieldglass"] = ...` or `.update(...)`). **Never** reassign `c.ServerProxy.servers = {...}`, which would wipe out `Desktop`, `RStudio`, `napari`, `Fiji`, `vscode`, etc.
2. Compute each user's allowed `--root` directories **dynamically per user** via a callable `command` function (checking `$HOME`, `$JUPYTERHUB_ROOT_DIR`, optional `FIELDGLASS_WEB_ROOTS`, and any readable institutional data mounts — always putting fast/small paths first and never failing if a mount doesn't exist for a given user!).
3. If the cluster uses **`jupyterlab-lmod` (5.x)**, its module-aware launcher hides every `jupyter-server-proxy` tile unless its server key (`"fieldglass"`) is appended to **`c.Lmod.launcher_pins`**!

Append the following block to `<USER_ENV>/etc/jupyter/jupyter_server_config.py`:

```python
# --- Fieldglass Spatial & DIPS Web Explorer (site-wide, 0600 unix socket) -----
import os as _fg_os

_FG_PREFIX = "/opt/tools/fieldglass-web"
_FG_PYTHON = f"{_FG_PREFIX}/venv/bin/python"
_FG_ICON = f"{_FG_PREFIX}/share/fieldglass-icon.svg"

# Customize cluster-wide shared data mounts that users may browse (POSIX permissions still apply).
# Fast / user-scoped roots come first; non-existent or unreadable paths are skipped automatically.
_FG_SHARED_MOUNTS = [
    # Examples — replace with your cluster's shared microscopy / spatial storage roots:
    # "/media",
    # "/mnt/shared-storage",
    # "/scratch",
]


def _fieldglass_command(unix_socket):
    roots = []
    # 1. Optional per-user override (colon-separated paths)
    env_roots = _fg_os.environ.get("FIELDGLASS_WEB_ROOTS", "").strip()
    if env_roots:
        for entry in env_roots.split(_fg_os.pathsep):
            p = _fg_os.path.expanduser(entry.strip())
            if p and _fg_os.path.isdir(p) and p not in roots:
                roots.append(p)

    # 2. User home / notebook root (always fast & personal)
    for candidate in (
        _fg_os.environ.get("JUPYTERHUB_ROOT_DIR", ""),
        _fg_os.environ.get("HOME", ""),
    ):
        p = _fg_os.path.expanduser(candidate) if candidate else ""
        if p and _fg_os.path.isdir(p) and p not in roots:
            roots.append(p)

    # 3. Cluster-wide shared microscopy / spatial mounts (filtered to readable dirs)
    for m in _FG_SHARED_MOUNTS:
        if _fg_os.path.isdir(m) and _fg_os.access(m, _fg_os.R_OK | _fg_os.X_OK) and m not in roots:
            roots.append(m)

    cmd = [
        _FG_PYTHON,
        "-m",
        "dips_spatial.web.app",
        "--uds",
        unix_socket,
        "--jupyter-proxy-mode",
        "--cache-mb",
        _fg_os.environ.get("FIELDGLASS_WEB_CACHE_MB", "512"),
    ]
    for r in roots:
        cmd.extend(["--root", r])
    return cmd


if _fg_os.path.isfile(_FG_PYTHON):
    c.ServerProxy.servers["fieldglass"] = {
        "command": _fieldglass_command,
        "unix_socket": True,
        "timeout": 60,
        "absolute_url": False,
        "new_browser_tab": True,
        "launcher_entry": {
            "enabled": True,
            "title": "Fieldglass Spatial",
            "icon_path": _FG_ICON,
            "path_info": "fieldglass/",
        },
    }
    # Required when jupyterlab-lmod manages the Launcher; harmless otherwise:
    try:
        _pins = list(c.Lmod.launcher_pins) if isinstance(c.Lmod.launcher_pins, (list, tuple)) else []
        if "fieldglass" not in _pins:
            c.Lmod.launcher_pins = _pins + ["fieldglass"]
    except Exception:
        pass
```

*(Note: verify that `jupyter-server-proxy >= 4.0` is enabled in the single-user environment. With `absolute_url: False` and `path_info: "fieldglass/"`, JupyterHub serves the app at `<hub-base>/user/<username>/fieldglass/` and strips the prefix cleanly before forwarding to the Unix socket; all frontend JS/CSS/API paths in `Fieldglass Web` are strictly relative `./static/...` and `./api/...`.)*

---

## 3. Supported Workflows Out of the Box for All Users

Once enabled, users simply click **Fieldglass Spatial** in the JupyterLab Launcher (or open `<hub-base>/user/<username>/fieldglass/?dataset=/path/to/file`) and get:

### A. DIPS & General Confocal / Fluorescence Microscopy
- **Andor Dragonfly `.ims` (HDF5)** with automatic logical `ImageSizeZ` handling (drops trailing all-zero HDF5 pad planes), Z-slice scrubbing, and orthogonal **XZ / YZ cutouts**.
- **DIPS outputs** (stitched mosaics, `_corrected`, `_denoised`, `stitching_metadata.json` `dips-coords/v2` pixel-to-source-tile provenance, Cellpose label masks).
- **16-bit WebGL2 darkroom** at 60 fps client-side: per-channel B/W contrast sliders, `1–99%`, `Smart`, 8 LUTs (`Gray`, `Blue`, `Green`, `Cyan`, `Magenta`, `Fire`, `Viridis`, `Cyan Hot`), calibrated scale bar (`B`), ruler + line intensity profile (`R`), and 1-click publication crop PNG export.

### B. Paired Spatial Transcriptomics + Re-Imaging QC
- **`.fgspatial` companion bundles** (generated by `dips-spatial export` / `dips spatial export` from Xenium + Dragonfly, or any `SpatialData` + multi-tool segmentation comparison).
- **10x Xenium directories (`experiment.xenium`)** and **`SpatialData` `.zarr`** stores.
- **Cross-modality alignment QC:** Split-Curtain Wipe (`W`), Cyan/Magenta Anaglyph (`A`), Signed Residual (`D`), and dense `registration_error_um` heatmap (`E`).
- **Multi-tool `uint32` dual-mask diff** (>65,535 cells, e.g., Vendor Xenium vs. Confocal Cellpose / StarDist / InstanSeg / Proseg / Baysor) with split/merge highlighting.
- **Viewport-indexed WebGL2 instanced transcripts** (250k–2M+ RNA points filtered live by Gene, QV, stability $S_{mc}$, and reassignment status) + **Priority Acquisition Queue $U(r)$** + append-only **`adjudications.jsonl`** review verdicts shared 1:1 with the native macOS Fieldglass app.

### C. Notebook Inline Helper (Optional)
From any JupyterHub notebook (even if the user's notebook kernel does not have `dips-spatial` installed!), users can link straight to their site-wide proxy:

```python
import os, urllib.parse
from IPython.display import HTML, display

dataset = "/path/to/study.fgspatial"  # or .ims, .tif, Xenium dir
prefix = os.environ["JUPYTERHUB_SERVICE_PREFIX"].rstrip("/")
url = f"{prefix}/fieldglass/?dataset={urllib.parse.quote(dataset, safe='')}"
display(HTML(f'<a href="{url}" target="_blank">Open in Fieldglass Spatial ↗</a>'
             f'<iframe src="{url}" width="100%" height="780" style="border:0"></iframe>'))
```

---

## 4. Automated Verification Checklist (Run Before Cutover)

An infrastructure agent deploying this site-wide **must verify all 5 checks** before declaring success:

1. **Config merge & existing tiles intact:**
   ```bash
   <USER_ENV>/bin/jupyter-server --show-config 2>&1 | grep -A 12 -E "^Lmod$|^ServerProxy$"
   ```
   - Confirm `"fieldglass"` is present in `ServerProxy.servers` AND in `Lmod.launcher_pins` (if `jupyterlab-lmod` is installed).
   - Confirm **every pre-existing system tile** (`desktop`, `vscode`, `rstudio*`, `napari`, `fiji`, etc.) is still listed.

2. **Zero-TCP-port Unix domain socket boot & HTTP 200 smoke test:**
   ```bash
   /opt/tools/fieldglass-web/venv/bin/python - << 'PY'
   import os, subprocess, tempfile, time, httpx

   with tempfile.TemporaryDirectory() as td:
       sock = os.path.join(td, "fg.sock")
       p = subprocess.Popen([
           "/opt/tools/fieldglass-web/venv/bin/python", "-m", "dips_spatial.web.app",
           "--uds", sock, "--jupyter-proxy-mode", "--root", td,
       ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
       try:
           with httpx.Client(transport=httpx.HTTPTransport(uds=sock), base_url="http://localhost") as c:
               for _ in range(150):
                   if p.poll() is not None:
                       raise RuntimeError(p.stderr.read())
                   if os.path.exists(sock):
                       try:
                           if c.get("/api/health", timeout=1).status_code == 200:
                               break
                       except Exception:
                           pass
                   time.sleep(0.1)
               assert c.get("/api/health").status_code == 200
               assert c.get("/").status_code == 200
               assert c.get("/static/app.js").status_code == 200
               assert c.get("/static/webgl_darkroom.js").status_code == 200
               # Security: path traversal outside sandbox MUST return 403
               assert c.get("/api/info", params={"dataset": "/etc/passwd"}).status_code == 403
               print("PASS: UDS boot, static bundle, and 403 sandbox enforcement verified.")
       finally:
           p.terminate()
           p.wait(timeout=5)
   PY
   ```

3. **Unprivileged user permission check:** Run the smoke test above as a normal non-root cluster user (not `root`) to confirm `${FG_PREFIX}` permissions (`a+rX`) and temp/cache writes work cleanly.

4. **End-to-end browser verification in JupyterLab:**
   - Start a test JupyterLab single-user server.
   - Verify the **Fieldglass Spatial** tile with its SVG icon appears in the Launcher.
   - Click the tile → verify browser opens `<hub-base>/user/<user>/fieldglass/` with HTTP `200`, zero 404s in DevTools Network tab (relative `./static/` and `./api/`), zero external CDN requests, and WebGL2 canvas renders a test `.fgspatial` or `.tif`/`.ims`.

5. **Clean rollback:** Remove the `# --- Fieldglass Spatial & DIPS Web Explorer` block from `<USER_ENV>/etc/jupyter/jupyter_server_config.py` and optionally delete `/opt/tools/fieldglass-web`. Zero user files, notebooks, or other JupyterLab extensions are affected.
