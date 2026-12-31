#!/usr/bin/env bash
# Fetch pinned AOSP clang/clang-tools, Rust toolchains, and lightweight AOSP bootimg host tools
# for the selected galaxy-a52s-kernel CI variant.
set -euo pipefail

VARIANT="${1:?usage: fetch-toolchains.sh <6.12-bsp|6.18-ack|6.18.70-susfs|6.12.97-plain|6.12.97-susfs>}"
ANDROID_TREE="${ANDROID_TREE:-$HOME/android}"
HOST_TOOLS_DIR="${HOST_TOOLS_DIR:-$HOME/host-tools}"
PB="${ANDROID_TREE}/prebuilts"

mkdir -p "$PB/clang/host/linux-x86" "$PB/clang-tools/linux-x86" "$PB/clang-tools-kernel-2026/linux-x86" "$PB/rust-toolchain/linux-x86" "$HOST_TOOLS_DIR"

fetch_archive() {
  local url="$1" dest="$2" marker="$3"
  if [ -e "$dest/$marker" ]; then
    echo "[tc] have $dest/$marker"
    return 0
  fi
  echo "[tc] downloading $url -> $dest"
  rm -rf "$dest"
  mkdir -p "$dest"
  curl -fsSL "$url" | tar -xz -C "$dest"
  [ -e "$dest/$marker" ] || { echo "[tc] ERROR: missing $dest/$marker after extracting $url" >&2; exit 1; }
}

ensure_rust() {
  local ver="$1"
  if ! command -v rustup >/dev/null 2>&1; then
    echo "[tc] installing rustup"
    curl -fsSL https://sh.rustup.rs | sh -s -- -y --default-toolchain none --profile minimal
  fi
  export PATH="$HOME/.cargo/bin:$PATH"
  if [ ! -x "$HOME/.rustup/toolchains/${ver}-x86_64-unknown-linux-gnu/bin/rustc" ]; then
    echo "[tc] installing rustc ${ver} (+ rust-src)"
    rustup toolchain install "$ver" --profile minimal --component rust-src
  else
    echo "[tc] have rustc ${ver}"
  fi
  rustup target add --toolchain "$ver" aarch64-unknown-linux-musl >/dev/null 2>&1 || true
}

fetch_git_shallow() {
  local url="$1" dest="$2"
  if [ -d "$dest/.git" ]; then
    echo "[tc] have $dest"
    return 0
  fi
  echo "[tc] cloning $url -> $dest"
  git clone --depth 1 "$url" "$dest"
}

# Verified AOSP prebuilt archive URLs (HTTP 200 checked 2026-12-29):
CLANG_R547379_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/main/clang-r547379.tar.gz"
CLANG_R596125_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/mirror-goog-main-llvm-toolchain-source/clang-r596125.tar.gz"
CLANG_TOOLS_URL="https://android.googlesource.com/platform/prebuilts/clang-tools/+archive/refs/heads/main/linux-x86.tar.gz"
# ACK android17-6.18 (6.18.70) needs bindgen >= 0.72.1 for --with-attribute-custom-enum,
# libclang 22, and the Android Rust 1.91.1.p5 toolchain (with -Zomit-crate-disambiguators).
CLANG_TOOLS_KERNEL_2026_URL="https://android.googlesource.com/platform/prebuilts/clang-tools/+archive/refs/heads/main-kernel-2026/linux-x86.tar.gz"
RUST_TOOLCHAIN_1911P5_URL="https://android.googlesource.com/platform/prebuilts/rust-toolchain/linux-x86/+archive/refs/heads/main-kernel-2026/1.91.1.p5.tar.gz"

case "$VARIANT" in
  6.12-bsp|6.12.97-plain|6.12.97-susfs)
    fetch_archive "$CLANG_TOOLS_URL" "$PB/clang-tools/linux-x86" "bin/bindgen"
    fetch_archive "$CLANG_R547379_URL" "$PB/clang/host/linux-x86/clang-r547379" "bin/clang"
    ensure_rust "1.82.0"
    ;;
  6.18-ack|6.18.70-susfs)
    fetch_archive "$CLANG_TOOLS_KERNEL_2026_URL" "$PB/clang-tools-kernel-2026/linux-x86" "bin/bindgen"
    fetch_archive "$CLANG_R596125_URL" "$PB/clang/host/linux-x86/clang-r596125" "bin/clang"
    fetch_archive "$RUST_TOOLCHAIN_1911P5_URL" "$PB/rust-toolchain/linux-x86/1.91.1.p5" "bin/rustc"
    ensure_rust "1.91.1"
    ;;
  *)
    echo "[tc] ERROR: unknown variant '$VARIANT'" >&2
    exit 2
    ;;
esac

# Lightweight AOSP boot image tools (mkbootimg, unpack_bootimg, avbtool, mkdtboimg)
fetch_git_shallow "https://android.googlesource.com/platform/system/tools/mkbootimg" "$HOST_TOOLS_DIR/mkbootimg"
fetch_git_shallow "https://android.googlesource.com/platform/external/avb" "$HOST_TOOLS_DIR/avb"
fetch_git_shallow "https://android.googlesource.com/platform/system/libufdt" "$HOST_TOOLS_DIR/libufdt"

# Build pahole v1.32 (matches CONFIG_PAHOLE_VERSION=132 in release97; Ubuntu 24.04 ships 1.25
# which hits "Reached the limit of per-CPU variables: 4096" on Linux 6.12 BTF generation)
if [ ! -x "$HOST_TOOLS_DIR/pahole/bin/pahole" ]; then
  echo "[tc] building pahole v1.32..."
  PAHOLE_SRC="$(mktemp -d "${TMPDIR:-/tmp}/pahole-src.XXXXXX")"
  PAHOLE_BLD="$(mktemp -d "${TMPDIR:-/tmp}/pahole-bld.XXXXXX")"
  git clone --depth 1 --branch v1.32 --recurse-submodules --shallow-submodules \
    https://github.com/acmel/dwarves.git "$PAHOLE_SRC"
  cmake -S "$PAHOLE_SRC" -B "$PAHOLE_BLD" \
    -DCMAKE_INSTALL_PREFIX="$HOST_TOOLS_DIR/pahole" \
    -DCMAKE_BUILD_TYPE=Release \
    -D__LIB=lib \
    -DBUILD_SHARED_LIBS=OFF
  cmake --build "$PAHOLE_BLD" -j"$(nproc)"
  cmake --install "$PAHOLE_BLD"
  rm -rf "$PAHOLE_SRC" "$PAHOLE_BLD"
fi
export PATH="$HOST_TOOLS_DIR/pahole/bin:$PATH"
echo "[tc] pahole: $(pahole --version)"

echo "[tc] ready for ${VARIANT}"
