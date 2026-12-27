#!/usr/bin/env bash
# Fetch pinned AOSP clang/clang-tools, Rust toolchains, and lightweight AOSP bootimg host tools
# for the selected galaxy-a52s-kernel CI variant.
set -euo pipefail

VARIANT="${1:?usage: fetch-toolchains.sh <6.12-bsp|6.18-ack|6.12.97-plain|6.12.97-susfs>}"
ANDROID_TREE="${ANDROID_TREE:-$HOME/android}"
HOST_TOOLS_DIR="${HOST_TOOLS_DIR:-$HOME/host-tools}"
PB="${ANDROID_TREE}/prebuilts"

mkdir -p "$PB/clang/host/linux-x86" "$PB/clang-tools/linux-x86" "$HOST_TOOLS_DIR"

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

# Verified AOSP prebuilt archive URLs (HTTP 200 checked 2026-12-27):
CLANG_R547379_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/main/clang-r547379.tar.gz"
CLANG_R596125_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/mirror-goog-main-llvm-toolchain-source/clang-r596125.tar.gz"
# bsp618/build-survey.sh requires libclang from r584948b for bindgen 0.72.0 + rust/
CLANG_R584948B_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/main-kernel-2026/clang-r584948b.tar.gz"
CLANG_TOOLS_URL="https://android.googlesource.com/platform/prebuilts/clang-tools/+archive/refs/heads/main/linux-x86.tar.gz"

# Always need bindgen from AOSP clang-tools
fetch_archive "$CLANG_TOOLS_URL" "$PB/clang-tools/linux-x86" "bin/bindgen"

case "$VARIANT" in
  6.12-bsp|6.12.97-plain|6.12.97-susfs)
    fetch_archive "$CLANG_R547379_URL" "$PB/clang/host/linux-x86/clang-r547379" "bin/clang"
    ensure_rust "1.82.0"
    ;;
  6.18-ack)
    fetch_archive "$CLANG_R596125_URL" "$PB/clang/host/linux-x86/clang-r596125" "bin/clang"
    fetch_archive "$CLANG_R584948B_URL" "$PB/clang/host/linux-x86/clang-r584948b" "lib/libclang.so"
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

echo "[tc] ready for ${VARIANT}"
