#!/usr/bin/env bash
# Build one galaxy-a52s-kernel variant from an untouched checkout of main (in $WORK_DIR),
# automatically build or reuse the 4 vendor_boot/dtbo parts (cached in ci/generated/<variant>/
# on ci-build), repack boot/vendor_boot/dtbo images if ROM images are provided, and create
# a full TWRP recovery zip + restore zip for BOTH 6.12.* and 6.18.* variants.
set -euo pipefail

VARIANT="${1:?usage: build-variant.sh <6.12-bsp|6.18-ack|6.12.97-plain|6.12.97-susfs>}"
ROOT_WS="${GITHUB_WORKSPACE:-$(pwd)}"
WORK_DIR="${WORK_DIR:-$ROOT_WS/work}"
CI_DIR="${CI_DIR:-$ROOT_WS/ci-scripts/ci}"
CI_GENERATED_DIR="${CI_GENERATED_DIR:-$CI_DIR/generated}"
VENDOR_PARTS_OUT_DIR="${VENDOR_PARTS_OUT_DIR:-$ROOT_WS/vendor-parts-out/$VARIANT}"
OUT_DIR="${OUT_DIR:-$ROOT_WS/release-out/$VARIANT}"
ANDROID_TREE="${ANDROID_TREE:-$ROOT_WS/android-prebuilts}"
HOST_TOOLS_DIR="${HOST_TOOLS_DIR:-$ROOT_WS/host-tools}"
ROM_IMAGES_DIR="${ROM_IMAGES_DIR:-}"
ROM_IMAGES_BRANCH="${ROM_IMAGES_BRANCH:-}"
PACKAGING_MODE="${PACKAGING_MODE:-auto}"
FORCE_REBUILD_PARTS="${FORCE_REBUILD_PARTS:-false}"
SOURCE_REF="${SOURCE_REF:-main}"
JOBS="$(nproc)"

# Sanitize rom_images_branch into a safe cache folder name (e.g. infinity-x, release-oneui-9)
if [ -n "$ROM_IMAGES_DIR" ] && [ -n "$ROM_IMAGES_BRANCH" ]; then
  ROM_KEY="$(printf '%s' "$ROM_IMAGES_BRANCH" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//')"
  [ -n "$ROM_KEY" ] || ROM_KEY="default"
else
  ROM_KEY="no-rom"
fi

export ANDROID_TREE
export ANDROID_PREBUILTS="$ANDROID_TREE/prebuilts"
export PATH="$HOST_TOOLS_DIR/pahole/bin:$HOME/.cargo/bin:$HOST_TOOLS_DIR/mkbootimg:$HOST_TOOLS_DIR/avb:$HOST_TOOLS_DIR/libufdt/utils/src:$PATH"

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

set_gh_output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "$1=$2" >> "$GITHUB_OUTPUT"
  fi
}

SRC_SHA="$(git -C "$WORK_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
note "variant=$VARIANT"
note "source_ref=$SOURCE_REF ($SRC_SHA)"
note "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
note "jobs=$JOBS"

IMAGE_PATH=""
KERNEL_CONFIG_PATH=""
DIST_DIR=""
SYS_MAP=""
KREL=""
PACK_STATUS="not-attempted"
PARTS_UPDATED="false"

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
  if [ -x "$a52dir/out/a52boot-host" ] && [ -x "$a52dir/out/a52boot-arm64" ]; then
    return 0
  fi
  [ -f "$a52dir/Cargo.toml" ] || return 1
  local rust_ver="1.82.0"
  [ "$VARIANT" = "6.18-ack" ] && rust_ver="1.91.1"
  if (
    export RUSTUP_TOOLCHAIN="$rust_ver"
    export PATH="$HOME/.rustup/toolchains/${rust_ver}-x86_64-unknown-linux-gnu/bin:$PATH"
    "$a52dir/build.sh"
  ) > "$OUT_DIR/logs/a52boot-build.log" 2>&1; then
    [ -x "$a52dir/out/a52boot-host" ] && [ -x "$a52dir/out/a52boot-arm64" ] && return 0
  fi
  note "a52boot_build=failed (see logs/a52boot-build.log)"
  tail -n 30 "$OUT_DIR/logs/a52boot-build.log" >&2 || true
  return 1
}

collect_modules_tar() {
  local src="$1" label="$2"
  if [ -d "$src" ]; then
    tar -C "$src" -czf "$OUT_DIR/modules/${label}.tar.gz" .
    note "modules_${label}=modules/${label}.tar.gz"
  fi
}

