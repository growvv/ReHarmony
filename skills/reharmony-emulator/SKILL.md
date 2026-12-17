---
name: reharmony-emulator
description: 在启动、停止、克隆、重置、排障或编排 ReHarmony 鸿蒙 HarmonyOS 7.0.0 KVM Docker 模拟器（包括 docker run、docker-compose.yml、reharmony-ctl.sh、hdc/uitest 自动化测试）时必须调用此技能。规范 /dev/kvm 与 GPU/软件渲染选择、非 root 卷映射、端口回环绑定、最小内存档（>=3GB）、优雅停止保存 Quick Boot 快照（断开 hdc 防止 express_bridge 挂起）以及 hdc + uitest 启动就绪门禁。触发词：reharmony、rognn/reharmony、鸿蒙模拟器、HarmonyOS 模拟器、HarmonyOS Docker、启动鸿蒙、停止鸿蒙、hdc、uitest。
---

# ReHarmony 鸿蒙模拟器启动与停止规范

本技能指导 Agent 安全、高效地在 Linux 宿主机上启动、验收、操作、快照保存与停止基于 ReHarmony 的无界面（Headless）HarmonyOS 7.0.0（API 26，`x86_64`）KVM Docker 模拟器。

> 以下 `SKILL_DIR` 指向当前加载的 `SKILL.md` 所在目录（AGY 默认 `~/.agents/skills/reharmony-emulator`，Claude Code 默认 `~/.claude/skills/reharmony-emulator`）。

---

## 一、推荐镜像与架构选型

| 镜像标签 | 体积 | 适用场景 |
| :--- | :---: | :--- |
| `rognn/reharmony:7.0.0`（或 `:latest` / 本地 `reharmony:7.0.0`） | ~5.37 GB | **开箱即用**：内置只读 HarmonyOS 7.0.0 系统镜像层（多容器通过 OverlayFS 自动共享，不重复占用磁盘） |
| `rognn/reharmony:runtime`（或本地 `reharmony:runtime`） | ~532 MB | **极简运行时**：需通过 `-v <host_images>:/opt/reharmony/images:ro` 挂载宿主机共享只读系统镜像 |

---

## 二、强制规则（Must-Follow）

1. **必须挂载 `/dev/kvm` 并使用非 root 用户映射**
   - 必须传递 `--device /dev/kvm`，并使用 `--user "$(id -u):$(id -g)" --group-add "$(stat -c %g /dev/kvm)"`，确保挂载到宿主机的实例数据目录归属当前用户，便于直接重置和清理。
   - 不要使用 `--privileged`，也不要使用 `--network host`。

2. **端口仅绑定回环地址**
   - ❌ 禁止暴露到公网：`0.0.0.0:10010:10000`。
   - ✅ 仅绑定回环：`-p 127.0.0.1:<host_port>:10000`（容器内部自动由 `socat` 将 `0.0.0.0:10000` 延迟桥接到模拟器的 `127.0.0.1:10001`）。

3. **内存下限 `MEMORY_GB >= 3`**
   - 实测 `MEMORY_GB=2` 会导致 guest OOM 无法拉起 `sceneboard`/`uitest`；**最小稳定档为 `3` GB，推荐 `4` GB**。
   - 多实例场景建议开启宿主机 Linux KSM（`/sys/kernel/mm/ksm/run=1`），QEMU 默认已标记 `MADV_MERGEABLE`，可自动合并 ~32% 物理内存。

4. **智能选择 GPU 硬件加速 vs 软件渲染（避免撞车满载 GPU）**
   - `check.sh preflight` 与 `reharmony-ctl.sh` 的 `REHARMONY_GPU_MODE=auto` 会自动探测 `nvidia-smi`：仅当存在满足 **`utilization < 50%` 且 `显存占用 < 85%` 且 `空闲显存 >= 2048 MiB`** 的空闲卡时启用 NVIDIA 硬件加速（UI 活跃 CPU 降 5.3 倍，显存仅占 ~113–315 MiB）。
   - 若宿主机无 GPU，或所有 GPU 均已被推理/训练任务占掉 >=85% 显存或 >=50% 算力：**自动回退 `REHARMONY_GPU_MODE=sw`**（Mesa `llvmpipe`）；多实例软件渲染且不强依赖 2K 屏时，推荐叠加 `REHARMONY_SCREEN_CONFIG="720 1600 320 6.2"`（截屏快 31.6%、JPEG 体积降 57%、CPU 降 17%）。

