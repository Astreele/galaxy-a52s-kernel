# CI Build Branch (`ci-build`)

This branch adds a **manually triggered GitHub Actions workflow** without touching `main`, so you can keep syncing `main` directly from `kusti420/galaxy-a52s-kernel` on the GitHub web UI with **zero merge conflicts**.

## One-time GitHub Fork Setup

1. Fork `kusti420/galaxy-a52s-kernel` to your GitHub account.
2. Push this `ci-build` branch to your fork:
   ```bash
   git remote add fork https://github.com/<you>/galaxy-a52s-kernel.git
   git push -u fork ci-build
   ```
3. On GitHub:
   - **Settings → General → Default branch** → switch default branch to **`ci-build`** (GitHub Actions only shows the **"Run workflow"** button for workflows on the default branch).
   - **Settings → Actions → General → Workflow permissions** → ensure **Read and write permissions** is allowed (the `commit-parts` job also declares `permissions: contents: write` so updated `vendor_boot`/`dtbo` parts can be pushed back to `ci-build`).
   - Keep **`main`** untouched — click **Sync fork → Update branch** on `main` whenever upstream updates.
4. Create your ROM images repo (default `https://github.com/Astreele/rom-images`, branch `infinity-x`) containing:
   - `boot.img`
   - `vendor_boot.img`
   - `dtbo.img`
   - *(optional)* `vbmeta.img`, `live.dtb`
   If that repo is private, add a PAT with `contents: read` access as a repository secret named `ROM_IMAGES_TOKEN`.

## Workflow Inputs

A push to the **`6.18-dev`** branch automatically builds the single `6.18-ack` variant from `source_ref=astra` (6.18 Astra kernel).

Go to **Actions → Build Galaxy A52s Kernel → Run workflow**:

- **`build_all`**: build all 4 variants at once (overrides individual checkboxes).
- **Individual checkboxes** (pick one or any combination):
  - `build_612_bsp` — `6.12.81` Qualcomm BSP (**pure GKI 2.0**, `android16-6.12`)
  - `build_618_ack` — `6.18.70` ACK forward-port (GKI 2.0-based, `android17-6.18-lts`); with `source_ref=astra` it applies the Astra overlay (BakaSU + SUSFS + NoMount + Mountify + Droidspaces) and kernel release `6.18.70-Astra-4k-g9a2b741e3933`
  - `build_612_97_plain` — `6.12.97` One UI 9 plain (GKI 2.0-based patched `Image`)
  - `build_612_97_susfs` — `6.12.97` One UI 9 ReSukiSU + SUSFS (GKI 2.0-based patched `Image`)
- **`source_ref`**: branch/tag/SHA containing upstream kernel sources (default `main`).
- **`rom_images_repo`**: git URL containing `boot.img`, `vendor_boot.img`, `dtbo.img` (default `https://github.com/Astreele/rom-images`).
- **`rom_images_branch`**: branch inside `rom_images_repo` (default `infinity-x`).
- **`packaging_mode`**:
  - `auto` *(default)*: builds full TWRP zip + repacks `boot.img`, `vendor_boot.img`, and `dtbo.img` when ROM images are present.
  - `zip-required`: fails if `rom_images_repo` is missing or zip creation fails.
  - `artifacts-only`: skips packaging and uploads raw `Image`, modules, DTBs, configs, `SHA256SUMS`, and logs.
- **`force_rebuild_parts`**: force rebuilding and re-committing the 4 `vendor_boot`/`dtbo` files even when the cached hash matches.

## Auto-Built & Auto-Cached `vendor_boot` / `dtbo` Parts

You do **not** need to extract files from an old release zip. For every variant (including **`6.18-ack`**), `ci/build-vendor-parts.sh` builds all 4 files directly from source:

- `vendor_boot.dtb` (via `drivers612/boarddt/check-dt.sh`, `kexec/mkandroidtree.sh`, and `bsp618/android/mkdtb-618.sh` for 6.18 with the kexec-only `a52ram` node stripped for real boot)
- `vendor-cmdline.txt` (with `androidboot.a52sxq.k612vb=1` / `k618vb=1`, and `sched_proxy_exec=0` for 6.18)
- `vendor-ramdisk-a52.cpio.lz4` (matching compiled `.ko` modules ordered from `first-stage.a52sxq.list` + `bsp618/android/stage-618/*/load.list` + `drivers612/modem/stages/`, `depmod`-indexed, LZ4 legacy compressed)
- `dtbo.raw` (compiled from `drivers612/realboot/dts/a52sxq-realboot-dtbo.dts`)

After building, the **`commit-parts`** job saves them per ROM branch and variant to `ci/generated/<rom-branch>/<variant>/` on **`ci-build`** along with `inputs.sha256` and `meta.txt` (using `[skip ci]`). Switching `rom_images_branch` (for example between `infinity-x` and `lineageos`) keeps each ROM's cached parts separate instead of overwriting them; runs without ROM images use `ci/generated/no-rom/<variant>/`.

On future runs, `ci/vendor-parts-hash.sh` hashes the relevant DT/driver/patch files, `KREL`, `rom_images` `dtbo.img`, and CI scripts:
- **Hash matches + all 4 files present** → reuses the committed files immediately.
- **Anything changed (or `force_rebuild_parts=true`)** → automatically rebuilds and updates `ci/generated/<rom-branch>/<variant>/` on `ci-build`.

Both **`6.12*`** and **`6.18-ack`** get full TWRP recovery zips (`a52s-<variant>-<sha>-twrp.zip` + restore zip) via `ci/mk-twrp-zip.sh` (using upstream's real `update-binary` and static arm64 `a52boot`). Always test a newly built zip carefully and keep the restore zip / Download mode ready.
