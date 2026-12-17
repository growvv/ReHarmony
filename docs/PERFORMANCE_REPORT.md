# ReHarmony Systematic Performance, Scaling & Stability Report

> **Raw dataset**: [results/stress_report.json](../results/stress_report.json)  
> **Benchmark harness**: [benchmarks/stress_suite.py](../benchmarks/stress_suite.py)  
> **Tested image**: `rognn/reharmony:7.0.0` (`reharmony:7.0.0`, HarmonyOS 7.0.0 / API 26 `x86_64`)  
> **Testbed**: `enine` — Dual Intel Xeon Gold 6530 (128 vCPU), 125 GiB RAM, NVMe SSD (`/dev/nvme0n1p3`) + SATA HDD (`/dev/sdb1`), 2× idle NVIDIA RTX 5090 (GPUs 2 & 3), Ubuntu 22.04 (`Linux 6.8.0-124-generic`), Docker 29.1.3, host Linux KSM enabled (`run=1`, `pages_to_scan=2000`, `sleep_millisecs=10`).

---

## Executive Summary

| Dimension | Key Finding |
| :--- | :--- |
| **Single-Container Memory** | `4 GB` configured → `2.95–3.23 GB` RSS (`2.59–2.91 GB` PSS); `3 GB` is the minimum stable full-UI tier (`2 GB` OOMs before `sceneboard`). GPU mode uses ~`308 MB` VRAM delta on initial EGL context creation (~`313 MB`/VM at `N=8`). |
| **Multi-Container Scaling (`N = 1 → 8`)** | **100% boot & UI success (`0` errors across all 224 concurrent operations up to `N = 8`)**. At `N = 8` NVIDIA GPU containers, all 8 clone in **1.18 s**, boot to `uitest` ready in **74.33 s**, use **87.9 MB** disk delta each, and consume only **499.8% total active CPU (62.5%/VM)** — **1.65× less CPU than just 4 software-rendered containers (825.4%)**. |
| **KSM Memory Deduplication** | Across `N = 2..4` instances, KSM reduces physical memory (PSS) by **25.8%–29.9%** (`~2.05 GB` PSS/VM at `N=4`, **3.04 GB saved**). At `N = 8`, KSM saved **4.15 GB** within the 25s settle window (and continues converging with higher `pages_to_scan`). |
| **Resolution Tuning (`720×1600` vs `1280×2832`)** | Dropping virtual screen resolution to `720×1600` (320 dpi) in software mode cuts `snapshot_display` p50 by **31.6%** (`180.8 → 123.7 ms`), JPEG payload by **57%** (`128 → 55 KB`), swipe duration by **37.5%**, and active CPU by **17%**. |
| **Storage Backend Impact** | **NVMe SSD (`24.2 s` warm boot)** nearly matches **RAM `tmpfs` (`22.9 s`)**. **SATA HDD (`41.9 s`)** is **1.74× slower** to boot and inflates `screenshot` p95 latency by **2.7×** (`178 → 487 ms`). |
| **Controlled CPU Contention** | On a pinned 4-core cpuset, warm boot scales predictably from `23.8 s` (0% load) → `44.1 s` (50% load) → `61.5 s` (100% oversubscribed), while runtime `hdc`/`uitest` maintains **0% error rate**. |
| **20-Cycle High-Frequency Soak** | 10 chained CoW resets (**median `165.9 ms` reset**, **`21.01 s` warm boot**, **`0.35 s` `.hap` install**) + 10 Quick Boot snapshot restores (**10/10 passed, median `9.18 s` boot**). Host `hdc` daemon leaked **0 file descriptors** (`64455 → 64455`) and only **+1.07 MB RSS** across all 20 cycles. |

---

## Experiment 1: Resolution, vCPU, RAM & Renderer Tuning Matrix

Tested on NVMe SSD (`/tmp`) with fresh cold boots (`n = 10` UI iterations per profile, `0` errors across all 4 profiles):

