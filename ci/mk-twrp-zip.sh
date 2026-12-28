#!/usr/bin/env bash
# Ghost-format TWRP / Recovery flashable zip builder.
# Packages repacked images/{boot.img,vendor_boot.img,dtbo.img} and a standalone
# shell update-binary that flashes them directly (no on-device a52boot needed).
set -euo pipefail

VARIANT="${1:?usage: mk-twrp-zip.sh <variant> <krel> <images_dir> <out_zip_dir>}"
KREL="${2:?krel}"
IMAGES_DIR="${3:?images_dir}"
OUT_ZIP_DIR="${4:?out_zip_dir}"
SRC_SHA="${SRC_SHA:-unknown}"
BUILD_DATE="$(date -u +%Y-%m-%d)"

for img in boot.img vendor_boot.img dtbo.img; do
  [ -s "$IMAGES_DIR/$img" ] || { echo "ERROR: missing $IMAGES_DIR/$img" >&2; exit 1; }
done

mkdir -p "$OUT_ZIP_DIR"
ST="$(mktemp -d "${TMPDIR:-/tmp}/a52s-zip.XXXXXX")"
trap 'rm -rf "$ST"' EXIT

Z1="$ST/ziproot"
mkdir -p "$Z1/META-INF/com/google/android" "$Z1/images"

cp -f "$IMAGES_DIR/boot.img" "$Z1/images/boot.img"
cp -f "$IMAGES_DIR/vendor_boot.img" "$Z1/images/vendor_boot.img"
cp -f "$IMAGES_DIR/dtbo.img" "$Z1/images/dtbo.img"
chmod 0644 "$Z1/images/"*.img

printf '# Dummy file; update-binary is a shell script\n' > "$Z1/META-INF/com/google/android/updater-script"

cat > "$Z1/META-INF/com/google/android/update-binary" <<'EOF'
#!/sbin/sh
# Recovery Flashable Zip (direct boot/dtbo/vendor_boot image flasher)

OUTFD="/proc/self/fd/$2"
ZIPFILE="$3"
TMPDIR="/tmp/astra-flash"

ui_print() {
  while [ "$#" -gt 0 ]; do
    echo -e "ui_print $1\nui_print" >> "$OUTFD"
    shift
  done
}

set_progress() { echo "set_progress $1" >> "$OUTFD"; }

package_extract_dir() {
  local entry outfile
  for entry in $(unzip -l "$ZIPFILE" 2>/dev/null | tail -n+4 | grep -v '/$' | grep -o " $1.*$" | cut -c2-); do
    outfile="$(echo "$entry" | sed "s|${1}|${2}|")"
    mkdir -p "$(dirname "$outfile")"
    unzip -o "$ZIPFILE" "$entry" -p > "$outfile"
  done
}

write_raw_image() { dd if="$1" of="$2" bs=1048576; }

abort() {
  ui_print " " "$1" "Installation aborted."
  rm -rf "$TMPDIR"
  exit 1
}

ui_print " "
ui_print "##########################################"
ui_print "Device:     Samsung Galaxy A52s 5G (a52sxq)"
EOF

cat >> "$Z1/META-INF/com/google/android/update-binary" <<EOF
ui_print "Variant:    ${VARIANT}"
ui_print "Kernel:     ${KREL}"
ui_print "Commit:     ${SRC_SHA}"
ui_print "Build date: ${BUILD_DATE}"
EOF

cat >> "$Z1/META-INF/com/google/android/update-binary" <<'EOF'
ui_print "##########################################"
ui_print " "
set_progress 0

if ! getprop ro.boot.bootloader | grep -qE "A528"; then
  abort "Unsupported device. This kernel is for Galaxy A52s 5G (SM-A528B) only."
fi

ui_print "- Extracting images..."
rm -rf "$TMPDIR"
mkdir -p "$TMPDIR"
package_extract_dir "images" "$TMPDIR/" || abort "Failed to extract images."
set_progress 20

ui_print "- Verifying images..."
for img in boot.img dtbo.img vendor_boot.img; do
  [ -s "$TMPDIR/$img" ] || abort "Missing image: $img"
done
set_progress 30

ui_print "- Flashing boot.img..."
write_raw_image "$TMPDIR/boot.img" "/dev/block/bootdevice/by-name/boot" || abort "Failed to flash boot.img"
set_progress 50

ui_print "- Flashing dtbo.img..."
write_raw_image "$TMPDIR/dtbo.img" "/dev/block/bootdevice/by-name/dtbo" || abort "Failed to flash dtbo.img"
set_progress 70

ui_print "- Flashing vendor_boot.img..."
write_raw_image "$TMPDIR/vendor_boot.img" "/dev/block/bootdevice/by-name/vendor_boot" || abort "Failed to flash vendor_boot.img"
set_progress 90

ui_print "- Cleaning up..."
rm -rf "$TMPDIR"
sync
set_progress 100

ui_print " "
ui_print "Installation complete. Reboot to system."
ui_print " "
EOF
chmod 0755 "$Z1/META-INF/com/google/android/update-binary"

ZK="a52s-${VARIANT}-${SRC_SHA}-twrp.zip"
(cd "$Z1" && zip -q -r -X "$OUT_ZIP_DIR/$ZK" .)
(cd "$OUT_ZIP_DIR" && sha256sum "$ZK" > SHA256SUMS)
echo "[zip] built $OUT_ZIP_DIR/$ZK"