5. **启动必须经过 `hdc + uitest` 就绪门禁**
   - `docker ps` 显示 `Up` 或 `hdc list targets` 显示 `Connected` **均不代表 UI 就绪**。
   - 必须唤醒屏幕、上滑解锁并验证 `uitest dumpLayout` 返回 `DumpLayout saved` 后才可安装应用或执行 UI 测试。

6. **停止必须区分「优雅停止（保存 Quick Boot 快照）」与「快速强杀」**
   - **优雅停止（推荐，下次启动 7–11s 恢复）**：必须**先断开宿主机 `hdc` 连接**（`hdc tconn 127.0.0.1:<port> -remove`），再执行 `docker stop -t 60 <container>`。容器内 `cleanup()` 会自动 `hdc kill` 并关闭 `socat` 释放 `express_bridge` socket，等待 `Emulator -stop` 写完 `ram.bin` 后退出。
   - **快速停止（不保存快照，<1s）**：执行 `docker rm -f <container>` 并清理宿主机 `hdc tconn 127.0.0.1:<port> -remove`。

7. **存储介质门禁与多实例隔离（严禁机械盘跑并发实例）**
   - 每个容器必须使用**独立的宿主机实例目录**（`-v <dir>/<name>:/data/instances`），禁止两个运行中容器共用同一实例名/目录。
   - **严禁将活跃实例目录放在高负载机械硬盘（`ROTA=1`）上**：`check.sh preflight <image> <port> <data_dir>` 会自动拦截机械盘（除非显式 `ALLOW_HDD=1`）。优先级：**NVMe/SSD > `/dev/shm`（`tmpfs`，需空闲 >= 20 GB，注意重启易失）>> 机械盘**。
   - **推荐混合模式（大内存服务器如 `lab` 最优解）**：将只读黄金模板持久化存放在磁盘 `REHARMONY_GOLDEN_ROOT=<disk_dir>/golden`，把运行期工作目录设在 `REHARMONY_DATA_ROOT=/dev/shm/reharmony-work` + `CLONE_RAM_SNAPSHOT=0`，每台链式克隆实例仅占 `/dev/shm` **~88 MB**，暖启仅需 ~21–30s 且支持 166 ms 秒级重置。
   - 多实例并发启动时每台错峰 `>= 5s`（`POOL_STAGGER=5`）；3 台以上常驻时建议在宿主机开启 Linux KSM（`echo 1 > /sys/kernel/mm/ksm/run`）再省 ~30% 物理内存。
   - 模拟器架构为 `x86_64`，纯 ArkTS 及 `x86_64` 编译的 `.hap` 可直接通过 `hdc app install` 安装；仅含 ARM64 原生 `.so` 的 `.hap` 会报 `code:9568347`。

---

## 三、标准操作流程

### 1. 启动前检查（Preflight — 必传目标数据目录以校验磁盘类型）

```bash
SKILL_DIR="${SKILL_DIR:-$HOME/.agents/skills/reharmony-emulator}"
IMAGE="${IMAGE:-rognn/reharmony:7.0.0}"
DATA_DIR="${DATA_DIR:-/dev/shm/reharmony-work}"   # 优先 NVMe/SSD 或空闲 /dev/shm，勿用机械盘
bash "$SKILL_DIR/check.sh" preflight "$IMAGE" 10010 "$DATA_DIR" || exit 1
```

### 2. 启动一个鸿蒙模拟器容器

**方式 A：直接使用 `docker run`（通用，推荐跨机/CI）**

```bash
NAME="hm0"
PORT="10010"
DATA_DIR="${HOME}/reharmony-data/${NAME}"
IMAGE="rognn/reharmony:7.0.0"
mkdir -p "$DATA_DIR"

# GPU 硬件加速模式（如无 GPU 或需软件渲染，去掉 --gpus 行并将 REHARMONY_GPU_MODE 改为 sw）
docker run -d \
  --name "reharmony-${NAME}" \
  --user "$(id -u):$(id -g)" \
  --group-add "$(stat -c %g /dev/kvm)" \
  --device /dev/kvm \
  --gpus "device=0" \
  --shm-size 1g \
  -p "127.0.0.1:${PORT}:10000" \
  -e "INSTANCE_NAME=${NAME}" \
  -e "MEMORY_GB=4" \
  -e "CPU_CORES=4" \
  -e "HOT_BOOT=true" \
  -e "BOOT_MODE=auto" \
  -e "REHARMONY_GPU_MODE=auto" \
  -e "SAVE_SNAPSHOT_ON_STOP=1" \
  -v "${DATA_DIR}:/data/instances" \
  "$IMAGE"
```

**方式 B：使用 Skill 内置编排 CLI（零外部路径依赖，支持黄金快照、350ms 链式 QCOW2 克隆/重置与并发池）**

