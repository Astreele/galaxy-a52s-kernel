#!/usr/bin/env bash
# Build the 4 vendor_boot/dtbo parts from source for ANY variant (6.12-bsp, 6.18-ack,
# 6.12.97-plain, 6.12.97-susfs):
#   1. vendor_boot.dtb
#   2. vendor-cmdline.txt
#   3. vendor-ramdisk-a52.cpio.lz4
#   4. dtbo.raw
#
# Uses upstream's own DT recipes (boarddt/check-dt.sh, kexec/mkandroidtree.sh,
# bsp618/android/mkdtb-618.sh, a52sxq-realboot-dtbo.dts) and stage load lists
# (bsp618/android/stage-618/*/load.list + drivers612/modem/stages/).
set -euo pipefail

VARIANT="${1:?usage: build-vendor-parts.sh <variant> <out_parts_dir>}"
PARTS_OUT="${2:?out_parts_dir}"
WORK_DIR="${WORK_DIR:?WORK_DIR}"
HOST_TOOLS_DIR="${HOST_TOOLS_DIR:?HOST_TOOLS_DIR}"
KREL="${KREL:?KREL}"
DIST_DIR="${DIST_DIR:?DIST_DIR}"
ROM_DTBO="${ROM_DTBO:-}"
SYS_MAP="${SYS_MAP:-$DIST_DIR/System.map}"
SRC_SHA="${SRC_SHA:-unknown}"
LOGS_DIR="${LOGS_DIR:-$PARTS_OUT/logs}"

mkdir -p "$PARTS_OUT" "$LOGS_DIR"
ST="$(mktemp -d "${TMPDIR:-/tmp}/a52s-parts.XXXXXX")"
trap 'rm -rf "$ST"' EXIT

cd "$WORK_DIR"

log() { echo "[parts:$VARIANT] $*"; }
trap 'rc=$?; echo "[parts:$VARIANT] ABORT line=$LINENO rc=$rc cmd=$BASH_COMMAND" >&2' ERR

run_logged() {
  local label="$1" logfile="$2"
  shift 2
  log "step: $label"
  local rc=0
  "$@" > "$logfile" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "[parts:$VARIANT] FAILED (rc=$rc) step=$label log=$logfile ($(wc -c < "$logfile" 2>/dev/null || echo 0) bytes)" >&2
    if [ -s "$logfile" ]; then
      tail -n 60 "$logfile" >&2
    else
      echo "[parts:$VARIANT] (log file is empty)" >&2
    fi
    exit "$rc"
  fi
}

# ---------------------------------------------------------------- 1. dtbo.raw
# Must match build-realboot.sh: -p 65536 free space for Samsung ABL libufdt string-table
# growth, wrapped into an r01/r02 DTBO table (magic 0xd7b7ab1e) via board-table.sh + mkdtboimg.
log "building dtbo.raw from drivers612/realboot/dts/a52sxq-realboot-dtbo.dts"
MARKER="${VARIANT}-${SRC_SHA}"
MKDTBO_PY="$HOST_TOOLS_DIR/libufdt/utils/src/mkdtboimg.py"
sed "s/@MARKER@/$MARKER/g" drivers612/realboot/dts/a52sxq-realboot-dtbo.dts > "$ST/dtbo.dts"
dtc -q -@ -p 65536 -I dts -O dtb -o "$ST/realboot.dtbo" "$ST/dtbo.dts"
run_logged "realboot/tools/board-table.sh" "$LOGS_DIR/dtbo-table.log" \
  bash "$WORK_DIR/drivers612/realboot/tools/board-table.sh" "$ST" "$MKDTBO_PY"
cp -f "$ST/dtbo-raw.img" "$PARTS_OUT/dtbo.raw"

