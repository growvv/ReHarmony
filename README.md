# ReHarmony — Lightweight Headless KVM Docker Environment for HarmonyOS 7.0.0

[![Docker Hub](https://img.shields.io/badge/Docker%20Hub-rognn%2Freharmony-2496ED?logo=docker&logoColor=white)](https://hub.docker.com/r/rognn/reharmony)

**ReHarmony** packages Huawei's official HarmonyOS 7.0.0 (API 26, `x86_64`) Emulator into a minimal, headless, KVM-accelerated Docker image with **NVIDIA GPU hardware EGL acceleration**, **QCOW2 Copy-on-Write instant cloning/reset**, **Quick Boot snapshots**, **on-demand memory + Linux KSM shared memory**, and **isolated multi-instance networking**.

- **Docker Hub**: `rognn/reharmony:7.0.0` (`:latest`, self-contained) & `rognn/reharmony:runtime` (532 MB minimal runtime)
- **Architecture & Route Analysis**: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **Agent Skill (AGY & Claude Code)**: [skills/reharmony-emulator/SKILL.md](skills/reharmony-emulator/SKILL.md)

---

## Table of Contents

1. [Architecture & Route Decision](#1-architecture--route-decision)
2. [Quick Start (Docker Hub)](#2-quick-start-docker-hub)
3. [Environment Variables Reference](#3-environment-variables-reference)
4. [Lifecycle CLI, CoW Cloning & Multi-Instance Pools](#4-lifecycle-cli-cow-cloning--multi-instance-pools)
5. [Agent Skill Installation (AGY & Claude Code)](#5-agent-skill-installation-agy--claude-code)
6. [Building from Local DevEco Command-Line Tools](#6-building-from-local-deveco-command-line-tools)
7. [Verified Performance Benchmarks](#7-verified-performance-benchmarks)
8. [Real Open-Source App UI Automation](#8-real-open-source-app-ui-automation)
9. [Cross-Machine Compatibility Matrix](#9-cross-machine-compatibility-matrix)
10. [Troubleshooting](#10-troubleshooting)

---

## 1. Architecture & Route Decision

- **Route A (Redroid-style shared host Linux kernel)** was audited directly against HarmonyOS 7.0.0's `Linux 5.10.210` guest kernel and boot logs. Unmodified Linux hosts (`5.15` / `6.8`) cannot run HarmonyOS userspace directly because it mandates invasive kernel `struct task_struct` extensions (`access_token_id`, impossible via DKMS), OHOS-extended `binder`, `hmdfs`/`sharefs`, `ashmem` (removed in Linux >= 5.18), `qos_ctrl`/`xpm`, enforcing HarmonyOS SELinux policy, and Huawei's `teleport_express`/`express_gpu` drivers.
- **Route B (Lightweight KVM Virtualization in Docker — Selected)** achieves 100% HarmonyOS 7.0.0 (API 26) app compatibility across arbitrary Linux hosts with `/dev/kvm` and zero host kernel modifications.

### Image Tiers

| Image | Size | Contents | Best For |
| :--- | :---: | :--- | :--- |
| `rognn/reharmony:runtime` | **532 MB** | `debian:bookworm-slim` + stripped HarmonyOS Emulator + `hdc` + `reharmony_egl.so` + `qemu-utils` + `socat` (**93.7% smaller** than 8.5 GB original CLT + dev container) | Multi-instance hosts mounting a shared read-only `/opt/reharmony/images:ro` |
| `rognn/reharmony:7.0.0` (`:latest`) | **5.37 GB** | `runtime` + read-only HarmonyOS 7.0.0 `phone_all_x86` system image in an immutable OverlayFS layer (shared across all containers without per-instance duplication) | Zero-setup portable deployment (`docker pull && docker run`) on any KVM host |

---

## 2. Quick Start (Docker Hub)

### Prerequisites
- Linux `x86_64` host with `/dev/kvm` enabled
- Docker Engine (`>= 24.0`)
- Optional: NVIDIA GPU + `nvidia-container-toolkit` for hardware OpenGL ES 3.0 acceleration (only ~113 MiB VRAM per emulator; automatically falls back to Mesa `llvmpipe` on CPU-only hosts)

### Start a Single HarmonyOS 7.0.0 Instance

```bash
docker pull rognn/reharmony:7.0.0
mkdir -p ~/reharmony-data/hm0

# NVIDIA GPU hardware EGL mode (5.3x lower UI CPU)
docker run -d --name reharmony-hm0 \
  --user "$(id -u):$(id -g)" --group-add "$(stat -c %g /dev/kvm)" \
  --device /dev/kvm --gpus device=0 --shm-size 1g \
  -p 127.0.0.1:10010:10000 \
  -e INSTANCE_NAME=hm0 \
  -e MEMORY_GB=4 -e CPU_CORES=4 \
  -e REHARMONY_GPU_MODE=auto \
  -e HOT_BOOT=true -e BOOT_MODE=auto \
  -v ~/reharmony-data/hm0:/data/instances \
  rognn/reharmony:7.0.0
```

For CPU-only hosts (or when GPUs are busy with ML workloads), omit `--gpus` and set `-e REHARMONY_GPU_MODE=sw`.

### Wait for Readiness & Connect via `hdc`

Every container bundles `hdc` internally (no host DevEco SDK installation required):

```bash
# Wait for hdc + screen unlock + uitest dumpLayout readiness gate
./skills/reharmony-emulator/check.sh ready reharmony-hm0 240

# Inspect guest OS / install .hap / run uitest
docker exec reharmony-hm0 hdc -t 127.0.0.1:10001 shell "uname -a; param get const.ohos.apiversion"
docker exec reharmony-hm0 hdc -t 127.0.0.1:10001 shell "snapshot_display -f /data/local/tmp/screen.jpeg"

# Or connect from the host via mapped loopback port 10010
hdc tconn 127.0.0.1:10010
hdc -t 127.0.0.1:10010 app install /path/to/app.hap
hdc -t 127.0.0.1:10010 shell "aa start -b <bundleName> -a <abilityName>"
```

### Stop Cleanly (Save Quick Boot Snapshot vs. Fast Kill)

```bash
# Graceful stop (disconnects hdc first, saves Quick Boot ram.bin -> 7–11s next boot!)
./skills/reharmony-emulator/check.sh stop reharmony-hm0 10010

# Fast kill (<1s, discards unsaved RAM state)
./skills/reharmony-emulator/check.sh kill reharmony-hm0 10010
```

---

## 3. Environment Variables Reference

| Variable | Default | Description |
| :--- | :---: | :--- |
| `INSTANCE_NAME` | `hm0` | Instance directory name inside `/data/instances` |
| `HDC_PORT` | `10000` | Container-exposed TCP port (bridged to internal loopback HDC port) |
| `INTERNAL_HDC_PORT` | `10001` | Internal Emulator loopback HDC port |
| `MEMORY_GB` | `4` | Guest RAM in GB (**minimum stable: `3`**, recommended: `4`) |
| `CPU_CORES` | `4` | Virtual CPU cores (`hw.cpu.ncore`) |
| `STORAGE_GB` | `6` | Virtual userdata partition size in GB (`2–1023`) |
| `SCREEN_PROFILE` | *(default)* | Predefined Huawei screen profile (e.g. `"Mate 70 Pro"`) |
| `SCREEN_CONFIG` | *(empty)* | Custom `"width height dpi size"` (e.g. `"1080 2340 480 6.5"`) |
| `HOT_BOOT` | `true` | Enable Quick Boot snapshot support |
| `BOOT_MODE` | `auto` | `auto` (snapshot if `ram.bin` exists, else coldboot), `snapshot`, `coldboot`, or `reset` |
| `REHARMONY_GPU_MODE` | `auto` | `auto` (NVIDIA if mounted, else Mesa `llvmpipe`), `nvidia`, `gbm`, or `sw` |
| `REHARMONY_GPU_INDEX` | `0` | Hardware EGL device index inside container (`0` when single GPU passed via `--gpus device=N`) |
| `SAVE_SNAPSHOT_ON_STOP` | `1` | `1` saves Quick Boot snapshot on `SIGTERM` (`docker stop -t 60`); `0` skips save |
| `FORCE_RESET` | `0` | `1` wipes & recreates instance QCOW2 overlays on startup |
| `GOLDEN_DIR` | *(empty)* | Read-only path to a pre-warmed golden instance for chained QCOW2 CoW cloning |

---

## 4. Lifecycle CLI, CoW Cloning & Multi-Instance Pools

Use [scripts/reharmony-ctl.sh](scripts/reharmony-ctl.sh) for golden snapshot creation, sub-second QCOW2 CoW cloning/reset, and staggered multi-instance pools:

```bash
# 1. Create a pre-warmed golden template once
./scripts/reharmony-ctl.sh golden 10099

# 2. Instant chained QCOW2 CoW clone (~350 ms, ~1.0 MB disk delta)
CLONE_RAM_SNAPSHOT=0 ./scripts/reharmony-ctl.sh clone worker1

# 3. Start, gate on uitest, instant reset (~420 ms), or stop
./scripts/reharmony-ctl.sh start worker1 10021
./scripts/reharmony-ctl.sh wait 10021
./scripts/reharmony-ctl.sh reset worker1 10021
./scripts/reharmony-ctl.sh stop worker1

# 4. Start a 3-instance concurrent pool (independent dirs, shared read-only base image)
./scripts/reharmony-ctl.sh pool-up 3 10021
./scripts/reharmony-ctl.sh status
./scripts/reharmony-ctl.sh pool-down
```

Or deploy multiple isolated containers with Docker Compose ([docker-compose.yml](docker-compose.yml)):

```bash
docker compose up -d
```

### Enable Host Linux KSM (Shared Read-Only Memory Pages)

QEMU runs with `mem-merge=on` (`MADV_MERGEABLE`, 10 verified `VmFlags: mg` VMAs). Enable KSM on the Linux host to deduplicate ~32% physical RAM across concurrent containers:

```bash
sudo sh -c 'echo 1 > /sys/kernel/mm/ksm/run && echo 2000 > /sys/kernel/mm/ksm/pages_to_scan && echo 10 > /sys/kernel/mm/ksm/sleep_millisecs'
```

---

## 5. Agent Skill Installation (AGY & Claude Code)

This repository includes a ready-to-use agent skill ([skills/reharmony-emulator/SKILL.md](skills/reharmony-emulator/SKILL.md) + [check.sh](skills/reharmony-emulator/check.sh)) that teaches coding agents (Antigravity / AGY, Claude Code, etc.) how to run preflight checks, select idle GPUs vs. software rendering, enforce `hdc + uitest` readiness gates, and cleanly save snapshots on stop.

```bash
# Install for Antigravity (AGY)
mkdir -p ~/.agents/skills/reharmony-emulator
cp -a skills/reharmony-emulator/. ~/.agents/skills/reharmony-emulator/

# Install for Claude Code
mkdir -p ~/.claude/skills/reharmony-emulator
cp -a skills/reharmony-emulator/. ~/.claude/skills/reharmony-emulator/
```

---

## 6. Building from Local DevEco Command-Line Tools

If you want to rebuild the images locally from Huawei's official DevEco Command-Line Tools (`26.0.1.290-beta1` or compatible) and downloaded HarmonyOS 7.0.0 system images:

```bash
CLT_ROOT=/path/to/command-line-tools \
IMG_ROOT=/path/to/emulator/images \
  ./scripts/build-images.sh all   # targets: runtime | full | all
```

---

## 7. Verified Performance Benchmarks

Measured on `enine` (Intel Xeon Gold 6530, 128 vCPU, 125 GiB RAM, Ubuntu 22.04 / Kernel 6.8, NVIDIA RTX 5090, Docker 29.1.3). Raw JSON results: [results/benchmark_cow_mem_pool.json](results/benchmark_cow_mem_pool.json).

### Software Rendering (`llvmpipe`) vs. NVIDIA GPU Hardware EGL (`RTX 5090`)

| Metric | Software (`llvmpipe`) | NVIDIA GPU (`RTX 5090`) | Improvement |
| :--- | :---: | :---: | :---: |
| **OpenGL ES Renderer** | `llvmpipe (LLVM 15.0.6, 256 bits)` | `NVIDIA GeForce RTX 5090/PCIe/SSE2` | Real HW GPU (113 MiB VRAM) |
| **Idle CPU Utilization** | `93.7%` | **`29.7%`** | **3.15x lower CPU** |
| **Active UI Workload CPU** | `319.6%` (3.2 cores) | **`60.3%`** (0.6 cores) | **5.30x lower CPU** |
| **`uitest dumpLayout` Median** | `1372.2 ms` | **`824.5 ms`** | **1.66x faster** |
| **`snapshot_display` Median** | `180.8 ms` | **`152.0 ms`** | **1.19x faster** |
| **Cold Boot (`hdc` / `bm` / `uitest`)** | `20.6s / 79.1s / 134.1s` | `10.4s / 40.6s / 44.4s` (warm cache) | — |
| **Quick Boot Snapshot Restore** | **`6.35s` hdc / `9.19s` uitest** | **`8.88s` hdc / `11.37s` uitest** | **12–14.6x faster than cold boot** |
| **Snapshot State Persistence** | Verified (`persist_ok`) | Verified (`persist_ok`) | 100% consistent |
| **Fast Stop (`kill`)** | `0.90 s` | `0.81 s` | Sub-second |

### CoW Storage, On-Demand Memory & KSM Deduplication

| Feature / Scenario | Measured Result |
| :--- | :--- |
| **Chained QCOW2 CoW Clone** | **`347.5 ms`**, total instance dir **`1,040 KB`** (`userdata.img.qcow2` = **196 KB**, >5,000x smaller than base images) |
| **Chained QCOW2 Warm Boot** | `hdc` **`10.33 s`** / `bm` **`11.25 s`** / `uitest` **`29.41 s`** |
| **Instant Reset** | **`424.4 ms`** back to clean `1,040 KB` state |
| **Minimum Stable Memory Tier** | `2 GB` OOMs before `sceneboard`; **`3 GB`** is minimum full-UI tier; `4 GB` allocates **`~2.95–3.05 GB` RSS** on demand |
| **3-Instance Pool (`3 GB`/VM + KSM)** | Ready in **`73.19 s`**; disk delta **`62–69 MB`/VM**; KSM merged **`2,524.7 MB`**, reducing PSS from `2,861 MB` RSS to **`1,898–1,999 MB`/VM** (**-32% RAM**) |

---

## 8. Real Open-Source App UI Automation

Run [benchmarks/test_real_apps.py](benchmarks/test_real_apps.py) with any `.hap` apps:

```bash
python3 benchmarks/test_real_apps.py --target 127.0.0.1:10010 \
  --hap CitySearch=/path/to/CitySearch.hap \
  --hap FlipClock=/path/to/FlipClock.hap
```

Verified **5/5 PASS** across diverse open-source HarmonyOS apps ([results/real_apps_report.json](results/real_apps_report.json)):

| Open-Source App | Bundle Name | HAP Size | Install | Launch | UI Nodes | Actions | Status |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **CalendarViewSwitch** | `com.samples.calendarviewswitch` | 474.9 KB | 3.95s | 0.19s | 217 | 5 | **PASS** |
| **FlipClock** | `ohos.samples.flipclock` | 469.7 KB | 0.99s | 0.14s | 108 | 5 | **PASS** |
| **InterviewHandbook** | `com.itcast.pass_interview` | 3.37 MB | 0.88s | 0.15s | 181 | 5 | **PASS** |
| **LinysBrowser_NEXT** | `meow.liny.browser.cat.uwu` | 4.47 MB | 1.07s | 0.14s | 67 | 5 | **PASS** |
| **CitySearch** | `com.samples.citysearch` | 192.5 KB | 0.89s | 0.14s | 130 | 5 | **PASS** |

---

## 9. Cross-Machine Compatibility Matrix

| Host | OS / Kernel | CPU / GPU | Docker | Hardware GPU EGL | Software (`llvmpipe`) | Real App | Quick Boot Snapshot |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **`enine`** | Ubuntu 22.04 / `6.8.0` | 128 vCPU / RTX 5090 (580.173) | 29.1.3 | **PASS** (`RTX 5090`) | **PASS** | **5/5 PASS** | **PASS** (`9.2s` SW / `11.4s` GPU) |
| **`lab`** | Ubuntu 20.04 / `5.15.0` | 112 vCPU / A800 80GB (535.183) | 28.1.1 | **PASS** (`A800`, 94s cold) | **PASS** (86s cold) | **PASS** | Saved cleanly (drain `hdc` 2s before stop on loaded hosts) |
| **`a100`** | Ubuntu 24.04 / `6.8.0` | 144 vCPU / A100 80GB (560.35) | 29.2.1 | **PASS** (`A100`, 104s cold) | **PASS** (61s cold) | **PASS** | **PASS** (**`7s`** restore) |

---

## 10. Troubleshooting

- **`/dev/kvm` permission denied**: Pass `--device /dev/kvm --group-add "$(stat -c %g /dev/kvm)"`.
- **Snapshot restore cannot connect `hdc`**: Always disconnect host `hdc` (`hdc tconn 127.0.0.1:<port> -remove`) before `docker stop -t 60`. If a snapshot was saved with a dangling connection, boot once with `-e BOOT_MODE=coldboot` and re-save cleanly.
- **`code:9568347` during `hdc app install`**: The `.hap` contains ARM64-only native `.so` libraries; x86_64 HarmonyOS emulators require pure-ArkTS or x86_64-compiled native libraries.
- **Slow first boot on spinning HDD**: Store `/data/instances` on SSD/NVMe or `tmpfs` for optimal `userdata.img.qcow2` random write throughput.
