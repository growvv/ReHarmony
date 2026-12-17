#!/usr/bin/env bash
set -euo pipefail

# ReHarmony Container Entrypoint
# Runs official HarmonyOS 7.0.0 Emulator headless with KVM acceleration,
# QCOW2 CoW overlays, Quick Boot snapshots, and optional NVIDIA GPU EGL acceleration.

export REHARMONY_ROOT="${REHARMONY_ROOT:-/opt/reharmony}"
export EMU_DIR="$REHARMONY_ROOT/emulator"
export EMU_BIN="$EMU_DIR/Emulator"
export HDC_BIN="$REHARMONY_ROOT/bin/hdc"
export PRELOAD_SO="$REHARMONY_ROOT/lib/reharmony_egl.so"

export INSTANCE_NAME="${INSTANCE_NAME:-hm0}"
export HDC_PORT="${HDC_PORT:-10000}"
export INTERNAL_HDC_PORT="${INTERNAL_HDC_PORT:-10001}"
export IMAGE_ROOT="${IMAGE_ROOT:-$REHARMONY_ROOT/images}"
export INSTANCE_ROOT="${INSTANCE_ROOT:-/data/instances}"
export GOLDEN_DIR="${GOLDEN_DIR:-}"
export OS_VERSION="${OS_VERSION:-HarmonyOS 7.0.0(26.0.0)}"
export DEVICE_TYPE="${DEVICE_TYPE:-phone}"
export MEMORY_GB="${MEMORY_GB:-4}"
export CPU_CORES="${CPU_CORES:-4}"
export STORAGE_GB="${STORAGE_GB:-6}"
export SCREEN_PROFILE="${SCREEN_PROFILE:-}"
export SCREEN_CONFIG="${SCREEN_CONFIG:-}"
export HOT_BOOT="${HOT_BOOT:-true}"
export BOOT_MODE="${BOOT_MODE:-auto}"
export FORCE_RESET="${FORCE_RESET:-0}"
export SAVE_SNAPSHOT_ON_STOP="${SAVE_SNAPSHOT_ON_STOP:-1}"
export AUTO_UNLOCK="${AUTO_UNLOCK:-0}"
export REHARMONY_GPU_MODE="${REHARMONY_GPU_MODE:-auto}"
export REHARMONY_GPU_INDEX="${REHARMONY_GPU_INDEX:-0}"
export EXTRA_EMU_ARGS="${EXTRA_EMU_ARGS:-}"

if [ -z "${HOME:-}" ] || [ "$HOME" = "/" ] || [ ! -w "$HOME" ]; then
  export HOME="/tmp/reharmony-home-$(id -u)"
fi
export LANG="${LANG:-C.UTF-8}"
export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-offscreen}"
umask 000

log() {
  printf '[reharmony %s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

# Support subcommands: `docker run ... reharmony <cmd>`
case "${1:-run}" in
  run|start)
    shift || true
    ;;
  bash|sh|hdc|qemu-img)
    exec "$@"
    ;;
  info)
    echo "ReHarmony Runtime"
    echo "  Emulator: $EMU_BIN"
    echo "  HDC:      $HDC_BIN"
    echo "  Images:   $IMAGE_ROOT"
    "$EMU_BIN" -version 2>&1 || true
    "$HDC_BIN" -v 2>&1 || true
    exit 0
    ;;
  *)
    exec "$@"
    ;;
esac

# 1. Verify KVM hardware acceleration
if [ ! -e /dev/kvm ]; then
  log "ERROR: /dev/kvm not found. Pass --device /dev/kvm to docker run."
  exit 1
fi
if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  log "ERROR: /dev/kvm is not read/write accessible by uid=$(id -u) gid=$(id -g)."
  ls -la /dev/kvm >&2 || true
  exit 1
fi

# 2. Verify read-only shared system image
SYS_IMG_DIR="$IMAGE_ROOT/system-image/HarmonyOS-7.0.0/phone_all_x86"
if [ ! -f "$SYS_IMG_DIR/system.img" ] || [ ! -f "$SYS_IMG_DIR/bzImage" ]; then
  log "ERROR: HarmonyOS 7.0.0 system image not found under $SYS_IMG_DIR"
  log "Mount your shared images volume (-v /path/to/images:$IMAGE_ROOT:ro) or use the full image."
  exit 1
fi

