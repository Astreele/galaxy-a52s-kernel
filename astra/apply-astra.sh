#!/usr/bin/env bash
# Integrate Astra features into a staged 6.12 or 6.18 kernel source tree:
#   - Droidspaces SYSVIPC kABI patch (001.GKI-6.12-or-above-fix_sysvipc_kabi.patch)
#   - BakaSU v1.0.0 (5a0e8dd6cbfe62690d8060a3c3e98d35fe686eac)
#   - SUSFS v2.4.0:
#       6.12: simonpunk/susfs4ksu, gki-android16-6.12 @ 645cbae074d0c2d13490af771ec35326e399e816
#       6.18: LingLuo17/susfs4ksu, gki-android17-6.18 @ 7d7ca876edd9e11990f739fb72ad0789bc784932
#   - NoMount v2.4.0 (maxsteeel/nomount @ 950d2ca6193d26fcd460e39397c31758e04d06ae)
#   - Astra config fragment (droidspaces + mountify + nomount + bakasu + susfs)
#
# The kernel version is read from <kernel_src_dir>/Makefile.
#
# Usage:
#   astra/apply-astra.sh <kernel_src_dir> [--with-bakasu-susfs]
set -euo pipefail

ASTRA_DIR="$(cd "$(dirname "$0")" && pwd)"
KSRC="${1:?usage: apply-astra.sh <kernel_src_dir> [--with-bakasu-susfs]}"
MODE="${2:---with-bakasu-susfs}"
CACHE_DIR="${ASTRA_CACHE_DIR:-$PWD/astra-deps}"
mkdir -p "$CACHE_DIR"

# Pinned upstream revisions (verified 2026-12-27)
BAKASU_REPO="https://github.com/Baka-SU/BakaSU.git"
BAKASU_SHA="5a0e8dd6cbfe62690d8060a3c3e98d35fe686eac"       # v1.0.0

NOMOUNT_REPO="https://github.com/maxsteeel/nomount.git"
NOMOUNT_SHA="950d2ca6193d26fcd460e39397c31758e04d06ae"      # v2.4.0

[ -d "$KSRC/fs" ] && [ -d "$KSRC/drivers" ] || { echo "[astra] ERROR: $KSRC does not look like a kernel source tree" >&2; exit 1; }

KVERSION="$(sed -n 's/^VERSION = //p' "$KSRC/Makefile" | head -n 1)"
KPATCHLEVEL="$(sed -n 's/^PATCHLEVEL = //p' "$KSRC/Makefile" | head -n 1)"
KVER="${KVERSION}.${KPATCHLEVEL}"

case "$KVER" in
  6.12)
    SUSFS_REPO="https://gitlab.com/simonpunk/susfs4ksu.git"
    SUSFS_BRANCH="gki-android16-6.12"
    SUSFS_SHA="645cbae074d0c2d13490af771ec35326e399e816"        # v2.4.0
    SUSFS_PATCH_NAME="50_add_susfs_in_gki-android16-6.12.patch"
    ;;
  6.18)
    SUSFS_REPO="https://github.com/LingLuo17/susfs4ksu.git"
    SUSFS_BRANCH="gki-android17-6.18"
    SUSFS_SHA="7d7ca876edd9e11990f739fb72ad0789bc784932"        # v2.4.0 (6.18 port)
    SUSFS_PATCH_NAME="50_add_susfs_in_gki-android17-6.18.patch"
    ;;
  *)
    echo "[astra] ERROR: unsupported kernel version '$KVER' (supported: 6.12, 6.18)" >&2
    exit 1
    ;;
esac
echo "[astra] Kernel version: $KVER (SUSFS $SUSFS_BRANCH @ ${SUSFS_SHA:0:12})"

# ------------------------------------------------------------------ 1. Droidspaces SYSVIPC kABI patch
echo "[astra] Applying Droidspaces SYSVIPC kABI patch..."
KABI_PATCH="$ASTRA_DIR/patches/001.GKI-6.12-or-above-fix_sysvipc_kabi.patch"
if grep -q '__kabi_ignored_0' "$KSRC/include/linux/sched.h"; then
  echo "[astra]   SYSVIPC kABI patch already applied."