# ---------------------------------------------------------------- 2. vendor_boot.dtb
log "building vendor_boot.dtb"
# Ensure 6.12 base DTB (yupik.dtb) exists even for 6.18 / 6.12.97 variants
if [ ! -f "$WORK_DIR/bsp612/out/dist/dtb/yupik.dtb" ]; then
  log "yupik.dtb missing; preparing bsp612 dtbs"
  if [ ! -d "$WORK_DIR/bsp612/kernel/.git" ]; then
    tools/fetch-sources.sh bsp612/kernel donors/clo-kernel-6.12 donors/clo-devicetree-6.12
  fi
  # Skip redundant assemble.sh if build-variant.sh already assembled bsp612/
  if [ ! -f "$WORK_DIR/bsp612/soc-repo/Kconfig.ext" ] || \
     [ ! -f "$WORK_DIR/bsp612/lahaina_perf.fragment" ] || \
     [ ! -e "$WORK_DIR/bsp612/kernel/arch/arm64/boot/dts/vendor" ]; then
    run_logged "bsp612/assemble.sh" "$LOGS_DIR/bsp612-dt-assemble.log" bsp612/assemble.sh
  else
    log "bsp612 already assembled; skipping assemble.sh"
  fi

  # dtbs only needs gki_defconfig + lahaina_perf.fragment (no need to recompile Image).
  # Pass RUSTC/HOSTRUSTC/BINDGEN + LIBCLANG_PATH because android16-6.12 gki_defconfig has CONFIG_RUST=y.
  CLANG_612="$ANDROID_TREE/prebuilts/clang/host/linux-x86/clang-r547379"
  RUST_612="$HOME/.rustup/toolchains/1.82.0-x86_64-unknown-linux-gnu/bin/rustc"
  if [ ! -x "$CLANG_612/bin/clang" ]; then
    CLANG_612="$ANDROID_TREE/prebuilts/clang/host/linux-x86/clang-r596125"
    RUST_612="$HOME/.rustup/toolchains/1.91.1-x86_64-unknown-linux-gnu/bin/rustc"
  fi
  export LIBCLANG_PATH="$CLANG_612/lib"
  BINDGEN_BIN="$ANDROID_TREE/prebuilts/clang-tools/linux-x86/bin/bindgen"
  DT_MAKE=(make -C "$WORK_DIR/bsp612/kernel" ARCH=arm64 LLVM="$CLANG_612/bin/" \
    O="$WORK_DIR/bsp612/out/lahaina" KCONFIG_EXT_PREFIX="$WORK_DIR/bsp612/soc-repo/" \
    RUSTC="$RUST_612" HOSTRUSTC="$RUST_612" BINDGEN="$BINDGEN_BIN")

  [ -L "$WORK_DIR/bsp612/out/lahaina" ] && rm -f "$WORK_DIR/bsp612/out/lahaina"
  mkdir -p "$WORK_DIR/bsp612/out/lahaina" "$WORK_DIR/bsp612/out/dist/dtb"

  run_logged "bsp612 gki_defconfig" "$LOGS_DIR/bsp612-dt-defconfig.log" "${DT_MAKE[@]}" gki_defconfig
  run_logged "bsp612 merge_config" "$LOGS_DIR/bsp612-dt-merge.log" bash -c '
    cd "$1" && ARCH=arm64 LLVM="$2" KCONFIG_EXT_PREFIX="$3" \
      scripts/kconfig/merge_config.sh -m -O "$4" "$4/.config" "$5"
  ' _ "$WORK_DIR/bsp612/kernel" "$CLANG_612/bin/" "$WORK_DIR/bsp612/soc-repo/" \
      "$WORK_DIR/bsp612/out/lahaina" "$WORK_DIR/bsp612/lahaina_perf.fragment"
  run_logged "bsp612 olddefconfig" "$LOGS_DIR/bsp612-dt-olddefconfig.log" bash -c '
    "$@" < /dev/null
  ' _ "${DT_MAKE[@]}" olddefconfig
  run_logged "bsp612 dtbs" "$LOGS_DIR/bsp612-dt-build.log" \
    env DTC_INCLUDE="$WORK_DIR/bsp612/soc-repo/include" \
    "${DT_MAKE[@]}" DTC_FLAGS=-@ dtstree=arch/arm64/boot/dts/vendor -j"$(nproc)" dtbs
  cp "$WORK_DIR/bsp612/out/lahaina/arch/arm64/boot/dts/vendor/qcom/yupik.dtb" \
    "$WORK_DIR/bsp612/out/dist/dtb/yupik.dtb"
  log "yupik.dtb built ($(stat -c %s "$WORK_DIR/bsp612/out/dist/dtb/yupik.dtb") bytes)"
fi