# Build the 9 Samsung/A52s OOT modules not covered by tools/rebuild-612-modules.sh:
#   camera.ko (linked against leds-sm5714-fled.ko when power is built, else the stub),
#   fingerprint_sysfs.ko, fingerprint.ko, nfc_sec.ko, sec_vibrator.ko, dc_vibrator.ko,
#   qcom_pd_mapper_a52.ko, dev_ril_bridge.ko, a52sxq_dsp_boot.ko.
build_extra_oot_modules() {
  local ksrc="$1" kout="$2" llvm_bin="$3" krel="$4"
  local socsym="$WORK_DIR/bsp612/soc-repo-staging/build/Module.symvers"
  local ionsym="$WORK_DIR/drivers612/secure/ioncompat/Module.symvers"
  local fleddir="$WORK_DIR/drivers612/camera/deps/sm5714-fled-stub"
  local fledsym="$WORK_DIR/drivers612/power/Module.symvers"
  [ -f "$fledsym" ] || fledsym="$fleddir/Module.symvers"
  local camdir="$WORK_DIR/drivers612/camera/work/drivers"
  local dsp_tmp="$WORK_DIR/work/dspboot-build"
  local logdir="$OUT_DIR/logs/extra-oot"
  mkdir -p "$logdir"

  local kmake=(env KBUILD_BUILD_USER=android-build KBUILD_BUILD_HOST=localhost
    make -C "$ksrc" ARCH=arm64 "LLVM=$llvm_bin" "O=$kout"
    KBUILD_GENDWARFKSYMS_STABLE=1 "-j$JOBS")
  [ -n "$krel" ] && kmake+=("KERNELRELEASE=$krel")

  run_oot() {
    local name="$1"; shift
    if "${kmake[@]}" "$@" modules > "$logdir/${name}.log" 2>&1; then
      echo "ok   extra/$name"
    else
      echo "FAIL extra/$name (log $logdir/${name}.log)"
      tail -n 25 "$logdir/${name}.log" || true
      return 1
    fi
  }

  run_oot "sm5714_fled_stub" M="$fleddir" || true
  if [ -d "$camdir" ]; then
    run_oot "camera" M="$camdir" \
      KBUILD_EXTRA_SYMBOLS="$socsym $ionsym $fledsym" \
      CAM_EXTRA_CFLAGS="-I$WORK_DIR/bsp612/soc-repo/include -I$WORK_DIR/bsp612/soc-repo/include/uapi" \
      CONFIG_SPECTRA_CAMERA=m CONFIG_SPECTRA_ISP=y CONFIG_SPECTRA_SENSOR=y \
      CONFIG_SPECTRA_ICP=y CONFIG_SPECTRA_JPEG=y CONFIG_SPECTRA_LRME=y \
      CONFIG_CAMERA_FRAME_CNT_DBG=y CONFIG_SAMSUNG_OIS_MCU_STM32=y \
      CONFIG_QCOM_CX_IPEAK= CONFIG_QCOM_BUS_SCALING= \
      CONFIG_MSM_GLOBAL_SYNX= CONFIG_LEDS_QPNP_FLASH_V2= || true
  fi

  run_oot "fingerprint" M="$WORK_DIR/drivers612/fingerprint/src" \
    KBUILD_EXTRA_SYMBOLS="$socsym" || true

  run_oot "nfc" M="$WORK_DIR/drivers612/nfc/src" \
    KBUILD_EXTRA_SYMBOLS="$socsym" || true

  run_oot "vibrator" M="$WORK_DIR/drivers612/vibrator/src" \
    KBUILD_EXTRA_SYMBOLS="$socsym" || true

  if run_oot "pdmapper" M="$WORK_DIR/drivers612/hwbringup/pdmapper" \
      SOCINCLUDE="-I$WORK_DIR/bsp612/soc-repo/include -I$WORK_DIR/bsp612/soc-repo/include/uapi" \
      KBUILD_EXTRA_SYMBOLS="$socsym"; then
    [ -f "$WORK_DIR/drivers612/hwbringup/pdmapper/qcom_pd_mapper.ko" ] && \
      cp -f "$WORK_DIR/drivers612/hwbringup/pdmapper/qcom_pd_mapper.ko" \
            "$WORK_DIR/drivers612/hwbringup/pdmapper/qcom_pd_mapper_a52.ko"
  fi

  run_oot "dev_ril_bridge" M="$WORK_DIR/drivers612/conn/rild/drb" \
    KBUILD_EXTRA_SYMBOLS="$socsym" || true

  run_oot "adsp_factory" M="$WORK_DIR/drivers612/sensors-factory" \
    KBUILD_EXTRA_SYMBOLS="$socsym $WORK_DIR/drivers612/power/Module.symvers" || true

  run_oot "bwcompat" M="$WORK_DIR/drivers612/realboot/modules/bwcompat" \
    KBUILD_EXTRA_SYMBOLS="$socsym" || true

  run_oot "volkey" M="$WORK_DIR/drivers612/realboot/modules/volkey" \
    KBUILD_EXTRA_SYMBOLS="$socsym" || true

  rm -rf "$dsp_tmp"
  mkdir -p "$dsp_tmp"
  cp -a "$WORK_DIR/drivers612/realboot/modules/dspboot/." "$dsp_tmp/"
  cat > "$dsp_tmp/extra.conf" <<'EOF'
devices/system/cpu/cpuidle/current_governor qcom-cpu-lpm
devices/system/cpu/qcom_lpm/parameters/sleep_disabled 0
EOF
  python3 -I - "$dsp_tmp/a52sxq_tunables.h" \
    "$WORK_DIR/drivers612/busdcvs/busdcvs.conf" "$dsp_tmp/extra.conf" <<'PYEOF'
import sys
rows = []
for f in sys.argv[2:]:
    for l in open(f):
        l = l.strip()
        if not l or l.startswith('#'):
            continue
        p, _, v = l.partition(' ')
        v = v.strip()
        assert p and v and '"' not in v and '\\' not in v, l
        rows.append('\t{ "/sys/%s", "%s" },' % (p, v))
open(sys.argv[1], 'w').write(
    '/* generated from busdcvs.conf */\n'
    'static const struct a52_tunable a52_tunables[] = {\n' +
    '\n'.join(rows) + '\n};\n'
)
PYEOF
  echo 'ccflags-y += -DA52_TUNABLES' >> "$dsp_tmp/Kbuild"
  if run_oot "dspboot" M="$dsp_tmp" KBUILD_EXTRA_SYMBOLS="$socsym"; then
    cp -f "$dsp_tmp/a52sxq_dsp_boot.ko" "$WORK_DIR/drivers612/realboot/modules/dspboot/a52sxq_dsp_boot.ko"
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

    # Link bsp612/techpacks/mm-drivers (needed by gpu and audio build.sh) and prepare wlan/work
    mkdir -p "$WORK_DIR/bsp612/techpacks"
    if [ -d "$WORK_DIR/drivers612/display/techpack/mm-drivers" ]; then
      ln -sfn "$WORK_DIR/drivers612/display/techpack/mm-drivers" "$WORK_DIR/bsp612/techpacks/mm-drivers"
    fi
    if [ -x "$WORK_DIR/drivers612/conn/wlan/build.sh" ] && [ ! -d "$WORK_DIR/drivers612/conn/wlan/work/qcacld-3.0" ]; then
      (cd "$WORK_DIR/drivers612/conn/wlan" && ./build.sh prepare) \
        > "$OUT_DIR/logs/wlan-prepare.log" 2>&1 || { tail -n 30 "$OUT_DIR/logs/wlan-prepare.log"; }
    fi

    # Rebuild out-of-tree driver modules against bsp612/out/lahaina
    if [ -x tools/rebuild-612-modules.sh ]; then
      tools/rebuild-612-modules.sh 2>&1 | tee "$OUT_DIR/logs/rebuild-612-modules.log" || true
      [ -d logs/rebuild-612 ] && cp -r logs/rebuild-612 "$OUT_DIR/logs/" || true
    fi

    DIST_DIR="$WORK_DIR/bsp612/out/dist"
    IMAGE_PATH="$DIST_DIR/Image"
    KERNEL_CONFIG_PATH="$DIST_DIR/gki.config"
    SYS_MAP="$DIST_DIR/System.map"
    [ -f "$DIST_DIR/lahaina_perf.config" ] && cp "$DIST_DIR/lahaina_perf.config" "$OUT_DIR/configs/"
    [ -f "$SYS_MAP" ] && cp "$SYS_MAP" "$OUT_DIR/"
    [ -d "$DIST_DIR/dtb" ] && cp -a "$DIST_DIR/dtb/." "$OUT_DIR/dtb/"
    [ -d "$DIST_DIR/lib/modules" ] && KREL="$(ls "$DIST_DIR/lib/modules" | head -n 1)"
    collect_modules_tar "$DIST_DIR/lib/modules" "gki-and-soc-${KREL:-6.12}"

    build_extra_oot_modules "$WORK_DIR/bsp612/kernel" "$WORK_DIR/bsp612/out/lahaina" \
      "$ANDROID_TREE/prebuilts/clang/host/linux-x86/clang-r547379/bin/" "${KREL:-}"

    mkdir -p "$OUT_DIR/modules/oot-ko"
    find "$WORK_DIR/drivers612" "$WORK_DIR/samsung612" -name '*.ko' -exec cp -n {} "$OUT_DIR/modules/oot-ko/" \; || true
    if [ -n "$(ls -A "$OUT_DIR/modules/oot-ko" 2>/dev/null)" ]; then
      collect_modules_tar "$OUT_DIR/modules/oot-ko" "drivers612-oot"
    fi
    rm -rf "$OUT_DIR/modules/oot-ko"
    ;;

  6.18-ack)
    note "track=ACK android17-6.18 forward-port (GKI 2.0-based, bsp618)"
    export J="$JOBS"
    tools/fetch-sources.sh 2>&1 | tee "$OUT_DIR/logs/fetch-sources.log"
    tools/prepare-vendored.sh 2>&1 | tee "$OUT_DIR/logs/prepare-vendored.log"

    # port618.py copies bsp612/soc-repo; build it from donors + patches (git-ignored)
    bsp612/assemble.sh 2>&1 | tee "$OUT_DIR/logs/assemble.log"

    # port618.py also copies bsp612/techpacks (created by techpacks-probe locally); the CI
    # checkout has only the mm-drivers module built above, which audio/gpu build.sh need
    mkdir -p "$WORK_DIR/bsp612/techpacks"
    if [ -d "$WORK_DIR/drivers612/display/techpack/mm-drivers" ]; then
      ln -sfn "$WORK_DIR/drivers612/display/techpack/mm-drivers" "$WORK_DIR/bsp612/techpacks/mm-drivers"
    fi

    # bsp618/build-survey.sh expects $WORK_DIR/ack (same commit as bsp618/src/ack in SOURCES.lock)
    if [ ! -e "$WORK_DIR/ack" ]; then
      tools/fetch-sources.sh ack 2>&1 | tee -a "$OUT_DIR/logs/fetch-sources.log"
    fi

    # patches/ack-6.18: tracked bring-up changes on clean ACK 6.18.70 (COMMAND_LINE_SIZE 4096,
    # a52ram early console, kexec FDT). Without this, boot_command_line is 2048 bytes and the
    # kernel cuts off the second half of the Samsung ABL boot arguments (em.model, bootloader...).
    ACK_DIR="$WORK_DIR/ack"
    ACK_TRACKED="$WORK_DIR/patches/ack-6.18/0001-a52sxq-tracked-changes.diff"
    if [ -e "$ACK_DIR" ] && [ -f "$ACK_TRACKED" ]; then
      if patch -p1 -d "$ACK_DIR" --batch --forward -s --dry-run < "$ACK_TRACKED" >/dev/null 2>&1; then
        cp -f "$WORK_DIR/patches/ack-6.18/files/a52ram.c" "$ACK_DIR/arch/arm64/kernel/a52ram.c"
        cp -f "$WORK_DIR/patches/ack-6.18/sm7325-samsung-a52sxq.dts" "$ACK_DIR/arch/arm64/boot/dts/qcom/sm7325-samsung-a52sxq.dts"
        cp -f "$WORK_DIR/patches/ack-6.18/a52sxq_gki.fragment" "$ACK_DIR/arch/arm64/configs/a52sxq_gki.fragment"
        patch -p1 -d "$ACK_DIR" --batch --forward -s < "$ACK_TRACKED"
        note "ack_tracked_changes=applied"
      elif patch -p1 -d "$ACK_DIR" --batch --reverse -s --dry-run < "$ACK_TRACKED" >/dev/null 2>&1; then
        note "ack_tracked_changes=present"
      else
        echo "ERROR: $(basename "$ACK_TRACKED") does not apply to ack/" >&2
        exit 1
      fi
    else
      echo "ERROR: ack/ or $ACK_TRACKED is missing" >&2
      exit 1
    fi

    if [ "$SOURCE_REF" = "astra" ] || [ "$SOURCE_REF" = "6.18-dev" ]; then
      ASTRA_DIR="$(dirname "$CI_DIR")/astra"
      ASTRA_KREL618="${ASTRA_KREL618:-6.18.70-Astra-4k-g9a2b741e3933}"
      note "astra=applied to 6.18 (BakaSU v1.0.0 + SUSFS v2.4.0 + NoMount v2.4.0 + Mountify + Droidspaces, target KERNELRELEASE=${ASTRA_KREL618})"
      chmod +x "$ASTRA_DIR/apply-astra.sh"
      ASTRA_CACHE_DIR="$ROOT_WS/astra-deps" "$ASTRA_DIR/apply-astra.sh" "$WORK_DIR/ack" --with-bakasu-susfs \
        2>&1 | tee "$OUT_DIR/logs/apply-astra.log"
      export ASTRA_FRAGMENT="$ASTRA_DIR/configs/droidspaces-mountify.fragment"
      export ASTRA_LOCALVERSION="-Astra-4k"
      export KERNELRELEASE="$ASTRA_KREL618"
    fi

    # ACK-tree fixes kept in bsp618/port/patches/ack-*.patch (port618.py skips these:
    # they are not for bsp618/src). Apply them to ack/ before the GKI build.
    for p in "$WORK_DIR"/bsp618/port/patches/ack-*.patch; do
      [ -e "$p" ] || continue
      if patch -p1 -d "$WORK_DIR/ack" --batch --forward -s --dry-run < "$p" >/dev/null 2>&1; then
        patch -p1 -d "$WORK_DIR/ack" --batch --forward -s < "$p"
        note "ack_patch_applied=$(basename "$p")"
      elif patch -p1 -d "$WORK_DIR/ack" --batch --reverse -s --dry-run < "$p" >/dev/null 2>&1; then
        note "ack_patch_present=$(basename "$p")"
      else
        echo "ERROR: $(basename "$p") does not apply to ack/" >&2
        exit 1
      fi
    done

    # A fresh checkout has no git-ignored bsp618/survey-src or bsp618/src. Build the GKI first
    # (it needs only ack/), then the port tree (port618.py reads out-survey/gki/Module.symvers),
    # then the lahaina module config against bsp618/src.
    if ! bsp618/build-survey.sh gki 2>&1 | tee "$OUT_DIR/logs/bsp618-gki.log"; then
      mkdir -p "$OUT_DIR/logs/survey"
      cp -a "$WORK_DIR/bsp618/out-survey/logs/." "$OUT_DIR/logs/survey/" 2>/dev/null || true
      echo "=== gki failed ==="
      tail -n 30 "$OUT_DIR/logs/survey/merge_astra.log" 2>/dev/null || true
      grep -nE 'error:|Error [0-9]|ERROR:|fatal|No such file|undefined' "$OUT_DIR/logs/survey/gki.log" 2>/dev/null | tail -n 40 || true
      tail -n 30 "$OUT_DIR/logs/survey/gki.log" 2>/dev/null || true
      exit 1
    fi
    mkdir -p "$OUT_DIR/logs/survey"
    cp -a "$WORK_DIR/bsp618/out-survey/logs/." "$OUT_DIR/logs/survey/" 2>/dev/null || true
    bsp618/port/build618.sh port 2>&1 | tee "$OUT_DIR/logs/bsp618-port-init.log"
    SURVEY_SRC="$WORK_DIR/bsp618/src" SURVEY_LOGS="$WORK_DIR/bsp618/out-port/logs" \
      SURVEY_RESULTS="$WORK_DIR/bsp618/out-port" \
      bsp618/build-survey.sh config 2>&1 | tee "$OUT_DIR/logs/bsp618-kernel.log"
    bsp618/port/build618.sh soc drivers report 2>&1 | tee "$OUT_DIR/logs/bsp618-port.log"
    mkdir -p "$OUT_DIR/logs/port"
    cp -a "$WORK_DIR/bsp618/out-port/logs/." "$OUT_DIR/logs/port/" 2>/dev/null || true
    cp -a "$WORK_DIR/bsp618/out-port/"*.json "$WORK_DIR/bsp618/out-port/"*.md "$WORK_DIR/bsp618/out-port/report.txt" "$OUT_DIR/logs/" 2>/dev/null || true
    bsp618/android/mkdist-618.sh 2>&1 | tee "$OUT_DIR/logs/bsp618-mkdist.log"
    # dsp stage loads qcom_pd_mapper_a52.ko; the 6.18 build makes qcom_pd_mapper.ko (soc-repo)
    PDKO="$WORK_DIR/bsp618/src/bsp612/soc-repo-staging/drivers/soc/qcom/qcom_pd_mapper.ko"
    [ -f "$PDKO" ] && cp -f "$PDKO" "$WORK_DIR/bsp618/src/drivers612/hwbringup/pdmapper/qcom_pd_mapper_a52.ko"

    DIST_DIR="$WORK_DIR/bsp618/android/out/dist"
    IMAGE_PATH="$DIST_DIR/Image"
    KERNEL_CONFIG_PATH="$DIST_DIR/gki.config"
    SYS_MAP="$DIST_DIR/System.map"
    [ -f "$DIST_DIR/lahaina.config" ] && cp "$DIST_DIR/lahaina.config" "$OUT_DIR/configs/"
    [ -f "$SYS_MAP" ] && cp "$SYS_MAP" "$OUT_DIR/"
    [ -f "$WORK_DIR/bsp618/out-port/report.txt" ] && cp "$WORK_DIR/bsp618/out-port/report.txt" "$OUT_DIR/logs/bsp618-report.txt"
    [ -d "$DIST_DIR/lib/modules" ] && KREL="$(ls "$DIST_DIR/lib/modules" | head -n 1)"
    if { [ "$SOURCE_REF" = "astra" ] || [ "$SOURCE_REF" = "6.18-dev" ]; } && [ -f "$ASTRA_FRAGMENT" ]; then
      : > "$OUT_DIR/logs/astra-config-check.txt"
      while IFS= read -r l; do
        case "$l" in
          ""|"#"*) continue ;;
          *=*)
            sym="${l%%=*}"
            want="${l#*=}"
            got="$(grep -E "^${sym}=" "$KERNEL_CONFIG_PATH" | cut -d= -f2 || echo "NOT_SET")"
            if [ "$got" = "$want" ]; then
              echo "OK      $sym=$got" >> "$OUT_DIR/logs/astra-config-check.txt"
            else
              echo "DIFF    $sym wanted=$want got=$got" >> "$OUT_DIR/logs/astra-config-check.txt"
            fi
            ;;
        esac
      done < "$ASTRA_FRAGMENT"
      note "astra_config_diffs=$(grep -c '^DIFF' "$OUT_DIR/logs/astra-config-check.txt" || true)"
    fi
    collect_modules_tar "$DIST_DIR/lib/modules" "gki-and-soc-${KREL:-6.18}"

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
    if [ "$SOURCE_REF" = "astra" ]; then
      ASTRA_DIR="$(dirname "$CI_DIR")/astra"
      ASTRA_KREL="${ASTRA_KREL:-6.12.97-Astra-4k-g11eb79be566c}"
      note "track=Astra One UI 9 Linux 6.12.97 (${FL}, target KERNELRELEASE=${ASTRA_KREL})"
      export LAB97="${LAB97:-$ROOT_WS/lab97}"
      export ACK97="${ACK97:-$ROOT_WS/ack97}"
      export JOBS

      mkdir -p "$ACK97" "$LAB97/$FL/out"
      [ -d "$ACK97/.git" ] || git init -q "$ACK97"

      REL97="$WORK_DIR/patches/oneui-612/release97"
      TAG97="android16-6.12-2026-12_r5"
      SHA97="439adbc2667547fc4cdef2a47c90d85afaccb6c2"
      if ! git -C "$ACK97" rev-parse --verify "refs/tags/${TAG97}^{commit}" >/dev/null 2>&1; then
        git -C "$ACK97" -c pack.threads=2 fetch --depth=1 --no-tags \
          https://android.googlesource.com/kernel/common "refs/tags/${TAG97}:refs/tags/${TAG97}"
      fi
      [ "$(git -C "$ACK97" rev-parse "refs/tags/${TAG97}^{commit}")" = "$SHA97" ]

      S97="$LAB97/$FL/src"
      O97="$LAB97/$FL/out"
      rm -rf "$S97"
      mkdir -p "$S97"
      git -C "$ACK97" archive "$SHA97" | tar -xf - -C "$S97"

      patch --no-backup-if-mismatch -d "$S97" -p1 --batch --forward --fuzz=0 < "$REL97/base/0001-plain-base.patch"
      patch --no-backup-if-mismatch -d "$S97" -p1 --batch --forward --fuzz=0 < "$REL97/base/0002-plain-reclaim-netlink.patch"
      bash "$REL97/series/apply.sh" "$S97" | tee "$LAB97/$FL/series.log"
      patch --no-backup-if-mismatch -d "$S97" -p1 --batch --forward --fuzz=0 < "$REL97/rebuild/delta/delta.patch"
      sha256sum "$REL97/series/SHA256SUMS" > "$LAB97/$FL/series.ok"

      chmod +x "$ASTRA_DIR/apply-astra.sh"
      if [ "$FL" = "susfs" ]; then
        ASTRA_CACHE_DIR="$ROOT_WS/astra-deps" "$ASTRA_DIR/apply-astra.sh" "$S97" --with-bakasu-susfs \
          2>&1 | tee "$OUT_DIR/logs/apply-astra.log"
      else
        ASTRA_CACHE_DIR="$ROOT_WS/astra-deps" "$ASTRA_DIR/apply-astra.sh" "$S97" --no-bakasu-susfs \
          2>&1 | tee "$OUT_DIR/logs/apply-astra.log"
      fi

      SEED97="$REL97/base/$FL.config"
      cp -f "$SEED97" "$O97/.config"
      FRAG="$ASTRA_DIR/configs/droidspaces-mountify.fragment"
      if [ "$FL" = "plain" ]; then
        grep -vE '^CONFIG_KSU' "$FRAG" > "$LAB97/$FL/astra-plain.fragment"
        FRAG="$LAB97/$FL/astra-plain.fragment"
      fi
      (
        cd "$S97"
        scripts/kconfig/merge_config.sh -m -O "$O97" "$O97/.config" "$FRAG"
      ) > "$OUT_DIR/logs/astra-merge-config.log" 2>&1

      sed -i 's|^CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION="-Astra-4k"|' "$O97/.config"

      C97="$ANDROID_TREE/prebuilts/clang/host/linux-x86/clang-r547379"
      R97="$HOME/.rustup/toolchains/1.82.0-x86_64-unknown-linux-gnu/bin/rustc"
      export KBUILD_GENDWARFKSYMS_STABLE=1 KBUILD_BUILD_USER=android-build KBUILD_BUILD_HOST=localhost LIBCLANG_PATH="$C97/lib"
      M97=(make -C "$S97" -j"$JOBS" ARCH=arm64 O="$O97" LLVM="$C97/bin/" \
        RUSTC="$R97" HOSTRUSTC="$R97" BINDGEN="$ANDROID_TREE/prebuilts/clang-tools/linux-x86/bin/bindgen" \
        KERNELRELEASE="$ASTRA_KREL" KBUILD_GENDWARFKSYMS_STABLE=1)

      "${M97[@]}" olddefconfig < /dev/null 2>&1 | tee "$OUT_DIR/logs/release97-olddefconfig.log"
      "$S97/scripts/diffconfig" "$SEED97" "$O97/.config" > "$LAB97/$FL/config.diff" || true

      : > "$OUT_DIR/logs/astra-config-check.txt"
      while IFS= read -r l; do
        case "$l" in
          ""|"#"*) continue ;;
          *=*)
            sym="${l%%=*}"
            want="${l#*=}"
            got="$(grep -E "^${sym}=" "$O97/.config" | cut -d= -f2 || echo "NOT_SET")"
            if [ "$got" = "$want" ]; then
              echo "OK      $sym=$got" >> "$OUT_DIR/logs/astra-config-check.txt"
            else
              echo "DIFF    $sym wanted=$want got=$got" >> "$OUT_DIR/logs/astra-config-check.txt"
            fi
            ;;
        esac
      done < "$FRAG"
      note "astra_config_diffs=$(grep -c '^DIFF' "$OUT_DIR/logs/astra-config-check.txt" || true)"

      echo 0 > "$O97/.version"
      "${M97[@]}" Image modules > "$OUT_DIR/logs/release97-build.log" 2>&1 || {
        echo "=== Error lines from release97-build.log ==="
        grep -nE 'error:|ERROR:|Error [0-9]|You should integrate|lost |missing|undefined|fatal' "$OUT_DIR/logs/release97-build.log" | tail -n 40 || true
        echo "=== Last 40 lines of release97-build.log ==="
        tail -n 40 "$OUT_DIR/logs/release97-build.log"
        exit 1
      }

      IMAGE_PATH="$O97/arch/arm64/boot/Image"
      KERNEL_CONFIG_PATH="$O97/.config"
      SYS_MAP="$O97/System.map"
      [ -f "$O97/Module.symvers" ] && cp "$O97/Module.symvers" "$OUT_DIR/"
      [ -f "$O97/vmlinux.symvers" ] && cp "$O97/vmlinux.symvers" "$OUT_DIR/"
      [ -f "$LAB97/$FL/config.diff" ] && cp "$LAB97/$FL/config.diff" "$OUT_DIR/configs/"
      KREL="$ASTRA_KREL"
      note "warning=CONFIG_CGROUP_PIDS=y alters kABI with no patch; flash only with matching modules from this build."
    else
      note "track=Upstream One UI 9 Linux 6.12.97 (${FL}, clean main build)"
      export LAB97="${LAB97:-$ROOT_WS/lab97}"
      export ACK97="${ACK97:-$ROOT_WS/ack97}"
      export RESUKISU="${RESUKISU:-$ROOT_WS/resukisu}"
      export JOBS

      mkdir -p "$ACK97"
      [ -d "$ACK97/.git" ] || git init -q "$ACK97"
      if [ "$FL" = "susfs" ] && [ ! -d "$RESUKISU/.git" ]; then
        git clone https://github.com/ReSukiSU/ReSukiSU.git "$RESUKISU"
      fi

      bash "$WORK_DIR/patches/oneui-612/release97/stage.sh" "$FL" 2>&1 | tee "$OUT_DIR/logs/release97-stage.log"
      bash "$WORK_DIR/patches/oneui-612/release97/build.sh" "$FL" 2>&1 | tee "$OUT_DIR/logs/release97-build.log"

      IMAGE_PATH="$LAB97/$FL/out/arch/arm64/boot/Image"
      KERNEL_CONFIG_PATH="$LAB97/$FL/out/.config"
      SYS_MAP="$LAB97/$FL/out/System.map"
      [ -f "$LAB97/$FL/out/Module.symvers" ] && cp "$LAB97/$FL/out/Module.symvers" "$OUT_DIR/"
      [ -f "$LAB97/$FL/out/vmlinux.symvers" ] && cp "$LAB97/$FL/out/vmlinux.symvers" "$OUT_DIR/"
      [ -f "$LAB97/$FL/config.diff" ] && cp "$LAB97/$FL/config.diff" "$OUT_DIR/configs/"
      if [ -f "$LAB97/$FL/out/include/config/kernel.release" ]; then
        KREL="$(cat "$LAB97/$FL/out/include/config/kernel.release")"
      else
        KREL="6.12.97-4k-g11eb79be566c"
      fi
    fi

    # Build matching soc-repo modules + dtbs against the exact 6.12.97 kernel tree ($S97/$O97)
    # so vermagic and kABI (including CONFIG_SYSVIPC / CONFIG_CGROUP_PIDS) ALWAYS match the Image!
    export J="$JOBS"
    tools/fetch-sources.sh 2>&1 | tee "$OUT_DIR/logs/fetch-sources.log"
    tools/prepare-vendored.sh 2>&1 | tee "$OUT_DIR/logs/prepare-vendored.log"
    bsp612/assemble.sh 2>&1 | tee "$OUT_DIR/logs/assemble.log"

    S97_MOD="$LAB97/$FL/src"
    O97_MOD="$LAB97/$FL/out"
    LAH97="$LAB97/$FL/lahaina"
    DIST_DIR="$WORK_DIR/bsp612/out/dist"
    rm -rf "$DIST_DIR" "$LAH97"
    mkdir -p "$DIST_DIR/dtb" "$LAH97"

    cp -f "$O97_MOD/.config" "$LAH97/.config"
    C97="$ANDROID_TREE/prebuilts/clang/host/linux-x86/clang-r547379"
    R97="$HOME/.rustup/toolchains/1.82.0-x86_64-unknown-linux-gnu/bin/rustc"
    export KBUILD_GENDWARFKSYMS_STABLE=1 KBUILD_BUILD_USER=android-build KBUILD_BUILD_HOST=localhost LIBCLANG_PATH="$C97/lib"
    EXT97="KCONFIG_EXT_PREFIX=$WORK_DIR/bsp612/soc-repo/"
    M97_MOD=(make -C "$S97_MOD" ARCH=arm64 LLVM="$C97/bin/" \
      RUSTC="$R97" HOSTRUSTC="$R97" BINDGEN="$ANDROID_TREE/prebuilts/clang-tools/linux-x86/bin/bindgen" \
      KERNELRELEASE="$KREL" KBUILD_GENDWARFKSYMS_STABLE=1)

    (
      cd "$S97_MOD"
      ARCH=arm64 LLVM="$C97/bin/" KCONFIG_EXT_PREFIX="$WORK_DIR/bsp612/soc-repo/" \
        scripts/kconfig/merge_config.sh -m -O "$LAH97" "$LAH97/.config" "$WORK_DIR/bsp612/lahaina_perf.fragment"
    ) > "$OUT_DIR/logs/soc97-merge.log" 2>&1 || { tail -n 30 "$OUT_DIR/logs/soc97-merge.log"; exit 1; }
    "${M97_MOD[@]}" O="$LAH97" "$EXT97" olddefconfig < /dev/null > "$OUT_DIR/logs/soc97-olddefconfig.log" 2>&1 \
      || { tail -n 30 "$OUT_DIR/logs/soc97-olddefconfig.log"; exit 1; }
    "${M97_MOD[@]}" O="$LAH97" "$EXT97" -j"$JOBS" modules_prepare > "$OUT_DIR/logs/soc97-prepare.log" 2>&1 \
      || { tail -n 40 "$OUT_DIR/logs/soc97-prepare.log"; exit 1; }
    cp -f "$O97_MOD/Module.symvers" "$LAH97/Module.symvers"
    ln -sfn "$O97_MOD/vmlinux" "$LAH97/vmlinux"

    # Re-stage soc-repo-staging against S97_MOD headers/sources so modules match 6.12.97
    "${M97_MOD[@]}" O="$LAH97" "$EXT97" KERNEL_SRC="$S97_MOD" \
      M="$WORK_DIR/bsp612/soc-repo-staging/build" -j"$JOBS" modules \
      2>&1 | tee "$OUT_DIR/logs/soc97-modules.log"

    cp -f "$IMAGE_PATH" "$DIST_DIR/Image"
    [ -f "$SYS_MAP" ] && cp -f "$SYS_MAP" "$DIST_DIR/System.map"
    cp -f "$O97_MOD/.config" "$DIST_DIR/gki.config"
    cp -f "$LAH97/.config" "$DIST_DIR/lahaina_perf.config"

    "${M97_MOD[@]}" O="$O97_MOD" INSTALL_MOD_PATH="$DIST_DIR" INSTALL_MOD_STRIP=1 modules_install \
      > "$OUT_DIR/logs/gki97-modinstall.log" 2>&1 || { tail -n 30 "$OUT_DIR/logs/gki97-modinstall.log"; exit 1; }
    "${M97_MOD[@]}" O="$LAH97" "$EXT97" KERNEL_SRC="$S97_MOD" \
      M="$WORK_DIR/bsp612/soc-repo-staging/build" INSTALL_MOD_PATH="$DIST_DIR" INSTALL_MOD_STRIP=1 \
      modules_install > "$OUT_DIR/logs/soc97-modinstall.log" 2>&1 || true

    find "$O97_MOD" -name '*.ko' -printf '%f\n' | sort > "$DIST_DIR/modules-gki.list"
    find "$WORK_DIR/bsp612/soc-repo-staging" -name '*.ko' -printf '%f\n' | sort > "$DIST_DIR/modules-soc.list"
    depmod -b "$DIST_DIR" -F "$DIST_DIR/System.map" -e "$KREL" > "$OUT_DIR/logs/depmod97.log" 2>&1 || true
    python3 -I "$WORK_DIR/bsp612/tools/first-stage.py" "$DIST_DIR" || true
    collect_modules_tar "$DIST_DIR/lib/modules" "gki-and-soc-${KREL}"

    # Link bsp612/techpacks/mm-drivers (needed by gpu and audio build.sh) and prepare wlan/work
    mkdir -p "$WORK_DIR/bsp612/techpacks"
    if [ -d "$WORK_DIR/drivers612/display/techpack/mm-drivers" ]; then
      ln -sfn "$WORK_DIR/drivers612/display/techpack/mm-drivers" "$WORK_DIR/bsp612/techpacks/mm-drivers"
    fi
    if [ -x "$WORK_DIR/drivers612/conn/wlan/build.sh" ] && [ ! -d "$WORK_DIR/drivers612/conn/wlan/work/qcacld-3.0" ]; then
      (cd "$WORK_DIR/drivers612/conn/wlan" && ./build.sh prepare) \
        > "$OUT_DIR/logs/wlan-prepare.log" 2>&1 || { tail -n 30 "$OUT_DIR/logs/wlan-prepare.log"; }
    fi

    # Rebuild out-of-tree drivers612/samsung612 modules against S97_MOD/LAH97 so they match
    # 6.12.97-Astra vermagic, kABI (CONFIG_SYSVIPC/CONFIG_CGROUP_PIDS), and FOD/touch fixes!
    if [ -x "$WORK_DIR/tools/rebuild-612-modules.sh" ]; then
      ORIG_BK="$WORK_DIR/bsp612/kernel.orig-612-81"
      ORIG_LAH="$WORK_DIR/bsp612/out/lahaina.orig-612-81"
      [ -e "$WORK_DIR/bsp612/kernel" ] && mv "$WORK_DIR/bsp612/kernel" "$ORIG_BK"
      [ -e "$WORK_DIR/bsp612/out/lahaina" ] && mv "$WORK_DIR/bsp612/out/lahaina" "$ORIG_LAH"
      ln -sfn "$S97_MOD" "$WORK_DIR/bsp612/kernel"
      ln -sfn "$LAH97" "$WORK_DIR/bsp612/out/lahaina"
      KERNELRELEASE="$KREL" KBUILD_GENDWARFKSYMS_STABLE=1 "$WORK_DIR/tools/rebuild-612-modules.sh" \
        2>&1 | tee "$OUT_DIR/logs/rebuild-612-modules-97.log" || true
      if [ -d "$WORK_DIR/logs/rebuild-612" ]; then
        cp -r "$WORK_DIR/logs/rebuild-612" "$OUT_DIR/logs/" || true
        for fail_name in $(grep '^FAIL ' "$OUT_DIR/logs/rebuild-612-modules-97.log" | awk '{print $2}' | tr '/' '_'); do
          if [ -f "$WORK_DIR/logs/rebuild-612/${fail_name}.log" ]; then
            echo "=== tail of ${fail_name}.log ==="
            tail -n 25 "$WORK_DIR/logs/rebuild-612/${fail_name}.log"
          fi
        done
      fi
      rm -f "$WORK_DIR/bsp612/kernel" "$WORK_DIR/bsp612/out/lahaina"
      [ -e "$ORIG_BK" ] && mv "$ORIG_BK" "$WORK_DIR/bsp612/kernel"
      [ -e "$ORIG_LAH" ] && mv "$ORIG_LAH" "$WORK_DIR/bsp612/out/lahaina"

      build_extra_oot_modules "$S97_MOD" "$LAH97" "$C97/bin/" "$KREL"

      mkdir -p "$OUT_DIR/modules/oot-ko"
      find "$WORK_DIR/drivers612" "$WORK_DIR/samsung612" -name '*.ko' -exec cp -n {} "$OUT_DIR/modules/oot-ko/" \; 2>/dev/null || true
      if [ -n "$(ls -A "$OUT_DIR/modules/oot-ko" 2>/dev/null)" ]; then
        collect_modules_tar "$OUT_DIR/modules/oot-ko" "drivers612-oot-${KREL}"
      fi
      rm -rf "$OUT_DIR/modules/oot-ko"
    fi
    note "modules_built_against=$KREL (matching Image kABI + vermagic)"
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

