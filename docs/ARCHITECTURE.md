# ReHarmony Architecture & Route Analysis

## 1. Route Selection: Route A vs. Route B

### Route A: True HarmonyOS Containerization (Shared Host Linux Kernel, Redroid-style)

We audited the official HarmonyOS 7.0.0 (`phone_all_x86`, API 26, `7.0.0.107(SP8)`) kernel (`Linux 5.10.210`, built with OHOS BiSheng clang 15.0.4), `ramdisk.img`, and boot traces to evaluate running HarmonyOS / OpenHarmony userspace directly in a container sharing the host Linux kernel (analogous to Redroid on Android).

**Concrete kernel-level blockers on unmodified Linux hosts (Ubuntu 20.04 / 5.15, 22.04 / 6.8, 24.04 / 6.8):**

| Subsystem | HarmonyOS Guest Kernel Requirement | Standard Linux Host (5.15 / 6.8) | Containerizable without Host Kernel Patch? |
| :--- | :--- | :--- | :--- |
| **AccessToken (`access_token_id`)** | Mandatory `/dev/access_token_id` driver storing `tokenid` / `ftokenid` directly inside kernel `struct task_struct`. Used by SAMGR, `appspawn`, `ability_manager_service`, and every app process. | Absent; modifying `struct task_struct` cannot be done via an out-of-tree kernel module (DKMS). | **No** |
| **OHOS Binder** | Patched binder driver propagating `access_token_id` and OHOS security contexts across IPC transactions. | Mainline binderfs lacks OHOS `tokenid` extensions. | **No** |
| **Distributed FS (`hmdfs` / `sharefs`)** | Custom HarmonyOS kernel filesystems mounted by `storage_daemon` for `/mnt/hmdfs/100/account/merge_view` and app EL1/EL2 sandboxes. | Absent in mainline Linux. | **No** |
| **Shared Memory (`ashmem`)** | Guest kernel initializes `ashmem` (`/dev/ashmem`), used by OHOS native services alongside `memfd`. | Removed from mainline Linux since 5.18 (absent on Ubuntu 6.8 hosts). | **No** (on Linux >= 5.18) |
| **QoS & Security (`qos_ctrl`, `xpm`, SELinux)** | `/dev/auth_ctrl`, thread QoS syscalls/procfs, Executable Permission Management, and mandatory HarmonyOS SELinux policy (`/vendor/etc/selinux/prebuild_sepolicy/developer_policy`) loaded in enforcing mode by PID 1. | Host cannot load HarmonyOS SELinux policy without breaking host OS; `qos_ctrl`/`xpm` absent. | **No** |
| **Graphics (`teleport_express` / `express_gpu`)** | Official HarmonyOS 7.0.0 RenderService / ArkUI EGL stack talks to Huawei's custom PCI/char device `/dev/express_gpu` (and `/dev/express_*` for touchscreen, camera, battery, sensors). | Absent on host kernel; no Wayland/DRM Mesa userspace driver exists in closed HarmonyOS 7.0.0 system image. | **No** |

**Verdict on Route A:**
Unlike Android (where AOSP userspace runs on stock Linux kernels with only `binderfs` + `memfd` + SwiftShader/Mesa in Redroid), real HarmonyOS 7.0.0 / OpenHarmony userspace depends on invasive in-kernel `task_struct` modifications (`access_token_id`), custom filesystems (`hmdfs`), OHOS-patched `binder`, and custom `express_gpu` device drivers. Deploying Route A across heterogeneous hosts (`enine` Ubuntu 22.04/6.8, `lab` Ubuntu 20.04/5.15, `a100` Ubuntu 24.04/6.8) is **not viable without replacing and rebooting every host's kernel**—and even with a custom kernel, HarmonyOS NEXT/7.0.0's `express_gpu` graphics stack still requires the QEMU/Teleport host backend.

---

### Route B: Lightweight KVM Virtualization in Docker (`ReHarmony`) — Selected Architecture