# drivers612/boarddt/check-dt.sh expects testdev-PHONE{1,2}/dtbo.img and MKDTBO.
# Feed it the ROM's dtbo.img (from rom_images_repo) and run SRC=stock1 cleanly.
if [ -n "$ROM_DTBO" ] && [ -f "$ROM_DTBO" ]; then
  mkdir -p "$WORK_DIR/testdev-PHONE1" "$WORK_DIR/testdev-PHONE2"
  cp -f "$ROM_DTBO" "$WORK_DIR/testdev-PHONE1/dtbo.img"
  cp -f "$ROM_DTBO" "$WORK_DIR/testdev-PHONE2/dtbo.img"
  MKDTBO_PY="$HOST_TOOLS_DIR/libufdt/utils/src/mkdtboimg.py"
  cp "$WORK_DIR/drivers612/boarddt/check-dt.sh" "$ST/check-dt.sh.orig"
  sed -i "s|^MKDTBO=.*|MKDTBO=$MKDTBO_PY|" "$WORK_DIR/drivers612/boarddt/check-dt.sh"
  # Ensure hwbringup GPU/video/audio dtbos exist before mkandroidtree.sh
  if [ -x "$WORK_DIR/drivers612/hwbringup/mkdtb.sh" ]; then
    log "step: boarddt/check-dt.sh"
    if ! (cd "$WORK_DIR/drivers612/boarddt" && SRC=stock1 ./check-dt.sh) > "$LOGS_DIR/boarddt-check.log" 2>&1; then
      echo "[parts:$VARIANT] WARNING: boarddt/check-dt.sh exited non-zero; tail:"
      tail -n 30 "$LOGS_DIR/boarddt-check.log"
    fi
    mkdir -p "$WORK_DIR/out-ack/kx"
    run_logged "kexec/mkfulltree.sh" "$LOGS_DIR/mkfulltree.log" \
      kexec/mkfulltree.sh r02 "$WORK_DIR/out-ack/kx/full-r02-usb.dtb"
    run_logged "hwbringup/mkdtb.sh" "$LOGS_DIR/hwbringup-mkdtb.log" \
      "$WORK_DIR/drivers612/hwbringup/mkdtb.sh"
  fi
  # Build the merged Android board DTB directly (same exact steps as kexec/mkandroidtree.sh,
  # without re-running check-dt.sh with SRC=rom and without requiring a pre-existing
  # out-ack/kx/android-r02.dtb for nfc/fingerprint dt-check.sh).
  H="$WORK_DIR/drivers612/hwbringup/dt"
  DTC_BIN="$WORK_DIR/bsp612/out/lahaina/scripts/dtc/dtc"
  [ -x "$DTC_BIN" ] || DTC_BIN="$(command -v dtc)"

  run_logged "fdtoverlay gpu+video" "$LOGS_DIR/dt-gpu-video.log" \
    fdtoverlay -i "$WORK_DIR/out-ack/kx/full-r02-usb.dtb" -o "$ST/android-r02.gv" \
    "$H/gpu.dtbo" "$H/video.dtbo"
  for n in qcom,secure_cdsp qcom,display; do
    fdtput -t s "$ST/android-r02.gv" "/soc/qcom,dma-heaps/$n" status disabled
  done

  build_dt_ov() {
    local name="$1" inc="$2" dtsi="$3" out_dtbo="$4"
    mkdir -p "$(dirname "$out_dtbo")"
    printf '/dts-v1/;\n/plugin/;\n#include "%s"\n' "$dtsi" > "$ST/${name}.wrap.dts"
    run_logged "cpp ${name}.dtbo" "$LOGS_DIR/dt-${name}-cpp.log" \
      cpp -nostdinc -undef -D__DTS__ -x assembler-with-cpp -P \
      -I"$inc" -I"$WORK_DIR/bsp612/soc-repo/include" \
      -I"$WORK_DIR/bsp612/kernel/include" \
      -I"$WORK_DIR/bsp612/kernel/scripts/dtc/include-prefixes" \
      "$ST/${name}.wrap.dts" -o "$ST/${name}.pp.dtso"
    run_logged "dtc ${name}.dtbo" "$LOGS_DIR/dt-${name}-dtc.log" \
      "$DTC_BIN" -@ -q -I dts -O dtb -o "$out_dtbo" "$ST/${name}.pp.dtso"
  }

  build_dt_ov fastrpc "$WORK_DIR/drivers612/secure/adsprpc" \
    "$WORK_DIR/drivers612/secure/adsprpc/a52sxq-fastrpc.dtsi" "$H/fastrpc.dtbo"
  build_dt_ov camera "$WORK_DIR/drivers612/camera" \
    "$WORK_DIR/drivers612/camera/a52sxq-camera.dtsi" "$ST/camera.dtbo"
  build_dt_ov nfc "$WORK_DIR/drivers612/nfc" \
    "$WORK_DIR/drivers612/nfc/a52sxq-nfc.dtsi" "$ST/nfc.dtbo"
  build_dt_ov fingerprint "$WORK_DIR/drivers612/fingerprint" \
    "$WORK_DIR/drivers612/fingerprint/a52sxq-fingerprint.dtsi" "$ST/fingerprint.dtbo"
  run_logged "dtc vibrator.dtbo" "$LOGS_DIR/dt-vibrator-dtc.log" \
    "$DTC_BIN" -@ -q -I dts -O dtb -o "$ST/vibrator.dtbo" \
    "$WORK_DIR/drivers612/vibrator/vib-overlay.dts"

  run_logged "fdtoverlay android-r02.dtb" "$LOGS_DIR/dt-merge-all.log" \
    fdtoverlay -i "$ST/android-r02.gv" -o "$ST/android-r02.dtb" \
    "$H/audio.dtbo" "$H/fastrpc.dtbo" "$ST/camera.dtbo" \
    "$ST/fingerprint.dtbo" "$ST/vibrator.dtbo" "$ST/nfc.dtbo"

  fdtput -t s "$ST/android-r02.dtb" /soc/qcom,pmic_glink/qcom,battery_charger status disabled
  fdtput -t u "$ST/android-r02.dtb" /soc/qcom,msm-audio-apr/qcom,q6core-audio/sound qcom,wcn-btfm 1
  SWB=/soc/qcom,msm-audio-apr/qcom,q6core-audio/bolero-cdc
  for n in rx-macro@3200000/rx_swr_master tx-macro@3220000/tx_swr_master wsa-macro@3240000/wsa_swr_master; do
    fdtput -t x "$ST/android-r02.dtb" "$SWB/$n" qcom,swr-master-version 0x01060000
  done
  run_logged "busdcvs/dt-fix.sh" "$LOGS_DIR/dt-busdcvs-fix.log" \
    "$WORK_DIR/drivers612/busdcvs/dt-fix.sh" "$ST/android-r02.dtb"
  run_logged "sysfscompat.py" "$LOGS_DIR/dt-sysfscompat.log" \
    python3 -I "$WORK_DIR/drivers612/boarddt/tools/sysfscompat.py" apply -q \
    "$ST/android-r02.dtb" "$ST/android-r02.dtb"

  # 6.12 parity fixes kept in drivers612/realboot/build-realboot.sh (QRNG=1, HALL=1):
  # bind qrng_dlkm to the 5.4 rng node and enable the hall cover input.
  DTB="$ST/android-r02.dtb"
  RNG=/soc/rng@10d3000
  if fdtget "$DTB" "$RNG" reg >/dev/null 2>&1; then
    GEM=$(fdtget -tx "$DTB" /soc/interconnect@9100000 phandle 2>/dev/null || true)
    CN2=$(fdtget -tx "$DTB" /soc/interconnect@1500000 phandle 2>/dev/null || true)
    RPMH=$(fdtget -tx "$DTB" /soc/rsc@18200000/drv@2/qcom,rpmhclk phandle 2>/dev/null || true)
    if [ -n "$GEM" ] && [ -n "$CN2" ] && [ -n "$RPMH" ]; then
      fdtput -t s "$DTB" "$RNG" compatible qcom,msm-rng
      fdtput -t x "$DTB" "$RNG" qcom,no-qrng-config
      fdtput -t s "$DTB" "$RNG" interconnect-names data_path
      fdtput -t x "$DTB" "$RNG" interconnects 0x$GEM 0x2 0x$CN2 0x20f
      fdtput -t s "$DTB" "$RNG" clock-names km_clk_src
      fdtput -t x "$DTB" "$RNG" clocks 0x$RPMH 0x18
      log "dt: $RNG = qcom,msm-rng (hardware RNG)"
    else
      log "WARNING: QRNG provider phandles missing; DT fix skipped"
    fi
  else
    log "WARNING: no $RNG node; QRNG DT fix skipped"
  fi
  HALL=/soc/hall_keys
  if fdtget "$DTB" "$HALL/hall" linux,code >/dev/null 2>&1; then
    fdtput -t s "$DTB" "$HALL" status okay
    fdtput -t s "$DTB" "$HALL" label hall
    fdtput -t x "$DTB" "$HALL/hall" linux,code 0
    log "dt: $HALL enabled (hall cover, SW_LID)"
  else
    log "WARNING: no $HALL/hall node; hall DT fix skipped"
  fi
  # ARGOS DDR vote needs the 5.4 table path on the argos node (sec_argos.ko of_icc_get).
  ARGOS=/soc/argos
  if fdtget "$DTB" "$ARGOS" compatible >/dev/null 2>&1; then
    GEMP=$(fdtget -t s "$DTB" /__symbols__ gem_noc 2>/dev/null || true)
    MCP=$(fdtget -t s "$DTB" /__symbols__ mc_virt 2>/dev/null || true)
    if [ -n "$GEMP" ] && [ -n "$MCP" ]; then
      GEM=$(fdtget -tx "$DTB" "$GEMP" phandle 2>/dev/null || true)
      MC=$(fdtget -tx "$DTB" "$MCP" phandle 2>/dev/null || true)
      if [ -n "$GEM" ] && [ -n "$MC" ]; then
        fdtput -t x "$DTB" "$ARGOS" interconnects 0x$GEM 2 0x$MC 512
        log "dt: $ARGOS interconnects = gem_noc 2 -> mc_virt 512 (ARGOS DDR vote)"
      fi
    fi
  fi

  mv "$ST/check-dt.sh.orig" "$WORK_DIR/drivers612/boarddt/check-dt.sh"
  log "android-r02.dtb built ($(stat -c %s "$ST/android-r02.dtb") bytes)"
  if [ "$VARIANT" = "6.18-ack" ]; then
    run_logged "bsp618/android/mkdtb-618.sh" "$LOGS_DIR/mkdtb-618.log" \
      bsp618/android/mkdtb-618.sh "$ST/android-r02.dtb" "$ST/android-r02-618.dtb"
    # Remove kexec-only a52ram reservation for real boot (same as drivers612/realboot/build-realboot.sh)
    fdtput -r "$ST/android-r02-618.dtb" /reserved-memory/a52ram@f0be0000 2>/dev/null || true
    cp "$ST/android-r02-618.dtb" "$PARTS_OUT/vendor_boot.dtb"
  else
    cp "$ST/android-r02.dtb" "$PARTS_OUT/vendor_boot.dtb"
  fi