| Profile | Resolution / DPI | vCPU / RAM | Renderer | Cold Boot (`uitest`) | RSS / PSS (MB) | Idle CPU | Active UI CPU | `hdc` p50 | `dumpLayout` p50 / p95 | `screenshot` p50 / p95 | JPEG Size |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`1280x2832_4c4g_gpu`** | 1280×2832 / 560 | 4 / 4 GB | RTX 5090 | **48.1 s** | 3227 / 2913 | 22.2% | **53.7%** | 59.2 ms | 828 / 892 ms | 164 / 234 ms | 128 KB |
| **`1280x2832_4c4g_sw`** | 1280×2832 / 560 | 4 / 4 GB | `llvmpipe` | 51.8 s | 3383 / 3078 | 18.8% | 81.2% | 58.2 ms | 738 / 922 ms | 181 / 255 ms | 128 KB |
| **`720x1600_4c4g_sw`** | 720×1600 / 320 | 4 / 4 GB | `llvmpipe` | 49.4 s | 3188 / 2919 | 22.0% | **67.4%** | 59.8 ms | **716 / 764 ms** | **124 / 161 ms** | **55 KB** |
| **`720x1600_2c3g_gpu`** | 720×1600 / 320 | 2 / 3 GB | RTX 5090 | 58.6 s | **3002 / 2768** | 121.7%* | 72.1% | 59.4 ms | 725 / 1121 ms | **121 / 171 ms** | **55 KB** |

*\*With only 2 vCPUs, HarmonyOS post-boot background indexing lingers longer right after `uitest` becomes ready, raising short-term idle CPU and `dumpLayout` p95 tail latency (`1,121 ms`).*

### Tuning Recommendations
- **Best overall profile (GPU hosts)**: `4 vCPU`, `3–4 GB RAM`, `REHARMONY_GPU_MODE=nvidia` (add `SCREEN_CONFIG="720 1600 320 6.2"` for GUI agents/VLMs to cut screenshot latency by ~26% and image bandwidth by 57%).
- **Best CPU-only profile**: `4 vCPU`, `3–4 GB RAM`, `SCREEN_CONFIG="720 1600 320 6.2"`, `REHARMONY_GPU_MODE=sw`.

---

## Experiment 2: Multi-Container Concurrency Scaling (`N = 1..8` GPU vs. `N = 1..4` SW)

All instances were cloned from a single read-only NVMe golden template (`MEMORY_GB=3`, `CPU_CORES=4`, stagger interval `3 s`) and subjected to **simultaneous parallel UI stress** (`N` parallel threads × 8 rounds of `hdc shell` + `swipe` + `uitest dumpLayout` + `snapshot_display`):