By running the stripped official HarmonyOS `Emulator` (QEMU + KVM + Teleport Express) inside a minimal Docker container with `/dev/kvm`, we achieve:
- **100% unmodified HarmonyOS 7.0.0 (API 26) compatibility** for real HarmonyOS NEXT/7.0.0 `.hap` applications.
- **Zero host kernel modifications** — works identically across Ubuntu 20.04 (5.15), 22.04 (6.8), and 24.04 (6.8) hosts with `/dev/kvm`.
- **Container-native deployment** — standard `docker run` / `docker compose`, isolated container networking (`-p <host_port>:10000`), independent instance volumes, and Docker Hub distribution.

## 2. Key Performance Optimizations in ReHarmony

1. **Headless Execution (`-noWindow` + `reharmony_egl.so`)**:
   - Eliminates Xvfb, X11 server, and Qt GUI windows.
   - Enhances the original `egl_headless_fix.c` (`EGL_PBUFFER_BIT` fallback) with multi-backend headless EGL selection:
     - `REHARMONY_GPU_MODE=nvidia` / `auto`: intercepts surfaceless EGL initialization and binds directly to NVIDIA hardware GPU via `EGL_PLATFORM_DEVICE_EXT` (`libEGL_nvidia.so.0`) or GBM (`/dev/dri/renderD128`) when available.
     - `REHARMONY_GPU_MODE=sw`: forces Mesa `llvmpipe` surfaceless software rendering on CPU-only machines.
2. **Minimal Runtime Image & Stripped Dependencies**:
   - Extracts only the essential HarmonyOS `Emulator` binary, required Qt5/FFmpeg shared libs, `pc-bios`, minimal plugins, and `hdc` (~200 MB) from the 8.0 GB DevEco Command-Line Tools package (~97% reduction).
   - Built on `debian:bookworm-slim` (`glibc 2.36` satisfies the binary's `GLIBC_2.27` requirement) with only required shared libraries and `qemu-img` / `socat`.
   - Two Docker targets:
     - `runtime` (~400 MB): minimal emulator runtime + CLI; mounts read-only host system images (`/opt/reharmony/images:ro`).
     - `full` (`reharmony:7.0.0`): embeds read-only HarmonyOS 7.0.0 `phone_all_x86` system images in an immutable Docker image layer, automatically shared across all containers via OverlayFS (zero per-container image duplication!).
3. **Read-Only Shared System Images & QCOW2 Copy-on-Write**:
   - Base `system.img` (3.5 GB), `sys_prod.img` (801 MB), `vendor.img` (201 MB), and `userdata.img` (100 MB) remain strictly read-only and shared across all instances.
   - Each instance stores only tiny 196 KB QCOW2 overlays (`system.img.qcow2`, `sys_prod.img.qcow2`, `vendor.img.qcow2`) and its own incremental `userdata.img.qcow2`.
   - **Instant CoW Clone & Reset**: Supports chained QCOW2 backing files (`qemu-img create -f qcow2 -F qcow2 -b <golden_userdata> ...`) and reflinks (`cp --reflink=auto`) for sub-second cloning and resetting from a pre-warmed golden template.
4. **Quick Boot & Snapshot**:
   - Pre-warmed golden snapshot saves full VM + OpenGL state (`ram.bin` + `userdata.img.qcow2`), reducing startup from ~100s cold boot to ~10-20s warm snapshot boot.
5. **On-Demand Memory & Shared Read-Only Memory Pages (KSM)**:
   - QEMU allocates guest RAM lazily on demand (4 GB configured guest RAM uses ~1.9–2.6 GB RSS; 2–3 GB configs reduce footprint further).
   - Guest kernel `express_cache_free` (`free.memory.page=on`) returns freed guest memory pages to the host.
   - QEMU runs with `mem-merge=on` (`MADV_MERGEABLE`), enabling Linux KSM (`/sys/kernel/mm/ksm/run=1`) to deduplicate identical read-only guest OS pages across concurrent instances.
6. **Multi-Instance Isolation & Port Bridging**:
   - Each container runs with an isolated `/data/instances/<name>` volume and unique device UUID.
   - Internal `socat` bridges `0.0.0.0:10000` -> `127.0.0.1:10001` (internal Emulator HDC port) so multiple containers run concurrently under standard Docker bridge networking (`-p 10011:10000`, `-p 10012:10000`, ...) without `--network host` conflicts.