else
  patch -d "$KSRC" -p1 --batch --forward -f --no-backup-if-mismatch -F 3 < "$KABI_PATCH" || {
    echo "[astra] ERROR: SYSVIPC kABI patch failed to apply" >&2
    exit 1
  }
  grep -q '__kabi_ignored_0' "$KSRC/include/linux/sched.h" || {
    echo "[astra] ERROR: SYSVIPC kABI patch verification failed (missing __kabi_ignored_0 in include/linux/sched.h)" >&2
    exit 1
  }
  echo "[astra]   SYSVIPC kABI patch applied."
fi

# ------------------------------------------------------------------ 1b. Export init_ipc_ns / put_ipc_ns for rust_binder.ko
echo "[astra] Applying ipc_ns export patch (for CONFIG_IPC_NS + rust_binder.ko)..."
IPC_EXP_PATCH="$ASTRA_DIR/patches/002.export-ipc-ns-for-rust-binder.patch"
if grep -q 'EXPORT_SYMBOL_GPL(init_ipc_ns)' "$KSRC/ipc/msgutil.c" && grep -q 'EXPORT_SYMBOL_GPL(put_ipc_ns)' "$KSRC/ipc/namespace.c"; then
  echo "[astra]   ipc_ns export patch already applied."
else
  patch -d "$KSRC" -p1 --batch --forward -f --no-backup-if-mismatch -F 3 < "$IPC_EXP_PATCH" || {
    echo "[astra] ERROR: ipc_ns export patch failed to apply" >&2
    exit 1
  }
  if ! grep -q 'EXPORT_SYMBOL_GPL(init_ipc_ns)' "$KSRC/ipc/msgutil.c" || ! grep -q 'EXPORT_SYMBOL_GPL(put_ipc_ns)' "$KSRC/ipc/namespace.c"; then
    echo "[astra] ERROR: ipc_ns export patch verification failed" >&2
    exit 1
  fi
  echo "[astra]   ipc_ns export patch applied."
fi

# ------------------------------------------------------------------ 2. NoMount v2.4.0
echo "[astra] Integrating NoMount v2.4.0 ($NOMOUNT_SHA)..."
if [ ! -d "$KSRC/NoMount/.git" ]; then
  git clone --depth 1 --branch v2.4.0 "$NOMOUNT_REPO" "$KSRC/NoMount"
fi
git -C "$KSRC/NoMount" checkout -q "$NOMOUNT_SHA"
ln -sfn "../NoMount/kernel/src" "$KSRC/fs/nomount"
if ! grep -q 'fs/nomount/Kconfig' "$KSRC/fs/Kconfig"; then
  # Insert right before the final endmenu so it stays inside the Filesystems menu
  if grep -q '^endmenu$' "$KSRC/fs/Kconfig"; then
    LAST_END="$(grep -n '^endmenu$' "$KSRC/fs/Kconfig" | tail -n 1 | cut -d: -f1)"
    sed -i "${LAST_END}i source \"fs/nomount/Kconfig\"" "$KSRC/fs/Kconfig"
  else
    printf '\nsource "fs/nomount/Kconfig"\n' >> "$KSRC/fs/Kconfig"
  fi
fi
if ! grep -q 'CONFIG_NOMOUNT' "$KSRC/fs/Makefile"; then
  printf '\nobj-$(CONFIG_NOMOUNT) += nomount/\n' >> "$KSRC/fs/Makefile"
fi
echo "[astra]   NoMount v2.4.0 linked at fs/nomount."