else
  log "WARNING: no ROM dtbo.img provided; falling back to base yupik.dtb (board overlays NOT applied)"
  cp "$WORK_DIR/bsp612/out/dist/dtb/yupik.dtb" "$PARTS_OUT/vendor_boot.dtb"
fi

# ---------------------------------------------------------------- 3. vendor-cmdline.txt
log "generating vendor-cmdline.txt"
if [ "$VARIANT" = "6.18-ack" ]; then
  GATE="androidboot.a52sxq.k618vb=1"
  EXTRA="sched_proxy_exec=0"
else
  GATE="androidboot.a52sxq.k612vb=1"
  EXTRA=""
fi
VC="console=null androidboot.hardware=qcom androidboot.memcg=1 androidboot.usbcontroller=a600000.dwc3 loop.max_part=7 firmware_class.path=/vendor/firmware_mnt/image,/vendor/firmware-modem/image iptable_raw.raw_before_defrag=1 ip6table_raw.raw_before_defrag=1 printk.devkmsg=on clk_ignore_unused pd_ignore_unused regulator_ignore_unused $GATE fw_devlink.sync_state=timeout deferred_probe_timeout=30 androidboot.first_stage_console=2"
[ -n "$EXTRA" ] && VC="$VC $EXTRA"
printf '%s\n' "$VC" > "$PARTS_OUT/vendor-cmdline.txt"

