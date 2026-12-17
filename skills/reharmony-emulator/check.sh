#!/usr/bin/env bash
# ReHarmony Skill Helper: preflight (KVM + storage ROTA + smart GPU + KSM),
# ready gate, graceful stop, and fast kill.
set -euo pipefail

cmd="${1:-help}"
shift || true

log() {
  printf '[reharmony-check %s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

# Print "nvidia <idx> <summary>" if a truly idle GPU exists (util<50%, vram<85%, free>=2048MiB),
# otherwise print "sw <reason>".
recommend_gpu() {
  if ! command -v nvidia-smi >/dev/null 2>&1; then
    echo "sw no_nvidia_smi"
    return 0
  fi
  local best_idx="" best_score=999999 best_info=""
  while IFS=, read -r idx name used total free util; do
    idx=$(echo "$idx" | xargs)
    name=$(echo "$name" | xargs)
    used=$(echo "$used" | xargs)
    total=$(echo "$total" | xargs)
    free=$(echo "$free" | xargs)
    util=$(echo "$util" | xargs)
    [ -z "$idx" ] && continue
    case "$used$total$free$util" in *[!0-9]*) continue ;; esac
    [ "$total" -le 0 ] && continue
    local pct_used=$(( used * 100 / total ))
    if [ "$util" -lt 50 ] && [ "$pct_used" -lt 85 ] && [ "$free" -ge 2048 ]; then
      # Lower score is better: prioritize low utilization, then lower memory %
      local score=$(( util * 100 + pct_used ))
      if [ "$score" -lt "$best_score" ]; then
        best_score="$score"
        best_idx="$idx"
        best_info="${name}, vram=${used}/${total}MiB (${pct_used}%), free=${free}MiB, util=${util}%"
      fi
    fi
  done < <(nvidia-smi --query-gpu=index,name,memory.used,memory.total,memory.free,utilization.gpu --format=csv,noheader,nounits 2>/dev/null || true)

  if [ -n "$best_idx" ]; then
    echo "nvidia ${best_idx} ${best_info}"
  else
    echo "sw all_gpus_busy_or_vram>=85%"
  fi
}

check_storage() {
  local data_dir="$1"
  local probe="$data_dir"
  while [ ! -e "$probe" ] && [ "$probe" != "/" ]; do
    probe=$(dirname "$probe")
  done

  local df_line src fstype avail_kb use_pct
  df_line=$(df -T -P "$probe" 2>/dev/null | tail -n 1 || true)
  src=$(echo "$df_line" | awk '{print $1}')
  fstype=$(echo "$df_line" | awk '{print $2}')
  avail_kb=$(echo "$df_line" | awk '{print $5}')
  use_pct=$(echo "$df_line" | awk '{print $6}' | tr -d '%')
  local avail_gb=$(( ${avail_kb:-0} / 1024 / 1024 ))

  if [ "$fstype" = "tmpfs" ]; then
    log "OK: Storage '$data_dir' is tmpfs (RAM-backed, avail=${avail_gb}G, use=${use_pct}%; note: volatile across reboot)"
    if [ "$avail_gb" -lt 4 ]; then
      log "FAIL: tmpfs free space (${avail_gb}G) is below 4G minimum."
      return 1
    fi
    return 0
  fi

  local rota=""
  if [ -b "$src" ]; then
    rota=$(lsblk -ndo ROTA "$src" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)
  fi

  if [ "$rota" = "1" ]; then
    local shm_avail_gb
    shm_avail_gb=$(df -P /dev/shm 2>/dev/null | tail -n 1 | awk '{printf "%d", $4/1024/1024}' || echo 0)
    if [ "${ALLOW_HDD:-0}" = "1" ]; then
      log "WARN: Storage '$data_dir' ($src) is a spinning HDD (ROTA=1, use=${use_pct}%, avail=${avail_gb}G); proceeding because ALLOW_HDD=1."
      return 0
    fi
    log "FAIL: Storage '$data_dir' ($src) is a spinning HDD (ROTA=1, use=${use_pct}%, avail=${avail_gb}G)."
    log "      Running HarmonyOS QCOW2 random writes on HDD causes slow boot & uitest timeouts."
    log "      Recommended: use an SSD/NVMe path or /dev/shm (currently ${shm_avail_gb}G free), or set ALLOW_HDD=1 to override."
    return 1
  elif [ "$rota" = "0" ]; then
    log "OK: Storage '$data_dir' ($src) is SSD/NVMe (ROTA=0, avail=${avail_gb}G, use=${use_pct}%)"
  else
    log "INFO: Storage '$data_dir' ($src, fs=$fstype, avail=${avail_gb}G, use=${use_pct}%)"
  fi

  if [ "$avail_gb" -lt 4 ]; then
    log "WARN: Low free disk space (${avail_gb}G) on '$data_dir' (recommend >= 6G per instance)."
  fi
  return 0
}

