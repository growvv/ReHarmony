# ReHarmony Engineering Optimizations Deep-Dive

This document details every systems-level optimization engineered into **ReHarmony** to turn Huawei's 8.0 GB DevEco Command-Line Tools + HarmonyOS 7.0.0 Emulator into a lightweight, fast, high-density Docker runtime.

---

## 1. Runtime & Docker Image Pruning (8.5 GB → 532 MB, -93.7%)

### Problem
Huawei distributes the Linux Emulator inside the 8.0 GB `command-line-tools` bundle alongside unrelated build toolchains (`hvigor`, `arkts-lsp`, `codelinter`, `codescanner`, `ohpm`, C++/ArkTS SDK headers, JDK 17). Running it inside a full development container with Xvfb (`harmonyos-dev:ssh`, 510 MB) totaled **~8.5 GB** before even adding system images.

### Optimizations Implemented
1. **Binary & Library Extraction ([scripts/build-images.sh](../scripts/build-images.sh))**:
   - Extracted only the required runtime subset (~197 MB): `Emulator`, essential Qt5/FFmpeg shared libraries, `pc-bios/`, `plugins/`, `properties/`, `agreement/`, and `hdc` + `libusb_shared.so` (6.5 MB).
   - Excluded `emulator-crash-service` (17 MB), `translations/`, `hvigor`, `arkts-lsp`, `codelinter`, JDK, Python, and Xvfb/X11 servers.
2. **Minimal Base Image ([Dockerfile](../Dockerfile))**:
   - Audited `Emulator` and `hdc` ELF symbol requirements via `objdump -T`: maximum required symbol version is `GLIBC_2.27`.
   - Selected `debian:bookworm-slim` (75 MB, `glibc 2.36`) in a multi-stage build (`builder` compiles `reharmony_egl.so`; `runtime` installs only runtime shared libraries + `qemu-utils` + `socat`).
3. **Eliminating OverlayFS Copy-Up Layer Bloat (-141 MB in `runtime`, -4.6 GB in `full`)**:
   - Running `chmod 755` or `chmod -R` in a `RUN` step *after* `COPY` triggers OverlayFS copy-up, duplicating every modified file in a new layer (`135 MB` for `Emulator` + `6.4 MB` for `hdc` + `4.6 GB` for system images).
   - Setting file permissions and deduplicating `libz.so` / `libz.so.1` symlinks in the staging directory prior to `COPY` cut `reharmony:runtime` from **673 MB → 532 MB** and kept `reharmony:7.0.0` at an exact **5.37 GB** (`532 MB + 4.84 GB`, zero duplicate bytes).
4. **Two-Tier Distribution**:
   - `rognn/reharmony:runtime` (532 MB): mounts host read-only system images (`-v /path/to/images:/opt/reharmony/images:ro`).
   - `rognn/reharmony:7.0.0` (5.37 GB): embeds read-only system images in an immutable Docker image layer shared automatically across all containers via OverlayFS—zero per-container duplication.

---

## 2. Headless Execution & Adaptive NVIDIA GPU EGL Acceleration

### Problem
In `-noWindow` mode without X11/Xvfb, the HarmonyOS Emulator tries:
1. DRM/GBM (`try_egl_init_gbm` on `/dev/dri/renderD128` / `renderD129`), then
2. Headless surfaceless EGL (`try_egl_init_headless` via `EGL_PLATFORM_SURFACELESS_MESA`), then
3. `eglChooseConfig` *without* `EGL_SURFACE_TYPE` (defaulting to `EGL_WINDOW_BIT`, which fails with 0 configs on surfaceless displays).

Previously, `egl_headless_fix.c` patched `eglChooseConfig` with `EGL_PBUFFER_BIT`, enabling Mesa `llvmpipe` software rendering—which consumed **~320% CPU** (3.2 full cores) during active UI interactions.

### Optimizations Implemented ([preload/reharmony_egl.c](../preload/reharmony_egl.c))
1. **`eglGetProcAddress` + `eglGetPlatformDisplayEXT` Interception**:
   - Because `Emulator` resolves `eglGetPlatformDisplayEXT` dynamically via `eglGetProcAddress`, `reharmony_egl.so` intercepts `eglGetProcAddress("eglGetPlatformDisplayEXT")` and returns a wrapper.
   - When `REHARMONY_GPU_MODE=nvidia|auto` and `libEGL_nvidia.so.0` is mounted by `nvidia-container-toolkit`, the wrapper queries `eglQueryDevicesEXT`, skips software devices (`EGL_MESA_device_software`), and returns a hardware `EGL_PLATFORM_DEVICE_EXT` display (`REHARMONY_GPU_INDEX` selectable).
   - Ships GLVND ICD `/usr/share/glvnd/egl_vendor.d/10_nvidia.json` inside the container (silently ignored when NVIDIA drivers are absent on CPU-only hosts).
2. **Automatic Fallback (`REHARMONY_GPU_MODE=auto|nvidia|gbm|sw`)**:
   - On CPU-only hosts or `REHARMONY_GPU_MODE=sw`, skips GBM probing (`gbm_create_device` hook) and configures `LIBGL_ALWAYS_SOFTWARE=1` + `50_mesa.json`, falling back cleanly to Mesa `llvmpipe`.
3. **Measured Impact (RTX 5090 vs. Mesa `llvmpipe`)**:
   - Idle CPU: `93.7%` → **`29.7%`** (**3.15× lower**)
   - Active UI CPU: `319.6%` → **`60.3%`** (**5.30× lower**)
   - `uitest dumpLayout` median latency: `1,372 ms` → **`825 ms`** (**1.66× faster**)
   - VRAM overhead: only **~113 MiB** per emulator (works across RTX 5090, A800 80GB, A100 80GB with zero X11 or `/dev/dri` hacks).

