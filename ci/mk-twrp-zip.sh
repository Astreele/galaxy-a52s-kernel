#!/usr/bin/env bash
# Generic TWRP / Recovery AnyKernel-style zip builder for BOTH 6.12.* and 6.18.* variants.
# Reuses upstream's real update-binary, updater-script, and static arm64 a52boot binary.
set -euo pipefail

VARIANT="${1:?usage: mk-twrp-zip.sh <variant> <krel> <image> <parts_dir> <a52boot_arm64> <work_dir> <out_zip_dir>}"
KREL="${2:?krel}"
IMAGE="${3:?image}"
PARTS_DIR="${4:?parts_dir}"
A52BOOT_ARM64="${5:?a52boot_arm64}"
WORK_DIR="${6:?work_dir}"
OUT_ZIP_DIR="${7:?out_zip_dir}"
SRC_SHA="${SRC_SHA:-unknown}"

TWRP_DIR="$WORK_DIR/drivers612/realboot/twrp"
[ -f "$TWRP_DIR/update-binary" ] || { echo "ERROR: missing $TWRP_DIR/update-binary" >&2; exit 1; }
[ -f "$A52BOOT_ARM64" ] || { echo "ERROR: missing $A52BOOT_ARM64" >&2; exit 1; }
for f in Image; do [ -s "$IMAGE" ] || { echo "ERROR: missing $IMAGE" >&2; exit 1; }; done
for f in vendor_boot.dtb vendor-cmdline.txt vendor-ramdisk-a52.cpio.lz4 dtbo.raw; do
  [ -s "$PARTS_DIR/$f" ] || { echo "ERROR: missing $PARTS_DIR/$f" >&2; exit 1; }
done

mkdir -p "$OUT_ZIP_DIR"
ST="$(mktemp -d "${TMPDIR:-/tmp}/a52s-zip.XXXXXX")"
trap 'rm -rf "$ST"' EXIT

PARTS_KB=$(( (100663296 + 100663296 + 25165824) / 1024 ))

stage_meta() {
  local d="$1" mode="$2" title="$3" need_kb="$4"
  mkdir -p "$d/META-INF/com/google/android" "$d/META-INF/com/android" "$d/bin"
  install -m 0755 "$TWRP_DIR/update-binary" "$d/META-INF/com/google/android/update-binary"
  # Remove the backup/restore mechanism entirely from the CI zip
  sed -i \
    -e '/^[[:space:]]*do_backup_ak$/d' \
    -e 's/Rollback: flash the restore zip (it writes the backup back), or your ROM'\''s own images\./Rollback: flash your ROM'\''s own boot, vendor_boot, and dtbo images./' \
    "$d/META-INF/com/google/android/update-binary"
  install -m 0644 "$TWRP_DIR/updater-script" "$d/META-INF/com/google/android/updater-script"
  printf 'ota-type=BLOCK\npre-device=a52sxq\n' > "$d/META-INF/com/android/metadata"
  install -m 0755 "$A52BOOT_ARM64" "$d/bin/a52boot"
  cat > "$d/README-TWRP.txt" <<EOF
Galaxy A52s 5G (SM-A528B, a52sxq) - ${VARIANT} (${KREL}, source ${SRC_SHA})
Built automatically by GitHub Actions (ci-build branch) from kusti420/galaxy-a52s-kernel.

Flashes kernel, vendor_boot (dtb + cmdline + first-stage modules), and dtbo over your ROM's
existing images using a52boot. Keep your ROM's original boot/vendor_boot/dtbo images handy
for recovery if needed.
EOF
  # Note: update-binary reads the config filename 'a52s-k612.conf' for all MODE=ak zips.
  cat > "$d/a52s-k612.conf" <<EOF
MODE=$mode
TITLE=$title
KREL=$KREL
ADDON=none
NEED_TMP_KB=$need_kb
ICE_RAW=0
EOF
}

write_sums() {
  local d="$1"
  (
    cd "$d"
    find . -type f ! -path './META-INF/*' ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort \
      | xargs sha256sum
  ) > "$d.sums"
  mv "$d.sums" "$d/SHA256SUMS"
}

Z1="$ST/install"
mkdir -p "$Z1/kernel"
cp "$IMAGE" "$Z1/kernel/Image"
cp "$PARTS_DIR/vendor_boot.dtb" "$Z1/kernel/vendor_boot.dtb"
cp "$PARTS_DIR/vendor-cmdline.txt" "$Z1/kernel/vendor-cmdline.txt"
cp "$PARTS_DIR/vendor-ramdisk-a52.cpio.lz4" "$Z1/kernel/vendor-ramdisk-a52.cpio.lz4"
cp "$PARTS_DIR/dtbo.raw" "$Z1/kernel/dtbo.raw"
chmod 0644 "$Z1/kernel/"*

kb="$(du -sk --apparent-size "$Z1" | cut -f1)"
stage_meta "$Z1" ak "Galaxy A52s 5G ${VARIANT} (${KREL}, ${SRC_SHA})" $((kb * 2 + PARTS_KB * 2 + 80000 + 16384))
write_sums "$Z1"

ZK="a52s-${VARIANT}-${SRC_SHA}-twrp.zip"
(cd "$Z1" && zip -q -r -X "$OUT_ZIP_DIR/$ZK" .)
(cd "$OUT_ZIP_DIR" && sha256sum "$ZK" > SHA256SUMS)
echo "[zip] built $OUT_ZIP_DIR/$ZK"