# ------------------------------------------------------------------ 4 vendor_boot/dtbo parts (build or reuse cache)
ROM_BOOT="$(find_rom_img boot.img || true)"
ROM_VBOOT="$(find_rom_img vendor_boot.img || true)"
ROM_DTBO="$(find_rom_img dtbo.img || true)"

WANT_HASH="$(SOURCE_REF="$SOURCE_REF" "$CI_DIR/vendor-parts-hash.sh" "$VARIANT" "$WORK_DIR" "$CI_DIR" "${KREL:-unknown}" "${ROM_DTBO:-}")"
CACHE_DIR="$CI_GENERATED_DIR/$ROM_KEY/$SOURCE_REF/$VARIANT"
PARTS_DIR="$OUT_DIR/vendor-parts"
mkdir -p "$PARTS_DIR"
note "rom_key=$ROM_KEY"
note "cache_dir=ci/generated/$ROM_KEY/$SOURCE_REF/$VARIANT"

cache_valid() {
  [ "$FORCE_REBUILD_PARTS" != "true" ] || return 1
  [ -f "$CACHE_DIR/inputs.sha256" ] || return 1
  [ "$(cat "$CACHE_DIR/inputs.sha256")" = "$WANT_HASH" ] || return 1
  for f in vendor_boot.dtb vendor-cmdline.txt vendor-ramdisk-a52.cpio.lz4 dtbo.raw; do
    [ -s "$CACHE_DIR/$f" ] || return 1
  done
  return 0
}

