#!/usr/bin/env bash
# ReHarmony Host Lifecycle & Pool Manager
# Manages isolated HarmonyOS 7.0.0 KVM Docker containers with:
#   - Read-only shared system image mount (or full image)
#   - Per-instance CoW data directories
#   - Golden snapshot creation, instant QCOW2 CoW cloning & instant reset
#   - Batch-staggered pool startup with hdc + uitest readiness gate (reusing start-pool.sh pattern)
set -euo pipefail

IMAGE="${REHARMONY_IMAGE:-rognn/reharmony:7.0.0}"
IMAGES_HOST_DIR="${REHARMONY_IMAGES_DIR:-${HOME}/harmonyos/emulator/images}"
DATA_ROOT="${REHARMONY_DATA_ROOT:-${HOME}/reharmony-data}"
GOLDEN_NAME="${REHARMONY_GOLDEN_NAME:-golden-hm7}"
GPU_MODE="${REHARMONY_GPU_MODE:-auto}"
GPU_INDEX="${REHARMONY_GPU_INDEX:-0}"
MEMORY_GB="${REHARMONY_MEMORY_GB:-4}"
CPU_CORES="${REHARMONY_CPU_CORES:-4}"
STORAGE_GB="${REHARMONY_STORAGE_GB:-6}"
HDC_BIN="${HDC_BIN:-$(command -v hdc 2>/dev/null || true)}"
MOUNT_IMAGES="${REHARMONY_MOUNT_IMAGES:-auto}" # auto|1|0
READY_TIMEOUT="${REHARMONY_READY_TIMEOUT:-240}"

mkdir -p "$DATA_ROOT/instances" "$DATA_ROOT/golden"