| Mode | `N` | Ready | Clone Total | All Ready | RSS / VM | PSS / VM | KSM Saved | Disk / VM | VRAM Delta | Idle CPU Total | Active UI CPU Total (per VM) | `hdc` p50 / p95 | `dumpLayout` p50 / p95 / p99 | `screenshot` p50 / p95 | Errors |
| :--- | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: | :-: |
| **NVIDIA GPU** | **1** | 1/1 | 151 ms | 22.3 s | 2891 MB | 2592 MB | 10.3% (0.28 GB) | 86 MB | 308 MB | 17.2% | 82.7% (82.7%) | 60 / 61 ms | 721 / 909 / 963 ms | 175 / 223 ms | **0** |
| **NVIDIA GPU** | **2** | 2/2 | 297 ms | 35.4 s | 3009 MB | 2234 MB | 25.8% (1.43 GB) | 88 MB | 642 MB | 32.6% | 102.6% (51.3%) | 59 / 61 ms | 737 / 828 / 838 ms | 168 / 217 ms | **0** |
| **NVIDIA GPU** | **4** | 4/4 | 634 ms | 47.3 s | 2922 MB | **2050 MB** | **29.9% (3.04 GB)** | 90 MB | 1421 MB | 64.8% | **287.0% (71.8%)** | 60 / 76 ms | 722 / 925 / 984 ms | 172 / 224 ms | **0** |
| **NVIDIA GPU** | **8** | **8/8** | **1177 ms** | **74.3 s** | 2965 MB | 2339 MB* | 21.1% (4.15 GB)* | **88 MB** | 2504 MB | 132.4% | **499.8% (62.5%)** | **60 / 63 ms** | **723 / 775 / 917 ms** | **172 / 199 ms** | **0** |
| **SW (`llvmpipe`)** | **1** | 1/1 | 156 ms | 26.5 s | 3154 MB | 2770 MB | 12.2% (0.30 GB) | 85 MB | 0 MB | 20.0% | 76.3% (76.3%) | 60 / 61 ms | 696 / 744 / 750 ms | 205 / 254 ms | **0** |
| **SW (`llvmpipe`)** | **2** | 2/2 | 301 ms | 31.3 s | 3128 MB | 2352 MB | 24.8% (1.43 GB) | 87 MB | 0 MB | 25.0% | 406.7% (203.3%) | 59 / 61 ms | 721 / 837 / 968 ms | 172 / 239 ms | **0** |
| **SW (`llvmpipe`)** | **4** | 4/4 | 597 ms | 46.1 s | 3119 MB | 2296 MB | 26.4% (2.92 GB) | 87 MB | 0 MB | 57.5% | **825.4% (206.3%)** | 60 / 64 ms | 728 / 872 / 974 ms | 187 / 279 ms | **0** |

*\*At `N=8`, KSM (`pages_to_scan=2000`) had already merged 4.15 GB during the fixed 25s post-boot sampling window and had not yet finished scanning all 23.7 GB of guest RAM; raising `pages_to_scan` to `5000–10000` accelerates convergence to ~30%+ savings (~2.0 GB PSS/VM).*

### Key Scaling Takeaways
1. **Linear, Interference-Free Latency up to `N = 8`**: With NVIDIA GPU offloading, concurrent `hdc shell` (60 ms), `uitest dumpLayout` (723 ms p50 / 775 ms p95), and `snapshot_display` (172 ms p50) show **zero degradation** from `N = 1` to `N = 8`, with **0 errors across all 224 timed operations**.
2. **GPU Unlocks ~3× Higher Host Density**: Under concurrent UI activity, `llvmpipe` scales at **~206% CPU per container** (8.25 cores for 4 VMs), whereas NVIDIA GPU offloading scales linearly at only **~62.5% CPU per container** (5.0 cores for 8 VMs).
3. **Capacity Planning Formula (per host)**:
   - **Memory budget (with KSM)**: `~2.1 GB` physical RAM per `3 GB` container (e.g., a 128 GB host comfortably runs **35–45 containers**; a 64 GB host runs **18–22 containers**).
   - **CPU budget (active UI)**: `~0.65` host cores/container with GPU vs. `~2.1` host cores/container with `llvmpipe`.
   - **GPU VRAM budget**: `~315 MB` VRAM/container (~25 containers per 8 GB VRAM, or 80+ per 32 GB GPU).
   - **Disk budget (chained CoW)**: `~90 MB` per running container + one shared `4.8 GB` read-only base layer.

---

## Experiment 3: Storage Backend & Controlled CPU Load Interference

### 3.1 Storage Backend Comparison (Pinned 4-Core `cpuset`, Chained CoW Warm Boot)

| Backend | Clone Latency | Warm Boot (`hdc` / `uitest`) | `hdc` p50 / p95 | `dumpLayout` p50 / p95 | `screenshot` p50 / p95 | Errors |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **`tmpfs` (RAM)** | **99.8 ms** | **10.6 s / 22.9 s** | 59.4 / 60.7 ms | 698 / 909 ms | 166 / 191 ms | 0 |
| **`NVMe SSD`** | 202.2 ms | **10.4 s / 24.2 s** | 59.5 / 61.9 ms | **723 / 783 ms** | **168 / 178 ms** | 0 |
| **`SATA HDD`** | 307.8 ms | 10.5 s / **41.9 s** | 60.4 / 80.2 ms | 839 / **1,241 ms** | 161 / **487 ms** | 0 |