# ---------------------------------------------------------------- 4. vendor-ramdisk-a52.cpio.lz4
log "building vendor-ramdisk-a52.cpio.lz4 for $KREL"
RD="$ST/rd"
LM="$RD/lib/modules"
mkdir -p "$LM"

# Blocked test/dangerous modules (never shipped in real boot)
BLOCK_RE='^(testguard|hhwdt|seaprobe|a52susp|a52_modem_guard|qcom-dload-mode|gh_virt_wdt|qcom_wdt_core|tz_log_dlkm|phy-msm-ssusb-qmp)\.ko$'

# Build an index of all built .ko files (dist GKI/soc-repo first, then OOT driver trees)
# camera/deps holds build-only stand-ins: its ioncompat.ko expects the generic system heaps
# (the 6.18 config has only qcom_dma_heaps names) and has a different ion_alloc CRC, and its
# sm5714-fled-stub is not loaded. Skip them so the loaded modules win: secure/ioncompat/ioncompat.ko
# and power/leds-sm5714-fled.ko.
declare -A KO_MAP=()
index_ko() {
  local root="$1"
  [ -d "$root" ] || return 0
  while IFS= read -r f; do
    local base
    base="$(basename "$f")"
    [[ -n "${KO_MAP[$base]+x}" ]] || KO_MAP["$base"]="$f"
  done < <(find "$root" -type f -name '*.ko' ! -path '*/drivers612/camera/deps/*' | LC_ALL=C sort)
}

