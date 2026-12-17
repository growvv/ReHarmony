#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

CLT_ROOT="${CLT_ROOT:-${DEVECO_CLI_CLT_PATH:-/harmonyos/toolchains/command-line-tools}}"
IMG_ROOT="${IMG_ROOT:-/harmonyos/emulator/images}"
EMU_SRC="${EMU_SRC:-$CLT_ROOT/emulator}"
HDC_SRC="${HDC_SRC:-$CLT_ROOT/sdk/default/openharmony/toolchains}"

IMAGE_PREFIX="${IMAGE_PREFIX:-reharmony}"
APT_MIRROR="${APT_MIRROR:-mirrors.tuna.tsinghua.edu.cn}"
TARGET="${1:-runtime}"

STAGE="$REPO_DIR/_stage"
cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT

stage_common() {
  rm -rf "$STAGE"
  mkdir -p "$STAGE/emulator" "$STAGE/hdc"
  # Copy stripped emulator runtime (excludes 17MB emulator-crash-service & translations)
  # Copy Emulator with 0755 directly (no hardlink chmod side-effect, no Docker copy-up bloat)
  install -m 755 "$EMU_SRC/Emulator" "$STAGE/emulator/Emulator"
  for item in emulator.json sdk-pkg.json sensorList.json url.ini \
              lib pc-bios plugins properties agreement; do
    cp -al "$EMU_SRC/$item" "$STAGE/emulator/" 2>/dev/null || cp -a "$EMU_SRC/$item" "$STAGE/emulator/"
  done
  for so in "$EMU_SRC"/lib*.so*; do
    [ -e "$so" ] || continue
    base=$(basename "$so")
    # Skip duplicate libz copies (replaced by symlinks below)
    if [ "$base" = "libz.so" ] || [ "$base" = "libz.so.1" ]; then
      continue
    fi
    cp -al "$so" "$STAGE/emulator/" 2>/dev/null || cp -a "$so" "$STAGE/emulator/"
  done
  ln -sf libz.so.1.3.2 "$STAGE/emulator/libz.so.1"
  ln -sf libz.so.1.3.2 "$STAGE/emulator/libz.so"
  install -m 755 "$HDC_SRC/hdc" "$STAGE/hdc/hdc"
  cp -al "$HDC_SRC/libusb_shared.so" "$STAGE/hdc/" 2>/dev/null || cp -a "$HDC_SRC/libusb_shared.so" "$STAGE/hdc/"
}

stage_images() {
  mkdir -p "$STAGE/images/system-image/HarmonyOS-7.0.0"
  cp -al "$IMG_ROOT/system-image/HarmonyOS-7.0.0/phone_all_x86" \
    "$STAGE/images/system-image/HarmonyOS-7.0.0/" 2>/dev/null || \
    cp -a "$IMG_ROOT/system-image/HarmonyOS-7.0.0/phone_all_x86" \
    "$STAGE/images/system-image/HarmonyOS-7.0.0/"
}

build_runtime() {
  echo "=== Staging stripped emulator runtime + hdc ==="
  stage_common
  echo "Staged size: $(du -sh "$STAGE" | cut -f1)"
  echo "=== Building ${IMAGE_PREFIX}:runtime ==="
  DOCKER_BUILDKIT=0 docker build \
    --target runtime \
    --build-arg "APT_MIRROR=$APT_MIRROR" \
    -t "${IMAGE_PREFIX}:runtime" \
    "$REPO_DIR"
}

build_full() {
  echo "=== Staging runtime + HarmonyOS 7.0.0 system image ==="
  stage_common
  stage_images
  echo "Staged size: $(du -sh "$STAGE" | cut -f1)"
  echo "=== Building ${IMAGE_PREFIX}:7.0.0 (self-contained full image) ==="
  DOCKER_BUILDKIT=0 docker build \
    --target full \
    --build-arg "APT_MIRROR=$APT_MIRROR" \
    -t "${IMAGE_PREFIX}:7.0.0" \
    -t "${IMAGE_PREFIX}:latest" \
    "$REPO_DIR"
}

case "$TARGET" in
  runtime)
    build_runtime
    ;;
  full)
    build_full
    ;;
  all)
    build_runtime
    build_full
    ;;
  *)
    echo "Usage: $0 [runtime|full|all]" >&2
    exit 2
    ;;
esac

docker images --format "table {{.Repository}}:{{.Tag}}\t{{.ID}}\t{{.Size}}" | grep -E "^${IMAGE_PREFIX}:|REPOSITORY"