log() {
  printf '[reharmony-ctl %s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

container_name() {
  echo "reharmony-$1"
}

run_hdc() {
  if [ -x "$HDC_BIN" ]; then
    "$HDC_BIN" "$@"
  else
    # Fallback to hdc inside any running reharmony container
    local c
    c=$(docker ps --filter "name=^reharmony-" --format '{{.Names}}' | head -n 1)
    if [ -n "$c" ]; then
      docker exec "$c" hdc "$@"
    else
      echo "ERROR: No local hdc binary and no running reharmony container" >&2
      return 1
    fi
  fi
}

run_hdc_timeout() {
  local secs="$1"
  shift
  if [ -x "$HDC_BIN" ]; then
    timeout "$secs" "$HDC_BIN" "$@"
  else
    local c
    c=$(docker ps --filter "name=^reharmony-" --format '{{.Names}}' | head -n 1)
    if [ -n "$c" ]; then
      timeout "$secs" docker exec "$c" hdc "$@"
    else
      return 1
    fi
  fi
}

wait_ready() {
  local port="$1"
  local timeout_s="${2:-$READY_TIMEOUT}"
  local target="127.0.0.1:${port}"
  local deadline=$(( $(date +%s) + timeout_s ))
  # Drop any stale host hdc session bound to this port from a prior container
  run_hdc tconn "$target" -remove >/dev/null 2>&1 || true
  while [ "$(date +%s)" -lt "$deadline" ]; do
    run_hdc tconn "$target" >/dev/null 2>&1 || true
    if run_hdc list targets -v 2>/dev/null | grep -q "${target}[[:space:]].*Connected"; then
      run_hdc -t "$target" shell power-shell wakeup >/dev/null 2>&1 || true
      run_hdc -t "$target" shell power-shell setmode 602 >/dev/null 2>&1 || true
      run_hdc -t "$target" shell uitest uiInput swipe 640 2600 640 400 2000 >/dev/null 2>&1 || true
      if run_hdc_timeout 25 -t "$target" shell uitest dumpLayout -p "/data/local/tmp/ready_${port}.json" 2>&1 | grep -q "DumpLayout saved"; then
        log "READY ${target} (hdc + uitest verified)"
        return 0
      fi
    else
      # Reset stale Offline entry so next tconn cleanly reconnects
      run_hdc tconn "$target" -remove >/dev/null 2>&1 || true
    fi
    sleep 2
  done
  log "TIMEOUT waiting for ${target}"
  return 1
}

start_instance() {
  local name="$1"
  local port="$2"
  local boot_mode="${3:-auto}"
  local golden_opt="${4:-}"
  local cname
  cname=$(container_name "$name")

  docker rm -f "$cname" >/dev/null 2>&1 || true
  mkdir -p "$DATA_ROOT/instances"

  local kvm_gid
  kvm_gid=$(stat -c %g /dev/kvm 2>/dev/null || echo 109)

  local args=(
    run -d
    --name "$cname"
    --user "$(id -u):$(id -g)"
    --group-add "$kvm_gid"
    --device /dev/kvm
    --shm-size 1g
    -p "127.0.0.1:${port}:10000"
    -e "INSTANCE_NAME=$name"
    -e "HDC_PORT=10000"
    -e "INTERNAL_HDC_PORT=10001"
    -e "MEMORY_GB=$MEMORY_GB"
    -e "CPU_CORES=$CPU_CORES"
    -e "STORAGE_GB=$STORAGE_GB"
    -e "BOOT_MODE=$boot_mode"
    -e "HOT_BOOT=true"
    -e "REHARMONY_GPU_MODE=$GPU_MODE"
    -e "REHARMONY_GPU_INDEX=$GPU_INDEX"
    -v "$DATA_ROOT/instances:/data/instances"
  )

  # Mount shared read-only system images when using runtime image
  if [ "$MOUNT_IMAGES" = "1" ] || { [ "$MOUNT_IMAGES" = "auto" ] && [[ "$IMAGE" == *":runtime"* ]]; }; then
    args+=(-v "$IMAGES_HOST_DIR:/opt/reharmony/images:ro")
  fi

  # Mount golden directory read-only if specified
  if [ -n "$golden_opt" ] && [ -d "$golden_opt" ]; then
    args+=(-v "$golden_opt:/golden:ro" -e "GOLDEN_DIR=/golden")
  elif [ -d "$DATA_ROOT/golden/$GOLDEN_NAME" ]; then
    args+=(-v "$DATA_ROOT/golden/$GOLDEN_NAME:/golden:ro")
  fi

  # Attach NVIDIA GPU when mode is nvidia or auto (and nvidia runtime exists)
  if [ "$GPU_MODE" = "nvidia" ] || { [ "$GPU_MODE" = "auto" ] && docker info 2>/dev/null | grep -q "nvidia"; }; then
    args+=(--gpus "device=${GPU_INDEX}" -e "NVIDIA_DRIVER_CAPABILITIES=graphics,utility,compute")
  fi
  if [ "$GPU_MODE" = "gbm" ] && [ -e /dev/dri/renderD128 ]; then
    args+=(--device /dev/dri/renderD128)
  fi

  log "Starting container $cname (image=$IMAGE, port=$port, gpu=$GPU_MODE, mem=${MEMORY_GB}G, boot=$boot_mode)"
  docker "${args[@]}" "$IMAGE" >/dev/null
}

stop_instance() {
  local name="$1"
  local fast="${2:-0}"
  local cname
  cname=$(container_name "$name")
  if ! docker ps -a --format '{{.Names}}' | grep -qx "$cname"; then
    log "Container $cname does not exist"
    return 0
  fi
  if [ "$fast" = "1" ]; then
    log "Fast-stopping $cname (no snapshot save)..."
    docker rm -f "$cname" >/dev/null 2>&1 || true
  else
    log "Gracefully stopping $cname (allowing Quick Boot snapshot save)..."
    docker stop -t 60 "$cname" >/dev/null 2>&1 || true
    docker rm -f "$cname" >/dev/null 2>&1 || true
  fi
}

create_golden() {
  local port="${1:-10099}"
  local gdir="$DATA_ROOT/golden/$GOLDEN_NAME"
  local tmp_name="$GOLDEN_NAME"
  log "Building pre-warmed golden snapshot template '$GOLDEN_NAME'..."
  rm -rf "$DATA_ROOT/instances/$tmp_name" "$DATA_ROOT/instances/${tmp_name}.ini" "$gdir"
  start_instance "$tmp_name" "$port" "coldboot"
  wait_ready "$port" 300
  # Give guest services a few extra seconds to settle before saving snapshot
  sleep 8
  stop_instance "$tmp_name" 0
  if [ ! -f "$DATA_ROOT/instances/$tmp_name/userdata.img.qcow2" ]; then
    log "ERROR: Golden userdata.img.qcow2 was not created!"
    exit 1
  fi
  mv "$DATA_ROOT/instances/$tmp_name" "$gdir"
  rm -f "$DATA_ROOT/instances/${tmp_name}.ini"
  # Protect golden userdata backing file as read-only so chained CoW clones cannot corrupt it
  chmod a-w "$gdir/userdata.img.qcow2"
  log "Golden template saved to $gdir:"
  ls -lh "$gdir" >&2
}

clone_instance() {
  local dst="$1"
  local src_dir="${2:-$DATA_ROOT/golden/$GOLDEN_NAME}"
  local dst_dir="$DATA_ROOT/instances/$dst"
  if [ ! -d "$src_dir" ] || [ ! -f "$src_dir/userdata.img.qcow2" ]; then
    log "ERROR: Golden source not found at $src_dir. Run '$0 golden' first."
    exit 1
  fi
  local t0 t1
  t0=$(date +%s%3N)
  rm -rf "$dst_dir" "$DATA_ROOT/instances/${dst}.ini"
  mkdir -p "$dst_dir/Log"
  for f in config.ini hardware-qemu.ini huawei-settings.cfg Camera.properties; do
    [ -f "$src_dir/$f" ] && cp -a "$src_dir/$f" "$dst_dir/$f"
  done
  local new_uuid
  new_uuid=$(cat /proc/sys/kernel/random/uuid)
  cat >"$DATA_ROOT/instances/${dst}.ini" <<EOF
hvd.ini.encoding=UTF-8
path=/data/instances/$dst
EOF
  sed -i \
    -e "s|^name=.*|name=$dst|" \
    -e "s|^uuid=.*|uuid=$new_uuid|" \
    -e "s|^instancePath=.*|instancePath=/data/instances/$dst|" \
    "$dst_dir/config.ini"
  [ -f "$dst_dir/hardware-qemu.ini" ] && sed -i \
    -e "s|^hvd.id=.*|hvd.id=$dst|" \
    -e "s|^hvd.name=.*|hvd.name=$dst|" \
    "$dst_dir/hardware-qemu.ini"
  [ -f "$dst_dir/huawei-settings.cfg" ] && sed -i "s|^uniqueId=.*|uniqueId=$new_uuid|" "$dst_dir/huawei-settings.cfg"

  local sys_dir="/opt/reharmony/images/system-image/HarmonyOS-7.0.0/phone_all_x86"
  local host_sys_dir="$IMAGES_HOST_DIR/system-image/HarmonyOS-7.0.0/phone_all_x86"
  local sz_sys sz_sp sz_ven sz_cache sz_ud
  sz_sys=$(stat -c %s "$host_sys_dir/system.img" 2>/dev/null || echo 3670016000)
  sz_sp=$(stat -c %s "$host_sys_dir/sys_prod.img" 2>/dev/null || echo 838860800)
  sz_ven=$(stat -c %s "$host_sys_dir/vendor.img" 2>/dev/null || echo 209715200)
  sz_ud=$(qemu-img info --output=json "$src_dir/userdata.img.qcow2" 2>/dev/null | sed -n 's/.*"virtual-size": *\([0-9]*\).*/\1/p' | head -n 1)
  sz_ud="${sz_ud:-6442450944}"

  qemu-img create -q -f qcow2 -F raw -b "$sys_dir/system.img" -u "$dst_dir/system.img.qcow2" "$sz_sys"
  qemu-img create -q -f qcow2 -F raw -b "$sys_dir/sys_prod.img" -u "$dst_dir/sys_prod.img.qcow2" "$sz_sp"
  qemu-img create -q -f qcow2 -F raw -b "$sys_dir/vendor.img" -u "$dst_dir/vendor.img.qcow2" "$sz_ven"
  if [ -f "$src_dir/cache.img" ]; then
    sz_cache=$(stat -c %s "$src_dir/cache.img" 2>/dev/null || echo 69206016)
    cp --sparse=always --reflink=auto "$src_dir/cache.img" "$dst_dir/cache.img"
    qemu-img create -q -f qcow2 -F raw -b "/data/instances/$dst/cache.img" -u "$dst_dir/cache.img.qcow2" "$sz_cache"
  fi
  # Chained QCOW2 backing file referencing container-visible /golden/userdata.img.qcow2
  qemu-img create -q -f qcow2 -F qcow2 -b "/golden/userdata.img.qcow2" -u "$dst_dir/userdata.img.qcow2" "$sz_ud"
  if [ -f "$src_dir/ram.bin" ] && [ "${CLONE_RAM_SNAPSHOT:-1}" = "1" ]; then
    cp --reflink=auto "$src_dir/ram.bin" "$dst_dir/ram.bin"
  fi
  t1=$(date +%s%3N)
  log "Cloned '$dst' from $src_dir in $((t1 - t0)) ms (disk usage: $(du -sh "$dst_dir" | cut -f1))"
}

reset_instance() {
  local name="$1"
  local port="${2:-}"
  stop_instance "$name" 1
  if [ -d "$DATA_ROOT/golden/$GOLDEN_NAME" ]; then
    clone_instance "$name" "$DATA_ROOT/golden/$GOLDEN_NAME"
  else
    rm -rf "$DATA_ROOT/instances/$name" "$DATA_ROOT/instances/${name}.ini"
  fi
  if [ -n "$port" ]; then
    start_instance "$name" "$port" "auto" "$DATA_ROOT/golden/$GOLDEN_NAME"
  fi
}

pool_up() {
  local count="${1:-3}"
  local base_port="${2:-10021}"
  local stagger="${POOL_STAGGER:-5}"
  for i in $(seq 1 "$count"); do
    local name="pool$(printf '%02d' "$i")"
    local port=$(( base_port + i - 1 ))
    if [ ! -d "$DATA_ROOT/instances/$name" ] && [ -d "$DATA_ROOT/golden/$GOLDEN_NAME" ]; then
      clone_instance "$name" "$DATA_ROOT/golden/$GOLDEN_NAME"
    fi
    start_instance "$name" "$port" "auto" "$DATA_ROOT/golden/$GOLDEN_NAME"
    sleep "$stagger"
  done
  for i in $(seq 1 "$count"); do
    local port=$(( base_port + i - 1 ))
    wait_ready "$port" "$READY_TIMEOUT"
  done
}

pool_down() {
  local fast="${1:-1}"
  for c in $(docker ps -a --filter "name=^reharmony-pool" --format '{{.Names}}'); do
    local n="${c#reharmony-}"
    stop_instance "$n" "$fast"
  done
}

cmd="${1:-help}"
shift || true
case "$cmd" in
  start)
    start_instance "${1:?name}" "${2:?port}" "${3:-auto}" "${4:-}"
    ;;
  stop)
    stop_instance "${1:?name}" "${2:-0}"
    ;;
  kill)
    stop_instance "${1:?name}" 1
    ;;
  golden)
    create_golden "${1:-10099}"
    ;;
  clone)
    clone_instance "${1:?dst_name}" "${2:-$DATA_ROOT/golden/$GOLDEN_NAME}"
    ;;
  reset)
    reset_instance "${1:?name}" "${2:-}"
    ;;
  wait)
    wait_ready "${1:?port}" "${2:-$READY_TIMEOUT}"
    ;;
  pool-up)
    pool_up "${1:-3}" "${2:-10021}"
    ;;
  pool-down)
    pool_down "${1:-1}"
    ;;
  status)
    docker ps -a --filter "name=^reharmony-" --format "table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}"
    echo "--- KSM ---"
    grep -H . /sys/kernel/mm/ksm/run /sys/kernel/mm/ksm/pages_shared /sys/kernel/mm/ksm/pages_sharing 2>/dev/null || true
    ;;
  *)
    cat <<EOF
Usage: $0 <command> [args...]
Commands:
  start <name> <port> [bootMode] [goldenDir]  Start a HarmonyOS container
  stop  <name> [fast=0|1]                     Gracefully stop (saves snapshot) or fast-kill
  kill  <name>                                Immediate stop without snapshot save
  golden [port]                               Create pre-warmed golden snapshot template
  clone <dst_name> [goldenDir]                Instant QCOW2 CoW clone from golden template
  reset <name> [restart_port]                 Instant reset back to golden template
  wait  <port> [timeout_s]                    Wait until hdc + uitest dumpLayout ready
  pool-up [count=3] [base_port=10021]         Start staggered multi-instance pool
  pool-down [fast=1]                          Stop all pool containers
  status                                      Show containers and host KSM status
EOF
    ;;
esac