index_ko "$DIST_DIR/lib/modules"
if [ "$VARIANT" = "6.18-ack" ]; then
  index_ko "$WORK_DIR/bsp618/src/drivers612"
  index_ko "$WORK_DIR/bsp618/src/samsung612"
  index_ko "$WORK_DIR/bsp618/src/bsp612/soc-repo-staging"
else
  index_ko "$WORK_DIR/drivers612"
  index_ko "$WORK_DIR/samsung612"
  index_ko "$WORK_DIR/bsp612/soc-repo-staging"
fi

# Collect load order:
#   a) first-stage.a52sxq.list (core UFS/USB/PMIC/clocks/cpufreq/sched-walt)
#   b) stage load lists committed in bsp618/android/stage-618/*/load.list
#   c) modem stage load lists in drivers612/modem/stages/*/load.list
LOAD_RAW="$ST/load.raw"
: > "$LOAD_RAW"

if [ -f "$DIST_DIR/first-stage.a52sxq.list" ]; then
  sed -n 's/[[:space:]]*#.*$//; /^[[:space:]]*$/d; p' "$DIST_DIR/first-stage.a52sxq.list" \
    | while read -r entry; do basename "${entry%% *}"; done >> "$LOAD_RAW"
fi

# Stage order matching tested Android boot flow
load_stage() {
  local lf="$WORK_DIR/bsp618/android/stage-618/$1/load.list"
  [ -f "$lf" ] || return 0
  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line%%&*}"
    tok="$(echo "$line" | awk '{print $1}')"
    [ -n "$tok" ] || continue
    # Strip optional NN- numeric sorting prefix (e.g. 01-foo.ko -> foo.ko)
    tok="$(echo "$tok" | sed -E 's/^[0-9]+-//')"
    [[ "$tok" == *.ko ]] || continue
    echo "$tok" >> "$LOAD_RAW"
  done < "$lf"
}
for s in debug secure display kgsl kgsl2 dcvs video cpufreq i2c nfc touch fingerprint \
         power powerpd vibrator camera dsp wlanb; do
  load_stage "$s"
done
# bt_fm_slim needs btpower (last module of wlanb) and must load before audio/machine_dlkm;
# snd-usb-audio-qmi also loads after wlanb and before audio.
load_stage btslim
load_stage usbaudio
for s in audio wlan; do
  load_stage "$s"
done

for mdir in modem radio; do
  if [ "$VARIANT" = "6.18-ack" ] && [ -f "$WORK_DIR/drivers612/modem/stages/$mdir/resolved-kernelonly-618.list" ]; then
    lf="$WORK_DIR/drivers612/modem/stages/$mdir/resolved-kernelonly-618.list"
  elif [ -f "$WORK_DIR/drivers612/modem/stages/$mdir/resolved-kernelonly.list" ]; then
    lf="$WORK_DIR/drivers612/modem/stages/$mdir/resolved-kernelonly.list"
  else
    lf="$WORK_DIR/drivers612/modem/stages/$mdir/load.list"
  fi
  [ -f "$lf" ] || continue
  while IFS= read -r line; do
    line="${line%%#*}"
    tok="$(echo "$line" | awk '{print $1}')"
    [ -n "$tok" ] || continue
    [[ "$tok" == *.ko ]] || continue
    echo "$tok" >> "$LOAD_RAW"
  done < "$lf"