# 3. Configure GPU / Software EGL environment
case "$REHARMONY_GPU_MODE" in
  sw)
    export LIBGL_ALWAYS_SOFTWARE=1
    export MESA_LOADER_DRIVER_OVERRIDE=llvmpipe
    export EGL_PLATFORM=surfaceless
    export __EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json
    log "Graphics mode: software (Mesa llvmpipe)"
    ;;
  nvidia)
    unset LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE __EGL_VENDOR_LIBRARY_FILENAMES || true
    log "Graphics mode: NVIDIA hardware EGL (device index=${REHARMONY_GPU_INDEX})"
    ;;
  gbm)
    unset LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE __EGL_VENDOR_LIBRARY_FILENAMES || true
    log "Graphics mode: DRM/GBM hardware EGL"
    ;;
  auto)
    if [ -e /usr/lib/x86_64-linux-gnu/libEGL_nvidia.so.0 ] || [ -e /dev/nvidiactl ]; then
      unset LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE __EGL_VENDOR_LIBRARY_FILENAMES || true
      log "Graphics mode: auto -> NVIDIA hardware EGL (device index=${REHARMONY_GPU_INDEX})"
    else
      export LIBGL_ALWAYS_SOFTWARE=1
      export MESA_LOADER_DRIVER_OVERRIDE=llvmpipe
      export EGL_PLATFORM=surfaceless
      export __EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json
      log "Graphics mode: auto -> software (Mesa llvmpipe)"
    fi
    ;;
  *)
    log "ERROR: Unknown REHARMONY_GPU_MODE=$REHARMONY_GPU_MODE (use auto|nvidia|gbm|sw)"
    exit 2
    ;;
esac

# 4. Prepare Huawei Emulator config & license acceptance
mkdir -p "$HOME/Library/Caches/Huawei/Emulator26.0" "$INSTANCE_ROOT"
cat >"$HOME/Library/Caches/Huawei/Emulator26.0/.emu_config" <<EOF
HarmonyOS_SDK_Agreement:agree
HarmonyOS_Software_Service_Agreement:agree
imagePath:$IMAGE_ROOT
emuPath:$INSTANCE_ROOT
EOF

INST_DIR="$INSTANCE_ROOT/$INSTANCE_NAME"
INST_INI="$INSTANCE_ROOT/${INSTANCE_NAME}.ini"

# Helper: fast CoW reset/clone from a golden template directory
clone_from_golden() {
  local src="$1"
  local dst="$2"
  local name="$3"
  log "Cloning instance '$name' from golden template $src (CoW)..."
  rm -rf "$dst"
  mkdir -p "$dst/Log"

  # Copy small config files
  for f in config.ini hardware-qemu.ini huawei-settings.cfg Camera.properties; do
    [ -f "$src/$f" ] && cp -a "$src/$f" "$dst/$f"
  done

  # Rewrite instance identity & paths
  local new_uuid
  new_uuid=$(cat /proc/sys/kernel/random/uuid)
  cat >"$INST_INI" <<EOF
hvd.ini.encoding=UTF-8
path=$dst
EOF
  if [ -f "$dst/config.ini" ]; then
    sed -i \
      -e "s|^name=.*|name=$name|" \
      -e "s|^uuid=.*|uuid=$new_uuid|" \
      -e "s|^instancePath=.*|instancePath=$dst|" \
      -e "s|^sdkPath=.*|sdkPath=$REHARMONY_ROOT/sdk|" \
      -e "s|^configPath=.*|configPath=$HOME/Library/Application Support/Huawei/DevEcoStudio26.0|" \
      -e "s|^logPath=.*|logPath=$HOME/Library/Logs/Huawei/DevEcoStudio26.0|" \
      "$dst/config.ini"
  fi
  if [ -f "$dst/hardware-qemu.ini" ]; then
    sed -i \
      -e "s|^hvd.id=.*|hvd.id=$name|" \
      -e "s|^hvd.name=.*|hvd.name=$name|" \
      -e "s|^harmonyos.sdk.root=.*|harmonyos.sdk.root=$REHARMONY_ROOT/sdk|" \
      -e "s|^disk.dataPartition.path=.*|disk.dataPartition.path=$SYS_IMG_DIR/userdata.img|" \
      -e "s|^disk.systemPartition.initPath=.*|disk.systemPartition.initPath=$SYS_IMG_DIR/system.img|" \
      -e "s|^disk.vendorPartition.initPath=.*|disk.vendorPartition.initPath=$SYS_IMG_DIR/vendor.img|" \
      "$dst/hardware-qemu.ini"
  fi
  if [ -f "$dst/huawei-settings.cfg" ]; then
    sed -i "s|^uniqueId=.*|uniqueId=$new_uuid|" "$dst/huawei-settings.cfg"
  fi

  # Create tiny read-only-backed QCOW2 overlays for immutable partitions
  qemu-img create -q -f qcow2 -F raw -b "$SYS_IMG_DIR/system.img" "$dst/system.img.qcow2"
  qemu-img create -q -f qcow2 -F raw -b "$SYS_IMG_DIR/sys_prod.img" "$dst/sys_prod.img.qcow2"
  qemu-img create -q -f qcow2 -F raw -b "$SYS_IMG_DIR/vendor.img" "$dst/vendor.img.qcow2"

  # Cache partition (66 MB sparse raw + qcow2 overlay)
  if [ -f "$src/cache.img" ]; then
    cp --sparse=always --reflink=auto "$src/cache.img" "$dst/cache.img"
    qemu-img create -q -f qcow2 -F raw -b "$dst/cache.img" "$dst/cache.img.qcow2"
  fi

  # Userdata: chained QCOW2 backing file over golden userdata (instant, <200 KB!)
  # Note: if golden snapshot ram.bin exists AND snapshot boot is requested,
  # userdata.img.qcow2 can be chained directly over golden/userdata.img.qcow2!
  if [ -f "$src/userdata.img.qcow2" ]; then
    local golden_ud
    golden_ud=$(readlink -f "$src/userdata.img.qcow2")
    qemu-img create -q -f qcow2 -F qcow2 -b "$golden_ud" "$dst/userdata.img.qcow2"
  fi

  # Quick Boot snapshot RAM image (reflink if FS supports it, else sparse copy)
  if [ -f "$src/ram.bin" ] && [ "${CLONE_RAM_SNAPSHOT:-1}" = "1" ]; then
    cp --reflink=auto "$src/ram.bin" "$dst/ram.bin"
  fi
}