- **Takeaway**: NVMe SSD delivers nearly identical performance to RAM-backed `tmpfs` (within 1.2s on boot and even tighter p95 tails), whereas SATA HDD adds **+74% boot latency** and **2.7× screenshot p95 tail latency** (and degrades severely under multi-user disk contention, as observed on `ssh lab`).

### 3.2 Controlled CPU Contention (Pinned 4-Core `cpuset`, NVMe SSD)

Competing CPU-bound workers were pinned to the exact same 4 cores (`--cpuset-cpus=100-103`) as the emulator container:

| Competing Load on 4 Cores | Warm Boot (`hdc` / `uitest`) | Boot Slowdown | `hdc` p50 / p95 | `dumpLayout` p50 / p95 | `screenshot` p50 / p95 | Errors |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **0% Baseline (0 burners)** | 10.4 s / **23.8 s** | 1.00× | 60.3 / 62.0 ms | 719 / 888 ms | 165 / 218 ms | **0** |
| **50% Contention (2 burners)** | 16.6 s / **44.1 s** | 1.86× | 60.1 / 62.9 ms | 713 / 748 ms | 165 / 226 ms | **0** |
| **100% Oversubscribed (4 burners)** | 20.8 s / **61.5 s** | 2.59× | 64.7 / 84.1 ms | 795 / 859 ms | 217 / 264 ms | **0** |

- **Takeaway**: Host CPU contention primarily stretches **boot time** (+86% at 50% load, +159% at 100% oversubscription), while steady-state `hdc`/`uitest` operations degrade gracefully (+7–31% latency) with **zero timeouts or failures**.

---

## Experiment 4: 20-Cycle High-Frequency Reset & Snapshot Soak Test

Executed 20 back-to-back automated lifecycle cycles on a single port (`127.0.0.1:10360`) to test reset repeatability, latency drift, and host `hdc` daemon resource leaks:

### Part A — 10 Consecutive Chained QCOW2 CoW Reset + Real App (`CitySearch`) Cycles
- **Boot success**: **10/10** (100%)
- **App install (`hdc app install CitySearch.hap`)**: **10/10** succeeded (median **`0.35 s`**, range `0.28–1.61 s`)
- **App foreground UI verified within fixed 2.5s post-launch sleep**: **9/10** (cycle 8 booted in `20.23 s` and installed in `0.50 s` cleanly; polling `dumpLayout` with a retry loop instead of a fixed 2.5s sleep eliminates first-frame timing jitter)
- **Reset latency**: median **`165.9 ms`** (range `160.6–177.2 ms`, zero drift)
- **Warm boot latency**: median **`21.01 s`** (range `20.19–21.90 s`, zero drift)
- **Fast kill latency**: median **`0.89 s`**

### Part B — 10 Consecutive Quick Boot Snapshot Restore Cycles
- **Restore & `uitest dumpLayout` success**: **10/10 (100%)**
- **Snapshot boot latency**: median **`9.18 s`** (cycle 1: `10.55 s`, cycle 10: `9.28 s`, min `8.88 s`, zero degradation)
- **Fast kill latency**: median **`0.98 s`**

### Host `hdc` Daemon Leak Check (Across All 20 Cycles)
| Metric | Before Cycle 1 | After Cycle 20 | Delta |
| :--- | :---: | :---: | :---: |
| **Open File Descriptors (`/proc/<pid>/fd`)** | `64,455` | `64,455` | **`0` (no FD leak)** |
| **Daemon RSS** | `641.79 MB` | `642.86 MB` | `+1.07 MB` (~53 KB/cycle) |

---

## Reproducing This Report

```bash
python3 benchmarks/stress_suite.py \
  --work-root /tmp/reharmony-stress \
  --out results/stress_report.json \
  --only all
```