done

# Include sdhci/cqhci/eud/phy-generic, dspboot, LPM, sensors factory, bwcompat, USB gadget
# functions, USB ethernet, thermal cooling, and SoC sleep/QRNG modules. BT SLIMbus and USB
# audio are loaded in the stage order above (after wlanb, before audio).
for extra in \
  eud.ko phy-generic.ko qcom-cpufreq-hw.ko cqhci.ko sdhci-msm.ko \
  a52sxq_dsp_boot.ko qcom_lpm.ko adsp_factory_dlkm.ko a52sxq_bwcompat.ko a52sxq_volkey.ko \
  qcom_stats.ko qrng_dlkm.ko \
  cpufreq_limit.ko sec_argos.ko \
  i2c-algo-bit.ko i2c-gpio.ko sx9360.ko \
  usb_f_cdev.ko usb_f_ccid.ko usb_f_qdss.ko \
  mii.ko usbnet.ko cdc_ether.ko cdc_ncm.ko r8152.ko asix.ko ax88179_178a.ko \
  thermal_pause.ko cpu_hotplug.ko qti_cpufreq_cdev.ko cpu_voltage_cooling.ko \
  qti_devfreq_cdev.ko qcom-spmi-temp-alarm.ko bcl_pmic5.ko qti_qmi_cdev.ko \
  qti_qmi_sensor.ko qcom-spmi-adc-tm5.ko
do
  echo "$extra" >> "$LOAD_RAW"
done

# Deduplicate preserving order, copy found .ko files, drop blocked modules
MISSING=0
COPIED=0
: > "$LM/modules.load"
declare -A SEEN=()
while IFS= read -r ko; do
  [ -n "$ko" ] || continue
  [[ "$ko" =~ $BLOCK_RE ]] && continue
  [[ -n "${SEEN[$ko]+x}" ]] && continue
  SEEN["$ko"]=1
  if [ -n "${KO_MAP[$ko]+x}" ]; then
    cp -f "${KO_MAP[$ko]}" "$LM/$ko"
    echo "$ko" >> "$LM/modules.load"
    COPIED=$((COPIED + 1))
  else
    echo "missing: $ko" >> "$LOGS_DIR/ramdisk-missing.log"
    MISSING=$((MISSING + 1))
  fi
done < "$LOAD_RAW"

cp "$LM/modules.load" "$LM/modules.load.recovery"
: > "$LM/modules.options"

# Strip debug info + .BTF/.BTF.base from every UNSIGNED module (exact same approach as
# drivers612/realboot/build-realboot.sh STRIP_BTF=1). Without this, OOT .ko files keep full
# DWARF debug sections and vendor-ramdisk-a52.cpio.lz4 balloons to ~200 MiB (won't fit on
# GitHub or the phone's 96 MiB vendor_boot partition).
STRIP_BIN=""
OBJCOPY_BIN=""
for tc in clang-r547379 clang-r596125; do
  if [ -x "${ANDROID_TREE:-}/prebuilts/clang/host/linux-x86/$tc/bin/llvm-strip" ]; then
    STRIP_BIN="${ANDROID_TREE}/prebuilts/clang/host/linux-x86/$tc/bin/llvm-strip"
    OBJCOPY_BIN="${ANDROID_TREE}/prebuilts/clang/host/linux-x86/$tc/bin/llvm-objcopy"
    break
  fi
done
[ -n "$STRIP_BIN" ] || STRIP_BIN="$(command -v llvm-strip || command -v strip || true)"
[ -n "$OBJCOPY_BIN" ] || OBJCOPY_BIN="$(command -v llvm-objcopy || command -v objcopy || true)"