# 5. Create or reset instance
if [ "$FORCE_RESET" = "1" ]; then
  log "FORCE_RESET=1: resetting instance '$INSTANCE_NAME'"
  rm -rf "$INST_DIR" "$INST_INI"
fi

if [ ! -d "$INST_DIR" ] || [ ! -f "$INST_DIR/config.ini" ]; then
  if [ -n "$GOLDEN_DIR" ] && [ -d "$GOLDEN_DIR" ] && [ -f "$GOLDEN_DIR/config.ini" ]; then
    clone_from_golden "$GOLDEN_DIR" "$INST_DIR" "$INSTANCE_NAME"
  else
    log "Creating new HarmonyOS instance '$INSTANCE_NAME' (mem=${MEMORY_GB}G, storage=${STORAGE_GB}G, hotBoot=${HOT_BOOT})..."
    create_args=(
      -create "$INSTANCE_NAME"
      -deviceType "$DEVICE_TYPE"
      -osVersion "$OS_VERSION"
      -instancePath "$INSTANCE_ROOT"
      -imageRoot "$IMAGE_ROOT"
      -memory "$MEMORY_GB"
      -storage "$STORAGE_GB"
      -hotBoot "$HOT_BOOT"
    )
    if [ -n "$SCREEN_CONFIG" ]; then
      create_args+=(-screen "$SCREEN_CONFIG")
    elif [ -n "$SCREEN_PROFILE" ]; then
      create_args+=(-screenProfile "$SCREEN_PROFILE")
    fi
    "$EMU_BIN" "${create_args[@]}"
  fi
fi

# Ensure instance INI exists and paths match current mount
cat >"$INST_INI" <<EOF
hvd.ini.encoding=UTF-8
path=$INST_DIR
EOF

# Apply runtime CPU/RAM/hotBoot overrides to config.ini (if not restoring a mismatched RAM snapshot)
RAM_MB=$(( MEMORY_GB * 1024 ))
sed -i \
  -e "s|^hw.cpu.ncore=.*|hw.cpu.ncore=$CPU_CORES|" \
  -e "s|^hw.ramSize=.*|hw.ramSize=$RAM_MB|" \
  -e "s|^isHotBoot=.*|isHotBoot=$HOT_BOOT|" \
  -e "s|^instancePath=.*|instancePath=$INST_DIR|" \
  "$INST_DIR/config.ini"