---

## 3. Read-Only Shared Base Images & Chained QCOW2 CoW Cloning / Reset

### Problem
Copying a full system image (4.6 GB) or even a warmed `userdata.img.qcow2` (~880 MB) for every test instance or reset wastes gigabytes of disk and seconds of I/O.

### Optimizations Implemented ([scripts/reharmony-ctl.sh](../scripts/reharmony-ctl.sh), [scripts/reharmony-entrypoint.sh](../scripts/reharmony-entrypoint.sh))
1. **Read-Only Backing Files**:
   - `system.img` (3.5 GB), `sys_prod.img` (801 MB), and `vendor.img` (201 MB) stay strictly read-only. Each instance creates 196 KB QCOW2 overlays referencing them.
2. **Chained QCOW2 Golden Cloning (`clone` / `reset`)**:
   - Boot a single golden instance once (`reharmony-ctl.sh golden`), allow first-boot package extraction to finish, save and freeze `golden/userdata.img.qcow2` read-only (`chmod a-w`).
   - New instances or resets create a **chained QCOW2 overlay** (`qemu-img create -f qcow2 -F qcow2 -b /golden/userdata.img.qcow2 -u userdata.img.qcow2 <virtual_size>`) and rewrite `uuid` / `uniqueId`.
3. **Measured Impact**:
   - Clone latency: **`313–377 ms`**, initial disk usage **`1.0 MB`** (`userdata.img.qcow2` = **196 KB**, >5,000× smaller than copying base images).
   - Warm boot from chained CoW clone: **`29.4 s`** to `uitest` ready (vs. 134s cold HDD boot).
   - Instant reset latency: **`424 ms`** back to clean `1.0 MB` state.

---

## 4. Quick Boot Snapshots & `express_bridge` Clean Drain

### Problem
Cold-booting HarmonyOS 7.0.0 takes 44–142s depending on storage speed. While `Emulator` supports `-hotBoot true` and `-bootMode snapshot` (`ram.bin`), we discovered a critical failure mode: if any host or container `hdc` TCP client remains connected to `express_bridge` when `Emulator -stop` freezes guest RAM, restoring that snapshot later stalls `express_bridge` (`thread_context is null unique_id 2`, 60s timeout).

### Optimizations Implemented
1. **Deterministic Socket Drain on Shutdown**:
   - In `reharmony-entrypoint.sh` `cleanup()` (trapped on `SIGTERM`/`SIGINT`), ReHarmony runs `hdc kill` and terminates `socat` (closing all external & internal bridge sockets), waits briefly to drain, and *then* invokes `Emulator -stop` so QEMU writes a clean `ram.bin` snapshot.
2. **Measured Impact**:
   - Snapshot restore time to `uitest` ready: **`7.0 s`** (`a100`), **`9.2 s`** (`enine` SW), **`11.4 s`** (`enine` NVIDIA GPU) — **12–14.6× faster than cold boot**, with 100% verified filesystem & process state persistence.

---

## 5. On-Demand Memory & Linux KSM Shared Read-Only Memory Pages

### Optimizations & Findings
1. **On-Demand Guest RAM Allocation**:
   - KVM allocates host physical pages lazily as the guest touches them, and HarmonyOS `features.ini` enables `free.memory.page=on` (`express_cache_free` returns freed guest pages to the host).
   - Configured `4 GB` RAM consumes **`~2.95–3.05 GB` RSS**.
   - **Minimum Stable Tier**: Empirically verified `2 GB` OOMs before `sceneboard`; **`3 GB`** is the minimum stable full-UI tier (`~2.81–2.90 GB` RSS).
2. **Linux KSM (Kernel Samepage Merging)**:
   - Verified via `/proc/<emu_pid>/smaps` that QEMU marks **10 guest RAM VMAs** with `VmFlags: mg` (`MADV_MERGEABLE`) by default (`mem-merge=on`).
   - Enabling host KSM (`echo 1 > /sys/kernel/mm/ksm/run`, `pages_to_scan=2000`) across 3 concurrent 3 GB containers merged **2,524.7 MB** (`646,316` pages), cutting actual physical memory (PSS) from `2,861 MB` RSS to **`1,898–1,999 MB` PSS/container (-32% RAM)**.

---

## 6. Container Isolation, Deferred Port Bridging & Non-Root Volumes

1. **Deferred `socat` Loopback Bridge**:
   - Official `Emulator -hdcPort` binds only `127.0.0.1`. Starting `socat` on `0.0.0.0:10000` *before* `Emulator` opens `127.0.0.1:10001` causes premature TCP accept+reset, leaving host `hdc` stuck in stale half-open sessions.
   - `reharmony-entrypoint.sh` polls `/proc/net/tcp` (without opening dummy sockets) and launches `socat` only once `Emulator` enters `LISTEN` (`0A`). Combined with standard Docker bridge networking (`-p 127.0.0.1:<port>:10000`), unlimited containers run without `--network host` conflicts.
2. **Non-Root Container Mapping**:
   - Supports `--user "$(id -u):$(id -g)" --group-add "$(stat -c %g /dev/kvm)"` with automatic writable `HOME` fallback (`/tmp/reharmony-home-<uid>`) when Docker defaults `HOME=/` for arbitrary host UIDs, eliminating root-owned files on host bind volumes.
