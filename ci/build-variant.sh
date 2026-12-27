#!/usr/bin/env bash
# Build one galaxy-a52s-kernel variant from an untouched checkout of main (in $WORK_DIR)
# and stage artifacts + optional ROM-repacked boot/dtbo images in $OUT_DIR.
set -euo pipefail

VARIANT="${1:?usage: build-variant.sh <6.12-bsp|6.18-ack|6.12.97-plain|6.12.97-susfs>}"
ROOT_WS="${GITHUB_WORKSPACE:-$(pwd)}"
WORK_DIR="${WORK_DIR:-$ROOT_WS/work}"
OUT_DIR="${OUT_DIR:-$ROOT_WS/release-out/$VARIANT}"
ANDROID_TREE="${ANDROID_TREE:-$ROOT_WS/android-prebuilts}"
HOST_TOOLS_DIR="${HOST_TOOLS_DIR:-$ROOT_WS/host-tools}"
ROM_IMAGES_DIR="${ROM_IMAGES_DIR:-}"
PACKAGING_MODE="${PACKAGING_MODE:-auto}"
SOURCE_REF="${SOURCE_REF:-main}"
JOBS="$(nproc)"

export ANDROID_TREE
export ANDROID_PREBUILTS="$ANDROID_TREE/prebuilts"
export PATH="$HOME/.cargo/bin:$HOST_TOOLS_DIR/mkbootimg:$HOST_TOOLS_DIR/avb:$HOST_TOOLS_DIR/libufdt/utils/src:$PATH"

mkdir -p "$OUT_DIR" "$OUT_DIR/logs" "$OUT_DIR/modules" "$OUT_DIR/dtb" "$OUT_DIR/configs"

# Convenience shims if AOSP python tools aren't on PATH without .py extension
mkdir -p "$HOST_TOOLS_DIR/bin"
ln -sf "$HOST_TOOLS_DIR/mkbootimg/mkbootimg.py" "$HOST_TOOLS_DIR/bin/mkbootimg"
ln -sf "$HOST_TOOLS_DIR/mkbootimg/unpack_bootimg.py" "$HOST_TOOLS_DIR/bin/unpack_bootimg"
ln -sf "$HOST_TOOLS_DIR/avb/avbtool.py" "$HOST_TOOLS_DIR/bin/avbtool"
ln -sf "$HOST_TOOLS_DIR/libufdt/utils/src/mkdtboimg.py" "$HOST_TOOLS_DIR/bin/mkdtboimg"
export PATH="$HOST_TOOLS_DIR/bin:$PATH"

SUMMARY="$OUT_DIR/BUILD-SUMMARY.txt"
: > "$SUMMARY"
note() { echo "$*" | tee -a "$SUMMARY"; }

SRC_SHA="$(git -C "$WORK_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
note "variant=$VARIANT"
note "source_ref=$SOURCE_REF ($SRC_SHA)"
note "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
note "jobs=$JOBS"

IMAGE_PATH=""
KERNEL_CONFIG_PATH=""
KREL=""
PACK_STATUS="not-attempted"

find_rom_img() {
  local name="$1"
  [ -n "$ROM_IMAGES_DIR" ] && [ -d "$ROM_IMAGES_DIR" ] || return 1
  if [ -f "$ROM_IMAGES_DIR/$name" ]; then
    echo "$ROM_IMAGES_DIR/$name"
    return 0
  fi
  find "$ROM_IMAGES_DIR" -maxdepth 3 -type f -name "$name" | head -n 1
}

build_a52boot() {
  local a52dir="$WORK_DIR/drivers612/realboot/anykernel/a52boot"
  if [ -x "$a52dir/out/a52boot-host" ]; then
    echo "$a52dir/out/a52boot-host"
    return 0
  fi
  if [ ! -f "$a52dir/Cargo.toml" ]; then
    return 1
  fi
  # a52boot's build.sh runs --offline; fall back cleanly if crates/target need online build
  local rust_ver="1.82.0"
  [ "$VARIANT" = "6.18-ack" ] && rust_ver="1.91.1"
  if (
    export RUSTUP_TOOLCHAIN="$rust_ver"
    export PATH="$HOME/.rustup/toolchains/${rust_ver}-x86_64-unknown-linux-gnu/bin:$PATH"
    "$a52dir/build.sh"
  ) > "$OUT_DIR/logs/a52boot-build.log" 2>&1; then
    echo "$a52dir/out/a52boot-host"
    return 0
  fi
  note "a52boot_build=failed (see logs/a52boot-build.log)"
  return 1
}

collect_modules_tar() {
  local src="$1" label="$2"
  if [ -d "$src" ]; then
    tar -C "$src" -czf "$OUT_DIR/modules/${label}.tar.gz" .
    note "modules_${label}=modules/${label}.tar.gz"
  fi
}

