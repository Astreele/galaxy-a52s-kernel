# CI Build Branch (`ci-build`)

This branch adds a **manually triggered GitHub Actions workflow** without touching `main`, so you can keep syncing `main` directly from `kusti420/galaxy-a52s-kernel` on the GitHub web UI with **zero merge conflicts**.

## One-time GitHub Fork Setup

1. Fork `kusti420/galaxy-a52s-kernel` to your GitHub account.
2. Push this `ci-build` branch to your fork:
   ```bash
   git remote add fork https://github.com/<you>/galaxy-a52s-kernel.git
   git push -u fork ci-build
   ```
3. On GitHub: **Settings → General → Default branch** → switch default branch to **`ci-build`**.
   - **Why?** GitHub Actions only shows the **"Run workflow"** button in the web UI for workflow files that exist on the **default branch**.
   - Meanwhile, **`main`** stays 100% untouched — click **Sync fork → Update branch** on `main` whenever upstream pushes updates, and the workflow always checks out `source_ref` (default `main`) to build from!
4. Create your ROM images repo (default `https://github.com/Astreele/rom-images`, branch `infinity-x`) containing:
   - `boot.img`
   - `vendor_boot.img`
   - `dtbo.img`
   - *(optional)* `vbmeta.img`, `live.dtb`
   If that repo is private, add a PAT with `repo` / `contents: read` access as a repository secret named `ROM_IMAGES_TOKEN`.

## Workflow Inputs

Go to **Actions → Build Galaxy A52s Kernel → Run workflow**:

- **Build all (`build_all`)**: builds all 4 variants at once (overrides individual checkboxes).
- **Individual checkboxes** (pick one or any combination):
  - `build_612_bsp` — `6.12.81` Qualcomm BSP (**pure GKI 2.0**, `android16-6.12`)
  - `build_618_ack` — `6.18.33` ACK forward-port (GKI 2.0-based, `android17-6.18`)
  - `build_612_97_plain` — `6.12.97` One UI 9 plain (GKI 2.0-based patched `Image`)
  - `build_612_97_susfs` — `6.12.97` One UI 9 ReSukiSU + SUSFS (GKI 2.0-based patched `Image`)
- **`source_ref`**: branch/tag/SHA to build from (default `main`).
- **`rom_images_repo`**: git URL containing `boot.img`, `vendor_boot.img`, `dtbo.img` (default `https://github.com/Astreele/rom-images`).
- **`rom_images_branch`**: branch inside `rom_images_repo` (default `infinity-x`).
- **`packaging_mode`**:
  - `auto` *(default)*: repacks `boot.img` when ROM images are present; otherwise uploads `Image`, modules, DTBs, configs, `SHA256SUMS`, and logs.
  - `zip-required`: fails unless full flashable zip inputs are present.
  - `artifacts-only`: skips fetching `rom_images_repo`.

## Important Packaging Note (vs. `ghost_kernel_a52s_5g`)

Unlike a self-contained 5.4 kernel tree (which just flashes a new `Image` into the ROM's existing boot image), `6.12` / `6.18` GKI kernels require **matching out-of-tree first-stage modules** inside `vendor_boot.img` and a **merged board DTB**.

- This workflow already compiles the kernel `Image`, GKI/BSP/out-of-tree `.ko` modules, DTBs, configs, logs, and repacks `boot.img` using `a52boot` when `rom_images_repo` provides the ROM images.
- Upstream `kusti420/galaxy-a52s-kernel` does **not** commit the prebuilt kexec ramdisk reference archives (`drivers612/androidboot/out/<REF>-rd.cpio.gz` or `bsp618/android/out/<REF>-rd.cpio.gz`) or phone dumps (`testdev-PHONE2`) that `build-realboot.sh` expects.
- If you also add `vendor_boot.dtb`, `vendor-cmdline.txt`, `vendor-ramdisk-a52.cpio.lz4`, and `dtbo.raw` (extracted once with `a52boot extract` from a matching release/build) into `rom_images_repo`, `ci/build-variant.sh` will automatically repack `vendor_boot.img` + `dtbo.img` as well and invoke `drivers612/realboot/twrp/mk-ak-zips.sh` (for `6.12*`) to produce a full TWRP recovery zip (`full-twrp-zip-built`). Otherwise it finishes cleanly with `boot-img-repacked`.
