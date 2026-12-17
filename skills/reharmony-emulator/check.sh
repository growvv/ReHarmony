#!/usr/bin/env bash
# ReHarmony Skill Helper: preflight, ready gate, graceful stop, and fast kill.
set -euo pipefail

cmd="${1:-help}"
shift || true

log() {
  printf '[reharmony-check %s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

preflight() {
  local image="${1:-rognn/reharmony:7.0.0}"
  local port="${2:-10010}"
  local ok=1

  if [ ! -e /dev/kvm ]; then
    log "FAIL: /dev/kvm does not exist (KVM virtualization unavailable)."
    ok=0
  elif [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    log "WARN: /dev/kvm not directly rw by $(id -un); pass --group-add $(stat -c %g /dev/kvm) to docker run."
  else
    log "OK: /dev/kvm accessible ($(ls -l /dev/kvm | awk '{print $1,$3,$4}'))"
  fi

  if ! docker info >/dev/null 2>&1; then
    log "FAIL: Docker daemon not reachable."
    ok=0
  else
    log "OK: Docker reachable ($(docker --version))"
  fi

  if docker image inspect "$image" >/dev/null 2>&1; then
    log "OK: Local image present ($image)"
  else
    log "WARN: Image '$image' not cached locally (pull with: docker pull $image)"
  fi

  if ss -ltn 2>/dev/null | grep -q ":${port} "; then
    log "FAIL: Host port ${port} is already in use."
    ok=0
  else
    log "OK: Host port ${port} is free"
  fi

  if command -v nvidia-smi >/dev/null 2>&1; then
    log "GPUs detected (prefer a GPU with low utilization and >=512 MiB free VRAM, or use REHARMONY_GPU_MODE=sw):"
    nvidia-smi --query-gpu=index,name,memory.free,utilization.gpu --format=csv,noheader 2>/dev/null | sed 's/^/  /' >&2 || true
  else
    log "INFO: No NVIDIA GPU detected; use REHARMONY_GPU_MODE=sw"
  fi

  [ "$ok" -eq 1 ] || exit 1
  log "PREFLIGHT PASSED"
}

ready() {
  local cname="${1:?Usage: $0 ready <container_name> [timeout_s]}"
  local timeout_s="${2:-240}"
  local deadline=$(( $(date +%s) + timeout_s ))

  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! docker ps --format '{{.Names}}' | grep -qx "$cname"; then
      log "FAIL: Container '$cname' is not running. Recent logs:"
      docker logs "$cname" 2>&1 | tail -n 20 >&2 || true
      exit 1
    fi
    docker exec "$cname" hdc tconn 127.0.0.1:10001 >/dev/null 2>&1 || true
    if docker exec "$cname" hdc list targets -v 2>/dev/null | grep -q "127.0.0.1:10001[[:space:]].*Connected"; then
      docker exec "$cname" hdc -t 127.0.0.1:10001 shell \
        "power-shell wakeup; power-shell setmode 602; uitest uiInput swipe 640 2600 640 400 2000" >/dev/null 2>&1 || true
      if docker exec "$cname" timeout 20 hdc -t 127.0.0.1:10001 shell \
          uitest dumpLayout -p /data/local/tmp/reharmony_gate.json 2>&1 | grep -q "DumpLayout saved"; then
        log "READY: Container '$cname' passed hdc + uitest dumpLayout gate."
        exit 0
      fi
    else
      docker exec "$cname" hdc tconn 127.0.0.1:10001 -remove >/dev/null 2>&1 || true
    fi
    sleep 3
  done
  log "TIMEOUT: Container '$cname' did not pass uitest readiness gate within ${timeout_s}s."
  exit 1
}

stop_graceful() {
  local cname="${1:?Usage: $0 stop <container_name> [host_port]}"
  local port="${2:-}"
  if [ -n "$port" ] && command -v hdc >/dev/null 2>&1; then
    hdc tconn "127.0.0.1:${port}" -remove >/dev/null 2>&1 || true
  fi
  if docker ps --format '{{.Names}}' | grep -qx "$cname"; then
    docker exec "$cname" hdc kill >/dev/null 2>&1 || true
    sleep 2
    log "Gracefully stopping '$cname' (saving Quick Boot snapshot, up to 60s)..."
    docker stop -t 60 "$cname" >/dev/null
  fi
  docker rm -f "$cname" >/dev/null 2>&1 || true
  log "Stopped '$cname' cleanly."
}

stop_fast() {
  local cname="${1:?Usage: $0 kill <container_name> [host_port]}"
  local port="${2:-}"
  if [ -n "$port" ] && command -v hdc >/dev/null 2>&1; then
    hdc tconn "127.0.0.1:${port}" -remove >/dev/null 2>&1 || true
  fi
  docker rm -f "$cname" >/dev/null 2>&1 || true
  log "Fast-killed '$cname'."
}

case "$cmd" in
  preflight) preflight "$@" ;;
  ready)     ready "$@" ;;
  stop)      stop_graceful "$@" ;;
  kill)      stop_fast "$@" ;;
  *)
    cat <<EOF
Usage: $0 <command> [args...]
  preflight [image] [port]          Verify /dev/kvm, Docker, image, port, and GPUs
  ready <container> [timeout_s]     Wait for hdc + screen unlock + uitest dumpLayout
  stop  <container> [host_port]     Disconnect hdc and gracefully stop (saves Quick Boot snapshot)
  kill  <container> [host_port]     Fast kill (<1s, discards unsaved RAM snapshot)
EOF
    exit 2
    ;;
esac