preflight() {
  local image="${1:-rognn/reharmony:7.0.0}"
  local port="${2:-10010}"
  local data_dir="${3:-${REHARMONY_DATA_ROOT:-}}"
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

  if [ -n "$data_dir" ]; then
    check_storage "$data_dir" || ok=0
  else
    local shm_gb
    shm_gb=$(df -P /dev/shm 2>/dev/null | tail -n 1 | awk '{printf "%d", $4/1024/1024}' || echo 0)
    log "INFO: Pass data_dir as 3rd arg to verify storage media (tip: /dev/shm has ${shm_gb}G free tmpfs)."
  fi

  if command -v nvidia-smi >/dev/null 2>&1; then
    log "GPUs detected:"
    nvidia-smi --query-gpu=index,name,memory.used,memory.total,memory.free,utilization.gpu --format=csv,noheader 2>/dev/null | sed 's/^/  /' >&2 || true
  fi

  local rec rec_mode rec_rest
  rec=$(recommend_gpu)
  rec_mode="${rec%% *}"
  rec_rest="${rec#* }"
  if [ "$rec_mode" = "nvidia" ]; then
    local best_idx="${rec_rest%% *}"
    local best_desc="${rec_rest#* }"
    log "RECOMMENDED: REHARMONY_GPU_MODE=nvidia REHARMONY_GPU_INDEX=${best_idx} (${best_desc})"
  else
    log "RECOMMENDED: REHARMONY_GPU_MODE=sw REHARMONY_SCREEN_CONFIG=\"720 1600 320 6.2\" (reason: ${rec_rest})"
  fi

  if [ -r /sys/kernel/mm/ksm/run ]; then
    local ksm_run
    ksm_run=$(cat /sys/kernel/mm/ksm/run 2>/dev/null || echo 0)
    if [ "$ksm_run" = "1" ]; then
      log "OK: Linux KSM enabled (shared read-only RAM page merging active)"
    else
      log "INFO: Linux KSM is disabled (/sys/kernel/mm/ksm/run=0); for 3+ containers, enabling KSM saves ~30% RAM."
    fi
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
  preflight)     preflight "$@" ;;
  recommend-gpu) recommend_gpu ;;
  ready)         ready "$@" ;;
  stop)          stop_graceful "$@" ;;
  kill)          stop_fast "$@" ;;
  *)
    cat <<EOF
Usage: $0 <command> [args...]
  preflight [image] [port] [data_dir]  Verify /dev/kvm, Docker, image, port, storage media (ROTA), GPUs, and KSM
  recommend-gpu                        Output recommended GPU mode/index based on live utilization & VRAM thresholds
  ready <container> [timeout_s]        Wait for hdc + screen unlock + uitest dumpLayout
  stop  <container> [host_port]        Disconnect hdc and gracefully stop (saves Quick Boot snapshot)
  kill  <container> [host_port]        Fast kill (<1s, discards unsaved RAM snapshot)
EOF
    exit 2
    ;;
esac
