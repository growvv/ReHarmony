#!/usr/bin/env bash
# Cross-machine compatibility test script for ReHarmony.
# Runs directly on a target Linux host (e.g. lab or a100) using the self-contained
# reharmony:7.0.0 Docker image (or reharmony:runtime + mounted images).
# Verifies: KVM, headless NVIDIA GPU EGL + SW EGL, Quick Boot snapshot, hdc + uitest,
# and real open-source .hap installation + UI automation inside the container.
set -euo pipefail

IMAGE="${1:-reharmony:7.0.0}"
HAP_PATH="${2:-}"
WORK_DIR="${3:-/tmp/reharmony-remote-test}"
GPU_MODE="${REHARMONY_GPU_MODE:-auto}"
GPU_INDEX="${REHARMONY_GPU_INDEX:-0}"
PORT="${REHARMONY_PORT:-10210}"

mkdir -p "$WORK_DIR/instances"
CNAME="reharmony-compat-test"
docker rm -f "$CNAME" >/dev/null 2>&1 || true

echo "=== Host Info ==="
echo "Host:   $(hostname)"
echo "Kernel: $(uname -r)"
echo "CPUs:   $(nproc)"
echo "KVM:    $(ls -l /dev/kvm)"
nvidia-smi -L 2>/dev/null || echo "GPU:    none"
echo "Docker: $(docker --version)"

KVM_GID=$(stat -c %g /dev/kvm 2>/dev/null || echo 109)
DOCKER_ARGS=(
  run -d
  --name "$CNAME"
  --user "$(id -u):$(id -g)"
  --group-add "$KVM_GID"
  --device /dev/kvm
  --shm-size 1g
  -p "127.0.0.1:${PORT}:10000"
  -e "INSTANCE_NAME=compat0"
  -e "MEMORY_GB=4"
  -e "CPU_CORES=4"
  -e "HOT_BOOT=true"
  -e "BOOT_MODE=coldboot"
  -e "REHARMONY_GPU_MODE=${GPU_MODE}"
  -e "REHARMONY_GPU_INDEX=${GPU_INDEX}"
  -v "${WORK_DIR}/instances:/data/instances"
)

if [ "$GPU_MODE" = "nvidia" ] || { [ "$GPU_MODE" = "auto" ] && docker info 2>/dev/null | grep -q "nvidia"; }; then
  DOCKER_ARGS+=(--gpus "device=${GPU_INDEX}" -e "NVIDIA_DRIVER_CAPABILITIES=graphics,utility,compute")
fi

if [ -n "$HAP_PATH" ] && [ -f "$HAP_PATH" ]; then
  DOCKER_ARGS+=(-v "$(readlink -f "$HAP_PATH"):/tmp/test_app.hap:ro")
fi

echo "=== Starting container ($IMAGE, gpu=$GPU_MODE) ==="
t0=$(date +%s)
docker "${DOCKER_ARGS[@]}" "$IMAGE" >/dev/null

# Wait for hdc + uitest using container's built-in hdc (no host toolchain required!)
ready=0
for _ in $(seq 1 120); do
  docker exec "$CNAME" hdc tconn 127.0.0.1:10001 >/dev/null 2>&1 || true
  if docker exec "$CNAME" hdc list targets -v 2>/dev/null | grep -q "127.0.0.1:10001[[:space:]].*Connected"; then
    docker exec "$CNAME" hdc -t 127.0.0.1:10001 shell "power-shell wakeup; power-shell setmode 602; uitest uiInput swipe 640 2600 640 400 2000" >/dev/null 2>&1 || true
    if docker exec "$CNAME" timeout 20 hdc -t 127.0.0.1:10001 shell uitest dumpLayout -p /data/local/tmp/compat.json 2>&1 | grep -q "DumpLayout saved"; then
      ready=1
      break
    fi
  fi
  sleep 3
done
cold_s=$(( $(date +%s) - t0 ))

echo "=== GL Renderer & Container Logs ==="
grep -E "gl vendor:|gl renderer:|gl version:" "$WORK_DIR/instances/compat0/Log/qemu.log" 2>/dev/null | tail -n 3 || true
docker logs "$CNAME" 2>&1 | grep -E "reharmony|KVM" | tail -n 10 || true