if cache_valid; then
  note "vendor_parts=reused-from-ci-build (hash=$WANT_HASH)"
  cp -f "$CACHE_DIR/vendor_boot.dtb" "$CACHE_DIR/vendor-cmdline.txt" \
        "$CACHE_DIR/vendor-ramdisk-a52.cpio.lz4" "$CACHE_DIR/dtbo.raw" "$PARTS_DIR/"
  PARTS_UPDATED="false"
else
  note "vendor_parts=rebuilding-from-source (hash=$WANT_HASH, force=$FORCE_REBUILD_PARTS)"
  WORK_DIR="$WORK_DIR" HOST_TOOLS_DIR="$HOST_TOOLS_DIR" KREL="${KREL:-unknown}" \
    DIST_DIR="${DIST_DIR:-$WORK_DIR/bsp612/out/dist}" ROM_DTBO="${ROM_DTBO:-}" \
    SYS_MAP="${SYS_MAP:-}" SRC_SHA="$SRC_SHA" LOGS_DIR="$OUT_DIR/logs" \
    "$CI_DIR/build-vendor-parts.sh" "$VARIANT" "$PARTS_DIR" 2>&1 | tee "$OUT_DIR/logs/build-vendor-parts.log"

  # Stage the 4 files + hash + metadata for the commit-parts job to push back to ci-build
  mkdir -p "$VENDOR_PARTS_OUT_DIR"
  cp -f "$PARTS_DIR/vendor_boot.dtb" "$PARTS_DIR/vendor-cmdline.txt" \
        "$PARTS_DIR/vendor-ramdisk-a52.cpio.lz4" "$PARTS_DIR/dtbo.raw" "$VENDOR_PARTS_OUT_DIR/"
  printf '%s\n' "$WANT_HASH" > "$VENDOR_PARTS_OUT_DIR/inputs.sha256"
  cat > "$VENDOR_PARTS_OUT_DIR/meta.txt" <<EOF
