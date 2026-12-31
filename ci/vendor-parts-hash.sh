#!/usr/bin/env bash
# Compute a deterministic SHA256 hash over every input that affects the 4 generated
# vendor_boot/dtbo parts for a given variant. When this hash changes (or any of the
# 4 files is missing), CI automatically rebuilds and commits the updated files to ci-build.
set -euo pipefail

VARIANT="${1:?usage: vendor-parts-hash.sh <variant> <work_dir> <ci_dir> <krel> [rom_dtbo_path]}"
WORK_DIR="${2:?work_dir}"
CI_DIR="${3:?ci_dir}"
KREL="${4:-unknown}"
ROM_DTBO="${5:-}"

{
  echo "variant=$VARIANT"
  echo "source_ref=${SOURCE_REF:-main}"
  echo "krel=$KREL"
  if [ -n "$ROM_DTBO" ] && [ -f "$ROM_DTBO" ]; then
    echo "rom_dtbo=$(sha256sum "$ROM_DTBO" | awk '{print $1}')"
  else
    echo "rom_dtbo=none"
  fi

  # CI scripts that control how the 4 files are generated
  for f in "$CI_DIR/build-vendor-parts.sh" "$CI_DIR/vendor-parts-hash.sh"; do
    [ -f "$f" ] && echo "ci:$(basename "$f")=$(sha256sum "$f" | awk '{print $1}')"
  done

  # Astra overlays (only included when building the astra branch)
  ASTRA_DIR="$(dirname "$CI_DIR")/astra"
  if { [ "${SOURCE_REF:-main}" = "astra" ] || [ "${SOURCE_REF:-main}" = "6.18-dev" ]; } && [ -d "$ASTRA_DIR" ]; then
    find "$ASTRA_DIR" -type f ! -name '*.md' | LC_ALL=C sort | xargs -r sha256sum
  fi

  # Upstream source inputs in $WORK_DIR
  PATHS=(
    "SOURCES.lock"
    "bsp612/patches"
    "bsp612/lahaina_perf.fragment"
    "drivers612/boarddt"
    "drivers612/hwbringup"
    "drivers612/busdcvs"
    "drivers612/realboot/dts"
    "drivers612/modem/stages"
    "drivers612/camera/a52sxq-camera.dtsi"
    "drivers612/nfc"
    "drivers612/fingerprint"
    "drivers612/vibrator"
    "bsp618/android/stage-618"
    "bsp618/android/mkdtb-618.sh"
    "kexec/mkandroidtree.sh"
    "kexec/mkfulltree.sh"
  )
  case "$VARIANT" in
    6.18-ack)
      PATHS+=("bsp618/port/patches" "bsp618/port/port618.py" "bsp618/build-survey.sh")
      ;;
    6.12.97-plain|6.12.97-susfs)
      PATHS+=("patches/oneui-612/release97")
      ;;
  esac

  (
    cd "$WORK_DIR"
    for p in "${PATHS[@]}"; do
      if [ -f "$p" ]; then
        sha256sum "$p"
      elif [ -d "$p" ]; then
        find "$p" -type f \
          ! -path '*/out/*' ! -path '*/dt-work/*.dtbo' ! -path '*/dt-work/*.dtb' \
          ! -name '*.ko' ! -name '*.o' \
          | LC_ALL=C sort | xargs -r sha256sum
      fi
    done
  )
} | sha256sum | awk '{print $1}'