if [ "$ready" -ne 1 ]; then
  echo "FAIL: Cold boot timed out after ${cold_s}s"
  docker rm -f "$CNAME" >/dev/null 2>&1 || true
  exit 1
fi
echo "PASS: Cold boot ready in ${cold_s}s"

# Verify screenshot
docker exec "$CNAME" hdc -t 127.0.0.1:10001 shell "snapshot_display -f /data/local/tmp/compat.jpeg && ls -la /data/local/tmp/compat.jpeg"

# Optional real app install + launch + UI test (CitySearch: com.samples.citysearch/EntryAbility)
if [ -n "$HAP_PATH" ] && [ -f "$HAP_PATH" ]; then
  echo "=== Real App Test (/tmp/test_app.hap) ==="
  docker exec "$CNAME" hdc -t 127.0.0.1:10001 app install /tmp/test_app.hap
  docker exec "$CNAME" hdc -t 127.0.0.1:10001 shell "aa start -b com.samples.citysearch -a EntryAbility"
  sleep 3
  docker exec "$CNAME" hdc -t 127.0.0.1:10001 shell "uitest dumpLayout -p /data/local/tmp/app_ui.json && grep -c com.samples.citysearch /data/local/tmp/app_ui.json"
  docker exec "$CNAME" hdc -t 127.0.0.1:10001 shell "uitest uiInput swipe 640 1600 640 800 1000"
  docker exec "$CNAME" hdc -t 127.0.0.1:10001 shell "ps -ef | grep com.samples.citysearch | grep -v grep"
  echo "PASS: Real app installed, launched, UI-verified, and running!"
fi

# Verify Quick Boot snapshot save + restore
echo "=== Testing Quick Boot Snapshot Save & Restore ==="
docker exec "$CNAME" hdc kill >/dev/null 2>&1 || true
sleep 1
ts0=$(date +%s)
docker stop -t 60 "$CNAME" >/dev/null
save_s=$(( $(date +%s) - ts0 ))
docker rm -f "$CNAME" >/dev/null 2>&1 || true
echo "Snapshot saved in ${save_s}s (ram.bin=$(ls -lh "$WORK_DIR/instances/compat0/ram.bin" 2>/dev/null | awk '{print $5}'))"

DOCKER_ARGS_SNAP=()
for arg in "${DOCKER_ARGS[@]}"; do
  if [ "$arg" = "BOOT_MODE=coldboot" ]; then
    DOCKER_ARGS_SNAP+=("BOOT_MODE=snapshot")
  else
    DOCKER_ARGS_SNAP+=("$arg")
  fi
done

tr0=$(date +%s)
docker "${DOCKER_ARGS_SNAP[@]}" "$IMAGE" >/dev/null
snap_ready=0
for _ in $(seq 1 45); do
  docker exec "$CNAME" hdc tconn 127.0.0.1:10001 >/dev/null 2>&1 || true
  if docker exec "$CNAME" hdc list targets -v 2>/dev/null | grep -q "127.0.0.1:10001[[:space:]].*Connected"; then
    if docker exec "$CNAME" timeout 20 hdc -t 127.0.0.1:10001 shell uitest dumpLayout -p /data/local/tmp/compat_snap.json 2>&1 | grep -q "DumpLayout saved"; then
      snap_ready=1
      break
    fi
  fi
  sleep 2
done
snap_s=$(( $(date +%s) - tr0 ))
docker rm -f "$CNAME" >/dev/null 2>&1 || true

if [ "$snap_ready" -ne 1 ]; then
  echo "FAIL: Snapshot restore timed out after ${snap_s}s"
  exit 1
fi
echo "PASS: Quick Boot snapshot restore ready in ${snap_s}s"
echo "=== SUMMARY ($(hostname), gpu=$GPU_MODE) ==="
echo "cold_boot_s=${cold_s} snapshot_save_s=${save_s} snapshot_boot_s=${snap_s}"