# Clean stale lock files from ungraceful kills
rm -f "$INST_DIR"/*.lock "$INST_DIR/emu.pid" 2>/dev/null || true

# Resolve effective boot mode
EFFECTIVE_BOOT_MODE="$BOOT_MODE"
if [ "$EFFECTIVE_BOOT_MODE" = "auto" ]; then
  if [ -f "$INST_DIR/ram.bin" ] && [ "$HOT_BOOT" = "true" ]; then
    EFFECTIVE_BOOT_MODE="snapshot"
  else
    EFFECTIVE_BOOT_MODE="coldboot"
  fi
fi

# 6. Start TCP forwarder ONLY after Emulator opens its loopback HDC port
#    (avoids premature TCP accept+close causing host hdc stale sessions)
SOCAT_PID=""
if [ "$HDC_PORT" != "$INTERNAL_HDC_PORT" ]; then
  (
    hex_port=$(printf '%04X' "$INTERNAL_HDC_PORT")
    while ! grep -q ":${hex_port} 00000000:0000 0A " /proc/net/tcp 2>/dev/null; do
      sleep 0.2
    done
    exec socat "TCP-LISTEN:${HDC_PORT},bind=0.0.0.0,reuseaddr,fork" "TCP:127.0.0.1:${INTERNAL_HDC_PORT}" >/dev/null 2>&1
  ) &
  SOCAT_PID=$!
  log "Armed bridge 0.0.0.0:${HDC_PORT} -> 127.0.0.1:${INTERNAL_HDC_PORT} (waiting for Emulator bind)"
fi

# Optional background auto-unlock helper once guest boots
UNLOCK_PID=""
if [ "$AUTO_UNLOCK" = "1" ]; then
  (
    target="127.0.0.1:${INTERNAL_HDC_PORT}"
    for _ in $(seq 1 90); do
      "$HDC_BIN" tconn "$target" >/dev/null 2>&1 || true
      if "$HDC_BIN" list targets -v 2>/dev/null | grep -q "${target}[[:space:]].*Connected"; then
        "$HDC_BIN" -t "$target" shell power-shell wakeup >/dev/null 2>&1 || true
        "$HDC_BIN" -t "$target" shell power-shell setmode 602 >/dev/null 2>&1 || true
        "$HDC_BIN" -t "$target" shell uitest uiInput swipe 640 2600 640 400 2000 >/dev/null 2>&1 || true
        if timeout 20 "$HDC_BIN" -t "$target" shell uitest dumpLayout -p /data/local/tmp/reharmony_ready.json 2>&1 | grep -q "DumpLayout saved"; then
          log "Instance '$INSTANCE_NAME' is READY (hdc + uitest verified, screen unlocked)."
          break
        fi
      fi
      sleep 3
    done
  ) &
  UNLOCK_PID=$!
fi

# 7. Graceful shutdown handler
EMU_PID=""
cleanup() {
  log "Received shutdown signal; stopping instance '$INSTANCE_NAME' (SAVE_SNAPSHOT_ON_STOP=$SAVE_SNAPSHOT_ON_STOP)..."
  [ -n "$UNLOCK_PID" ] && kill "$UNLOCK_PID" 2>/dev/null || true
  # Close both external TCP bridge and any container-internal hdc daemon so express_bridge
  # has zero dangling client sockets during Quick Boot snapshot save.
  "$HDC_BIN" kill >/dev/null 2>&1 || true
  if [ -n "$SOCAT_PID" ]; then
    pkill -P "$SOCAT_PID" 2>/dev/null || true
    kill "$SOCAT_PID" 2>/dev/null || true
  fi
  sleep 1
  if [ -n "$EMU_PID" ] && kill -0 "$EMU_PID" 2>/dev/null; then
    if [ "$SAVE_SNAPSHOT_ON_STOP" = "1" ]; then
      timeout 60 "$EMU_BIN" -stop "$INSTANCE_NAME" -instancePath "$INSTANCE_ROOT" >/dev/null 2>&1 || true
      # Wait up to 45s for snapshot flush
      for _ in $(seq 1 45); do
        kill -0 "$EMU_PID" 2>/dev/null || break
        sleep 1
      done
    fi
    if kill -0 "$EMU_PID" 2>/dev/null; then
      kill -TERM "$EMU_PID" 2>/dev/null || true
      sleep 3
      kill -KILL "$EMU_PID" 2>/dev/null || true
    fi
  fi
  rm -f "$INST_DIR"/*.lock "$INST_DIR/emu.pid" 2>/dev/null || true
  log "Shutdown complete."
}
trap cleanup SIGTERM SIGINT

# 8. Launch HarmonyOS Emulator headless with reharmony_egl.so
export LD_PRELOAD="$PRELOAD_SO${LD_PRELOAD:+:$LD_PRELOAD}"
EMU_ARGS=(
  -start "$INSTANCE_NAME"
  -noWindow
  -hdcPort "$INTERNAL_HDC_PORT"
  -instancePath "$INSTANCE_ROOT"
  -imageRoot "$IMAGE_ROOT"
  -bootMode "$EFFECTIVE_BOOT_MODE"
)
if [ -n "$EXTRA_EMU_ARGS" ]; then
  # shellcheck disable=SC2206
  EMU_ARGS+=($EXTRA_EMU_ARGS)
fi

log "Launching: Emulator ${EMU_ARGS[*]}"
"$EMU_BIN" "${EMU_ARGS[@]}" &
EMU_PID=$!
wait "$EMU_PID"
rc=$?
[ -n "$UNLOCK_PID" ] && kill "$UNLOCK_PID" 2>/dev/null || true
[ -n "$SOCAT_PID" ] && kill "$SOCAT_PID" 2>/dev/null || true
exit "$rc"