cd "$WORK_DIR"

case "$VARIANT" in
  6.12-bsp)
    note "track=Qualcomm 6.12 BSP (pure GKI 2.0, android16-6.12)"
    export J="$JOBS"
    tools/fetch-sources.sh 2>&1 | tee "$OUT_DIR/logs/fetch-sources.log"
    tools/prepare-vendored.sh 2>&1 | tee "$OUT_DIR/logs/prepare-vendored.log"

    bsp612/assemble.sh 2>&1 | tee "$OUT_DIR/logs/assemble.log"
    bsp612/build.sh gki config soc dtbs collect 2>&1 | tee "$OUT_DIR/logs/bsp612-build.log"

    # Rebuild out-of-tree driver modules against bsp612/out/lahaina
    if [ -x tools/rebuild-612-modules.sh ]; then
      tools/rebuild-612-modules.sh 2>&1 | tee "$OUT_DIR/logs/rebuild-612-modules.log" || true
      [ -d logs/rebuild-612 ] && cp -r logs/rebuild-612 "$OUT_DIR/logs/" || true
    fi

    IMAGE_PATH="$WORK_DIR/bsp612/out/dist/Image"
    KERNEL_CONFIG_PATH="$WORK_DIR/bsp612/out/dist/gki.config"
    [ -f "$WORK_DIR/bsp612/out/dist/lahaina_perf.config" ] && cp "$WORK_DIR/bsp612/out/dist/lahaina_perf.config" "$OUT_DIR/configs/"
    [ -f "$WORK_DIR/bsp612/out/dist/System.map" ] && cp "$WORK_DIR/bsp612/out/dist/System.map" "$OUT_DIR/"
    [ -d "$WORK_DIR/bsp612/out/dist/dtb" ] && cp -a "$WORK_DIR/bsp612/out/dist/dtb/." "$OUT_DIR/dtb/"
    [ -d "$WORK_DIR/bsp612/out/dist/lib/modules" ] && KREL="$(ls "$WORK_DIR/bsp612/out/dist/lib/modules" | head -n 1)"
    collect_modules_tar "$WORK_DIR/bsp612/out/dist/lib/modules" "gki-and-soc-${KREL:-6.12}"

    # Collect out-of-tree .ko files built by drivers612 / samsung612
    mkdir -p "$OUT_DIR/modules/oot-ko"
    find "$WORK_DIR/drivers612" "$WORK_DIR/samsung612" -name '*.ko' -exec cp -n {} "$OUT_DIR/modules/oot-ko/" \; || true
    if [ -n "$(ls -A "$OUT_DIR/modules/oot-ko" 2>/dev/null)" ]; then
      collect_modules_tar "$OUT_DIR/modules/oot-ko" "drivers612-oot"
      rm -rf "$OUT_DIR/modules/oot-ko"
    else
      rmdir "$OUT_DIR/modules/oot-ko" || true
    fi
    ;;

  6.18-ack)
    note "track=ACK android17-6.18 forward-port (GKI 2.0-based, bsp618)"
    export J="$JOBS"
    tools/fetch-sources.sh 2>&1 | tee "$OUT_DIR/logs/fetch-sources.log"
    tools/prepare-vendored.sh 2>&1 | tee "$OUT_DIR/logs/prepare-vendored.log"

    # bsp618/build-survey.sh expects $WORK_DIR/ack (same commit as bsp618/src/ack in SOURCES.lock)
    if [ ! -e "$WORK_DIR/ack" ]; then
      tools/fetch-sources.sh ack 2>&1 | tee -a "$OUT_DIR/logs/fetch-sources.log"
    fi

    bsp618/build-survey.sh gki config 2>&1 | tee "$OUT_DIR/logs/bsp618-kernel.log"
    bsp618/port/build618.sh 2>&1 | tee "$OUT_DIR/logs/bsp618-port.log"
    bsp618/android/mkdist-618.sh 2>&1 | tee "$OUT_DIR/logs/bsp618-mkdist.log"

    IMAGE_PATH="$WORK_DIR/bsp618/android/out/dist/Image"
    KERNEL_CONFIG_PATH="$WORK_DIR/bsp618/android/out/dist/gki.config"
    [ -f "$WORK_DIR/bsp618/android/out/dist/lahaina.config" ] && cp "$WORK_DIR/bsp618/android/out/dist/lahaina.config" "$OUT_DIR/configs/"
    [ -f "$WORK_DIR/bsp618/android/out/dist/System.map" ] && cp "$WORK_DIR/bsp618/android/out/dist/System.map" "$OUT_DIR/"
    [ -f "$WORK_DIR/bsp618/out-port/report.txt" ] && cp "$WORK_DIR/bsp618/out-port/report.txt" "$OUT_DIR/logs/bsp618-report.txt"
    [ -d "$WORK_DIR/bsp618/android/out/dist/lib/modules" ] && KREL="$(ls "$WORK_DIR/bsp618/android/out/dist/lib/modules" | head -n 1)"
    collect_modules_tar "$WORK_DIR/bsp618/android/out/dist/lib/modules" "gki-and-soc-${KREL:-6.18}"

    # Collect ported out-of-tree .ko files from bsp618/src
    if [ -d "$WORK_DIR/bsp618/src/drivers612" ]; then
      mkdir -p "$OUT_DIR/modules/oot-ko"
      find "$WORK_DIR/bsp618/src/drivers612" "$WORK_DIR/bsp618/src/samsung612" "$WORK_DIR/bsp618/src/modules" -name '*.ko' -exec cp -n {} "$OUT_DIR/modules/oot-ko/" \; 2>/dev/null || true
      if [ -n "$(ls -A "$OUT_DIR/modules/oot-ko" 2>/dev/null)" ]; then
        collect_modules_tar "$OUT_DIR/modules/oot-ko" "drivers618-oot"
      fi
      rm -rf "$OUT_DIR/modules/oot-ko"
    fi
    ;;

  6.12.97-plain|6.12.97-susfs)
    FL="${VARIANT#6.12.97-}"
    note "track=One UI 9 Linux 6.12.97 (${FL}, GKI 2.0-based patched Image)"
    export LAB97="${LAB97:-$ROOT_WS/lab97}"
    export ACK97="${ACK97:-$ROOT_WS/ack97}"
    export RESUKISU="${RESUKISU:-$ROOT_WS/resukisu}"
    export JOBS

    mkdir -p "$ACK97"
    [ -d "$ACK97/.git" ] || git init -q "$ACK97"

    if [ "$FL" = "susfs" ]; then
      # Full history is required because release97/sus/apply.sh checks rev-list --count == 4503
      if [ ! -d "$RESUKISU/.git" ]; then
        git clone https://github.com/ReSukiSU/ReSukiSU.git "$RESUKISU"
      fi
    fi

    bash "$WORK_DIR/patches/oneui-612/release97/stage.sh" "$FL" 2>&1 | tee "$OUT_DIR/logs/release97-stage.log"
    bash "$WORK_DIR/patches/oneui-612/release97/build.sh" "$FL" 2>&1 | tee "$OUT_DIR/logs/release97-build.log"

    IMAGE_PATH="$LAB97/$FL/out/arch/arm64/boot/Image"
    KERNEL_CONFIG_PATH="$LAB97/$FL/out/.config"
    [ -f "$LAB97/$FL/out/Module.symvers" ] && cp "$LAB97/$FL/out/Module.symvers" "$OUT_DIR/"
    [ -f "$LAB97/$FL/out/vmlinux.symvers" ] && cp "$LAB97/$FL/out/vmlinux.symvers" "$OUT_DIR/"
    [ -f "$LAB97/$FL/config.diff" ] && cp "$LAB97/$FL/config.diff" "$OUT_DIR/configs/"
    KREL="6.12.97-4k-g11eb79be566c"

    # Also build Qualcomm/out-of-tree modules note
    if [ -f "$LAB97/$FL/out/include/config/kernel.release" ]; then
      KREL="$(cat "$LAB97/$FL/out/include/config/kernel.release")"
    fi
    ;;

  *)
    echo "ERROR: unknown variant '$VARIANT'" >&2
    exit 2
    ;;