# ------------------------------------------------------------------ 3. BakaSU v1.0.0 + SUSFS v2.4.0
if [ "$MODE" = "--with-bakasu-susfs" ]; then
  echo "[astra] Integrating BakaSU v1.0.0 ($BAKASU_SHA)..."
  if [ -e "$KSRC/KernelSU" ] && [ ! -d "$KSRC/KernelSU/.git" ]; then
    echo "[astra] ERROR: unexpected non-git $KSRC/KernelSU exists" >&2
    exit 1
  fi
  if [ ! -d "$KSRC/KernelSU/.git" ]; then
    # Full history so BakaSU Kbuild computes the real rev-list commit count version code
    git clone "$BAKASU_REPO" "$KSRC/KernelSU"
  fi
  git -C "$KSRC/KernelSU" checkout -q "$BAKASU_SHA"
  ln -sfn "../KernelSU/kernel" "$KSRC/drivers/kernelsu"
  [ -f "$KSRC/drivers/kernelsu/Kconfig" ] || { echo "[astra] ERROR: missing drivers/kernelsu/Kconfig" >&2; exit 1; }

  if ! grep -q 'drivers/kernelsu/Kconfig' "$KSRC/drivers/Kconfig"; then
    if grep -q '^endmenu$' "$KSRC/drivers/Kconfig"; then
      LAST_END="$(grep -n '^endmenu$' "$KSRC/drivers/Kconfig" | tail -n 1 | cut -d: -f1)"
      sed -i "${LAST_END}i source \"drivers/kernelsu/Kconfig\"" "$KSRC/drivers/Kconfig"
    else
      printf '\nsource "drivers/kernelsu/Kconfig"\n' >> "$KSRC/drivers/Kconfig"
    fi
  fi
  if ! grep -q 'kernelsu' "$KSRC/drivers/Makefile"; then
    printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KSRC/drivers/Makefile"
  fi

  echo "[astra] Integrating SUSFS v2.4.0 ($SUSFS_BRANCH @ $SUSFS_SHA)..."
  SUSFS_DIR="$CACHE_DIR/susfs4ksu-$KVER"
  if [ ! -d "$SUSFS_DIR/.git" ]; then
    git clone --depth 1 --branch "$SUSFS_BRANCH" "$SUSFS_REPO" "$SUSFS_DIR"
  fi
  if [ "$(git -C "$SUSFS_DIR" rev-parse HEAD)" != "$SUSFS_SHA" ]; then
    git -C "$SUSFS_DIR" fetch --depth 1 origin "$SUSFS_SHA"
    git -C "$SUSFS_DIR" checkout -q "$SUSFS_SHA"
  fi

  cp -f "$SUSFS_DIR/kernel_patches/fs/susfs.c" "$KSRC/fs/susfs.c"
  cp -f "$SUSFS_DIR/kernel_patches/include/linux/susfs.h" "$KSRC/include/linux/susfs.h"
  cp -f "$SUSFS_DIR/kernel_patches/include/linux/susfs_def.h" "$KSRC/include/linux/susfs_def.h"

  SUSFS_PATCH="$SUSFS_DIR/kernel_patches/$SUSFS_PATCH_NAME"
  [ -f "$SUSFS_PATCH" ] || { echo "[astra] ERROR: SUSFS patch not found: $SUSFS_PATCH" >&2; exit 1; }
  if grep -q 'ksu_handle_setresuid' "$KSRC/kernel/sys.c" && grep -q 'susfs_is_priority_uid_filtered' "$KSRC/block/ioprio.c"; then
    echo "[astra]   SUSFS v2.4.0 kernel patch already applied."
  else
    patch -d "$KSRC" -p1 --batch --forward -f --no-backup-if-mismatch -F 3 < "$SUSFS_PATCH" || {
      echo "[astra] ERROR: SUSFS v2.4.0 patch failed to apply cleanly (check rejected hunks above)" >&2
      find "$KSRC" -name '*.rej' -maxdepth 4 -print || true
      exit 1
    }
    if ! grep -q 'ksu_handle_setresuid' "$KSRC/kernel/sys.c" || ! grep -q 'susfs_is_priority_uid_filtered' "$KSRC/block/ioprio.c"; then
      echo "[astra] ERROR: SUSFS v2.4.0 patch verification failed (required hooks missing)" >&2
      exit 1
    fi
    echo "[astra]   SUSFS v2.4.0 kernel patch applied."
  fi

  # Optional RCU-walk safety fix from upstream release97 if it applies cleanly (6.12 only;
  # the 6.18 SUSFS port already carries its own open-redirect walk fix)
  WALK_FIX="$ASTRA_DIR/../patches/oneui-612/release97/sus/0002-susfs-open-redirect-walk.patch"
  if [ "$KVER" = "6.12" ] && [ -f "$WALK_FIX" ]; then
    if patch -d "$KSRC" -p1 --dry-run --batch --forward -f -F 3 < "$WALK_FIX" >/dev/null 2>&1; then
      patch -d "$KSRC" -p1 --batch --forward -f --no-backup-if-mismatch -F 3 < "$WALK_FIX"
      echo "[astra]   Applied 0002-susfs-open-redirect-walk.patch."
    else
      echo "[astra]   Skipped 0002-susfs-open-redirect-walk.patch (already applied or context changed)."
    fi
  fi

  echo "[astra]   SUSFS version in tree: $(grep -m1 'SUSFS_VERSION' "$KSRC/include/linux/susfs.h")"
else
  echo "[astra] Skipping BakaSU/SUSFS (mode=$MODE)."
fi

echo "[astra] Done."