BEFORE_MB=$(( $(du -sb "$LM" | cut -f1) / 1048576 ))
STRIPPED_CNT=0
if [ -n "$STRIP_BIN" ]; then
  for k in "$LM"/*.ko; do
    [ -f "$k" ] || continue
    # Never edit signed GKI modules (would invalidate their appended signature)
    if tail -c 28 "$k" | grep -q 'Module signature appended'; then
      continue
    fi
    "$STRIP_BIN" --strip-debug "$k" 2>/dev/null || true
    if [ -n "$OBJCOPY_BIN" ]; then
      "$OBJCOPY_BIN" --remove-section=.BTF --remove-section=.BTF.base "$k" "$k.nobtf" 2>/dev/null && mv "$k.nobtf" "$k" || rm -f "$k.nobtf"
    fi
    STRIPPED_CNT=$((STRIPPED_CNT + 1))
  done
fi
AFTER_MB=$(( $(du -sb "$LM" | cut -f1) / 1048576 ))
log "stripped $STRIPPED_CNT unsigned modules: ${BEFORE_MB} MiB -> ${AFTER_MB} MiB"

# Android 17 BPF loader version override (required in vendor_boot ramdisk to avoid netd1shot reboot).
# Comment MUST contain "drivers612/realboot" so a52boot's is_a52_cpio() marker check accepts it.
KVER_BASE="$(printf '%s' "$KREL" | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+).*/\1/')"
[ -n "$KVER_BASE" ] || KVER_BASE="6.12.97"
: > "$RD/force_debuggable"
printf '# drivers612/realboot: loaded by init after all build.prop files (unlocked bootloader only)\nro.bpf.kver_override=%s\n' "$KVER_BASE" > "$RD/adb_debug.prop"
log "ramdisk modules: $COPIED copied, $MISSING not found (ro.bpf.kver_override=$KVER_BASE)"
[ "$COPIED" -gt 0 ] || { echo "ERROR: 0 modules copied into vendor ramdisk!" >&2; exit 1; }

# Run depmod in a temp staging root so modules.dep/alias/softdep use flat /lib/modules paths
DEP_ROOT="$ST/deproot"
mkdir -p "$DEP_ROOT/lib/modules/$KREL"
cp "$LM"/*.ko "$DEP_ROOT/lib/modules/$KREL/"
if [ -f "$SYS_MAP" ]; then
  depmod -b "$DEP_ROOT" -F "$SYS_MAP" -e "$KREL" > "$LOGS_DIR/ramdisk-depmod.log" 2>&1 || true
else
  depmod -b "$DEP_ROOT" "$KREL" > "$LOGS_DIR/ramdisk-depmod.log" 2>&1 || true
fi
for f in modules.dep modules.alias modules.softdep; do
  if [ -f "$DEP_ROOT/lib/modules/$KREL/$f" ]; then
    cp "$DEP_ROOT/lib/modules/$KREL/$f" "$LM/$f"
  else
    : > "$LM/$f"
  fi
done

# Pack as reproducible Android-compatible LZ4 legacy stream + 4-byte EOF marker
# (prevents unlz4 decoding failure when the ROM boot.img ramdisk is gzip instead of lz4 legacy).
find "$RD" -exec touch -h -d @0 {} +
(
  cd "$RD"
  find . -mindepth 1 | LC_ALL=C sort | cpio -o -H newc -R 0:0 --reproducible --quiet
) | lz4 -l -12 --favor-decSpeed -q > "$PARTS_OUT/vendor-ramdisk-a52.cpio.lz4"
printf '\0\0\0\0' >> "$PARTS_OUT/vendor-ramdisk-a52.cpio.lz4"

# Sanity checks & GitHub file size limit guard (< 95 MiB)
for f in vendor_boot.dtb vendor-cmdline.txt vendor-ramdisk-a52.cpio.lz4 dtbo.raw; do
  [ -s "$PARTS_OUT/$f" ] || { echo "ERROR: generated $f is missing or empty" >&2; exit 1; }
  sz="$(stat -c %s "$PARTS_OUT/$f")"
  log "  $f: $sz bytes"
  if [ "$sz" -ge 99614720 ]; then
    echo "ERROR: $f exceeds 95 MiB GitHub limit ($sz bytes)" >&2
    if [ "$f" = "vendor-ramdisk-a52.cpio.lz4" ]; then
      echo "Top 10 largest modules in ramdisk:" >&2
      ls -lhS "$LM"/*.ko | head -n 10 >&2 || true
    fi
    exit 1
  fi
done

log "done generating all 4 parts"