variant=$VARIANT
rom_key=$ROM_KEY
rom_images_branch=${ROM_IMAGES_BRANCH:-none}
source_ref=$SOURCE_REF
source_sha=$SRC_SHA
krel=${KREL:-unknown}
built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
inputs_sha256=$WANT_HASH
EOF
  PARTS_UPDATED="true"
  note "vendor_parts_staged=$VENDOR_PARTS_OUT_DIR"
fi

set_gh_output "parts_updated" "$PARTS_UPDATED"
set_gh_output "parts_hash" "$WANT_HASH"
set_gh_output "rom_key" "$ROM_KEY"

# ------------------------------------------------------------------ Packaging: repacked images + Ghost-format TWRP zip
if [ "$PACKAGING_MODE" = "artifacts-only" ]; then
  PACK_STATUS="skipped (packaging_mode=artifacts-only)"
else
  A52DIR="$WORK_DIR/drivers612/realboot/anykernel/a52boot"
  if [ -n "$ROM_BOOT" ] && [ -n "$ROM_VBOOT" ] && [ -n "$ROM_DTBO" ]; then
    if build_a52boot; then
      AKH="$A52DIR/out/a52boot-host"
      mkdir -p "$OUT_DIR/images"
      "$AKH" mkboot "$ROM_BOOT" "$OUT_DIR/Image" "$OUT_DIR/images/boot.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-mkboot.log"
      "$AKH" mkvendor "$ROM_VBOOT" "$PARTS_DIR/vendor_boot.dtb" "$PARTS_DIR/vendor-cmdline.txt" \
        "$PARTS_DIR/vendor-ramdisk-a52.cpio.lz4" "$OUT_DIR/images/vendor_boot.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-mkvendor.log"
      "$AKH" mkdtbo "$ROM_DTBO" "$PARTS_DIR/dtbo.raw" "$OUT_DIR/images/dtbo.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-mkdtbo.log"
      "$AKH" budget "$OUT_DIR/images/boot.img" "$OUT_DIR/images/vendor_boot.img" 2>&1 | tee "$OUT_DIR/logs/a52boot-budget.log" \
        || note "WARNING: a52boot budget check failed (see logs/a52boot-budget.log)"

      SRC_SHA="$SRC_SHA" "$CI_DIR/mk-twrp-zip.sh" "$VARIANT" "${KREL:-unknown}" \
        "$OUT_DIR/images" "$OUT_DIR/zip" 2>&1 | tee "$OUT_DIR/logs/mk-twrp-zip.log"
      PACK_STATUS="ghost-twrp-zip-and-3-images-built"
      note "repacked_images=images/{boot.img,vendor_boot.img,dtbo.img}"
    else
      PACK_STATUS="a52boot-build-failed"
      if [ "$PACKAGING_MODE" = "zip-required" ]; then
        note "packaging=$PACK_STATUS"
        exit 1
      fi
    fi
  else
    note "rom_images_missing=true (Ghost-format TWRP zip requires boot.img, vendor_boot.img, dtbo.img from rom_images_repo)"
    PACK_STATUS="skipped (rom_images_missing)"
    if [ "$PACKAGING_MODE" = "zip-required" ]; then
      note "packaging=$PACK_STATUS"
      exit 1
    fi
  fi
fi

note "packaging=$PACK_STATUS"

(
  cd "$OUT_DIR"
  find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | xargs sha256sum > SHA256SUMS
)
note "done=true"