esac

[ -f "$IMAGE_PATH" ] || { note "ERROR: missing built kernel Image at $IMAGE_PATH"; exit 1; }
cp "$IMAGE_PATH" "$OUT_DIR/Image"
[ -n "$KERNEL_CONFIG_PATH" ] && [ -f "$KERNEL_CONFIG_PATH" ] && cp "$KERNEL_CONFIG_PATH" "$OUT_DIR/configs/kernel.config"
note "kernel_release=${KREL:-unknown}"
note "image_bytes=$(stat -c %s "$OUT_DIR/Image")"

# ------------------------------------------------------------------ ROM image repacking
if [ "$PACKAGING_MODE" = "artifacts-only" ]; then
  PACK_STATUS="skipped (packaging_mode=artifacts-only)"
elif [ -z "$ROM_IMAGES_DIR" ]; then
  PACK_STATUS="artifacts-only (rom_images_repo unavailable or empty)"
else
  ROM_BOOT="$(find_rom_img boot.img || true)"
  ROM_VBOOT="$(find_rom_img vendor_boot.img || true)"
  ROM_DTBO="$(find_rom_img dtbo.img || true)"
  note "rom_boot=${ROM_BOOT:-MISSING}"
  note "rom_vendor_boot=${ROM_VBOOT:-MISSING}"
  note "rom_dtbo=${ROM_DTBO:-MISSING}"

  if [ -z "$ROM_BOOT" ] || [ -z "$ROM_VBOOT" ] || [ -z "$ROM_DTBO" ]; then
    PACK_STATUS="incomplete-rom-images (need boot.img, vendor_boot.img, dtbo.img in rom_images_repo)"
    if [ "$PACKAGING_MODE" = "zip-required" ]; then
      note "packaging=$PACK_STATUS"
      echo "ERROR: $PACK_STATUS" >&2
      exit 1
    fi
  else
    mkdir -p "$OUT_DIR/images"
    AKH="$(build_a52boot || true)"
    if [ -n "$AKH" ]; then
      "$AKH" mkboot "$ROM_BOOT" "$OUT_DIR/Image" "$OUT_DIR/images/boot.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-mkboot.log"
      "$AKH" info "$OUT_DIR/images/boot.img" >> "$OUT_DIR/logs/a52boot-mkboot.log"
      note "repacked_boot=images/boot.img (AVB footer preserved via a52boot)"

      # Note: if vendor_boot.dtb + vendor-ramdisk fragment are also supplied in rom_images_repo,
      # repack vendor_boot.img and dtbo.img too. Otherwise report clearly what is still needed
      # for a full TWRP recovery zip (mk-ak-zips.sh).
      VBOOT_DTB="$(find_rom_img vendor_boot.dtb || true)"
      VBOOT_RD="$(find_rom_img vendor-ramdisk-a52.cpio.lz4 || true)"
      VBOOT_CMD="$(find_rom_img vendor-cmdline.txt || true)"
      DTBO_RAW="$(find_rom_img dtbo.raw || true)"
      if [ -n "$VBOOT_DTB" ] && [ -n "$VBOOT_RD" ] && [ -n "$VBOOT_CMD" ] && [ -n "$DTBO_RAW" ]; then
        "$AKH" mkvendor "$ROM_VBOOT" "$VBOOT_DTB" "$VBOOT_CMD" "$VBOOT_RD" "$OUT_DIR/images/vendor_boot.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-mkvendor.log"
        "$AKH" mkdtbo "$ROM_DTBO" "$DTBO_RAW" "$OUT_DIR/images/dtbo.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-mkdtbo.log"
        PACK_STATUS="all-3-images-repacked (boot.img, vendor_boot.img, dtbo.img)"
        if [ -x "$WORK_DIR/drivers612/realboot/twrp/mk-ak-zips.sh" ] && [[ "$VARIANT" == 6.12* ]]; then
          NAME="${VARIANT}-${SRC_SHA}" "$WORK_DIR/drivers612/realboot/twrp/mk-ak-zips.sh" "$OUT_DIR/images" "$OUT_DIR/zip" 2>&1 | tee "$OUT_DIR/logs/mk-ak-zips.log" \
            && PACK_STATUS="full-twrp-zip-built" \
            || note "mk_ak_zips=failed (see logs/mk-ak-zips.log)"
        fi
      else
        PACK_STATUS="boot-img-repacked (vendor_boot/TWRP zip requires vendor_boot.dtb + vendor-cmdline.txt + vendor-ramdisk-a52.cpio.lz4 + dtbo.raw)"
      fi
    else
      # Fallback using AOSP unpack_bootimg/mkbootimg directly
      mkdir -p "$OUT_DIR/work-boot"
      unpack_bootimg --boot_img "$ROM_BOOT" --out "$OUT_DIR/work-boot" --format mkbootimg > "$OUT_DIR/work-boot/mkbootimg.args"
      sed -i "s|--kernel [^ ]*|--kernel $OUT_DIR/Image|" "$OUT_DIR/work-boot/mkbootimg.args"
      eval mkbootimg "$(cat "$OUT_DIR/work-boot/mkbootimg.args")" -o "$OUT_DIR/images/boot.img"
      rm -rf "$OUT_DIR/work-boot"
      PACK_STATUS="boot-img-repacked-mkbootimg (unsigned; vendor_boot/TWRP zip requires first-stage REF ramdisk + merged DTB)"
    fi

    if [ "$PACKAGING_MODE" = "zip-required" ] && [ "$PACK_STATUS" != "full-twrp-zip-built" ]; then
      note "ERROR: Full TWRP recovery zip was not built (status: $PACK_STATUS)."
      note "packaging=failed (zip-required)"
      exit 1
    fi
  fi
fi

note "packaging=$PACK_STATUS"

# Checksums
(
  cd "$OUT_DIR"
  find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | xargs sha256sum > SHA256SUMS
)
note "done=true"