```bash
SKILL_DIR="${SKILL_DIR:-$HOME/.agents/skills/reharmony-emulator}"
CTL="$SKILL_DIR/reharmony-ctl.sh"

# 单实例启停与等待就绪
REHARMONY_IMAGE=rognn/reharmony:7.0.0 REHARMONY_GPU_MODE=auto "$CTL" start hm0 10010
"$CTL" wait 10010
"$CTL" stop hm0    # 优雅停止并保存 Quick Boot 快照（fast kill 用 "$CTL" kill hm0）

# 黄金模板 + 毫秒级链式 CoW 克隆/重置 + 并发池（支持冷存黄金模板 + /dev/shm 内存盘运行）
REHARMONY_IMAGE=rognn/reharmony:7.0.0 \
REHARMONY_GOLDEN_ROOT="$HOME/reharmony-golden" \
REHARMONY_DATA_ROOT="/dev/shm/reharmony-work" \
  "$CTL" golden 10099

CLONE_RAM_SNAPSHOT=0 \
REHARMONY_GOLDEN_ROOT="$HOME/reharmony-golden" \
REHARMONY_DATA_ROOT="/dev/shm/reharmony-work" \
REHARMONY_SCREEN_CONFIG="720 1600 320 6.2" \
  "$CTL" pool-up 3 10021
"$CTL" pool-down
```

### 3. 等待就绪（Ready Gate）

```bash
# 容器内置 hdc，无需宿主机预先安装 DevEco SDK
bash "$SKILL_DIR/check.sh" ready "reharmony-${NAME}" 240 || exit 1
```

### 4. 连接、装包与 UI 自动化

```bash
# 方式 1：使用容器内置 hdc（零宿主机依赖）
docker exec "reharmony-${NAME}" hdc -t 127.0.0.1:10001 shell "uname -a; param get const.ohos.apiversion"
docker exec "reharmony-${NAME}" hdc -t 127.0.0.1:10001 shell "uitest dumpLayout -p /data/local/tmp/ui.json"
docker exec "reharmony-${NAME}" hdc -t 127.0.0.1:10001 shell "snapshot_display -f /data/local/tmp/screen.jpeg"

# 方式 2：使用宿主机 hdc 连接映射端口
hdc tconn "127.0.0.1:${PORT}"
hdc -t "127.0.0.1:${PORT}" app install /path/to/app.hap
hdc -t "127.0.0.1:${PORT}" shell "aa start -b <bundleName> -a <abilityName>"
```

### 5. 停止模拟器

**优雅停止（保存 Quick Boot 快照，下次 `BOOT_MODE=auto/snapshot` 约 7–11 秒启动）：**

```bash
bash "$SKILL_DIR/check.sh" stop "reharmony-${NAME}" "${PORT}"
```

等价手动命令：
```bash
hdc tconn "127.0.0.1:${PORT}" -remove 2>/dev/null || true
docker stop -t 60 "reharmony-${NAME}"
docker rm -f "reharmony-${NAME}"
```

**快速强制停止（不保存快照，<1 秒退出）：**

```bash
bash "$SKILL_DIR/check.sh" kill "reharmony-${NAME}" "${PORT}"
```

---

## 四、常见排障速查

| 现象 | 排查命令与处理 |
| :--- | :--- |
| `/dev/kvm` 不可访问 | 检查 `ls -l /dev/kvm`，确认传入 `--device /dev/kvm` 及 `--group-add "$(stat -c %g /dev/kvm)"` |
| 快照恢复后 `hdc` 连不上或 `glFenceSync` 超时 | 确认保存快照前已断开宿主机 `hdc tconn <ip>:<port> -remove`；若宿主机 NVIDIA 驱动（如 560.35.05）在 OpenGL 快照恢复阶段触发 `wait_for_express_sync: manual glFenceSync timeout`，改用 `BOOT_MODE=coldboot`（保留已有 `userdata.img.qcow2`，约 21–34s 暖启动）或切换 `REHARMONY_GPU_MODE=sw`（快照恢复约 7–9s） |
| `uitest dumpLayout` 返回空或被弹窗遮挡 | 检查 `dumpLayout` JSON 中是否存在系统权限弹窗（`Allow`/`允许`），先点击确认按钮再检测应用节点 |
| 确认实际走 GPU 还是 `llvmpipe` | `grep -E "gl vendor:|gl renderer:" "${DATA_DIR}/${NAME}/Log/qemu.log"` |
| `code:9568347` 安装失败 | 目标 `.hap` 仅含 ARM64 原生 `.so`，需改用纯 ArkTS 或包含 `x86_64` ABI 的 `.hap` |
