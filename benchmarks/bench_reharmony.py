#!/usr/bin/env python3
"""
ReHarmony Performance & Feature Benchmark Suite.

Reuses and extends the measurement methodology from hotbench_measure.py and benchmark.py:
  - Cold boot vs Quick Boot snapshot restore time (boot-to-hdc and boot-to-uitest)
  - Software rendering (Mesa llvmpipe) vs NVIDIA GPU hardware EGL (EGL_PLATFORM_DEVICE_EXT)
  - Instant QCOW2 CoW cloning & instant reset timing + disk delta verification
  - On-demand memory footprint (2G vs 4G) & multi-instance RSS/PSS/KSM mergeability
  - UI interaction latency & CPU usage under software vs GPU rendering
"""

import argparse
import json
import os
import re
import statistics
import subprocess
import time
from pathlib import Path

HDC_BIN = os.environ.get("HDC_BIN", "hdc")
REPO_DIR = Path(__file__).resolve().parent.parent
CTL_BIN = str(REPO_DIR / "scripts" / "reharmony-ctl.sh")


def run_cmd(args, env=None, timeout=60, check=False):
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    try:
        p = subprocess.run(
            args,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
            env=full_env,
        )
        if check and p.returncode != 0:
            raise RuntimeError(f"Command failed ({p.returncode}): {args}\n{p.stdout}")
        return p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        return 124, (e.stdout or "") if isinstance(e.stdout, str) else ""


def container_emu_pid(container_name):
    rc, out = run_cmd(["docker", "top", container_name, "-eo", "pid,args"], timeout=10)
    if rc != 0:
        return None
    for line in out.splitlines()[1:]:
        if "/Emulator " in line and "-start " in line:
            parts = line.strip().split(None, 1)
            if parts and parts[0].isdigit():
                return int(parts[0])
    return None


def sample_container_mem(container_name):
    res = {}
    rc, out = run_cmd(
        [
            "docker",
            "exec",
            container_name,
            "bash",
            "-c",
            "p=$(pgrep -f '/opt/reharmony/emulator/Emulator -start' | head -n 1); "
            "[ -n \"$p\" ] && cat /proc/$p/smaps_rollup && echo '---MG---' && grep -c 'VmFlags:.* mg' /proc/$p/smaps",
        ],
        timeout=10,
    )
    if rc != 0:
        return res
    parts = out.split("---MG---")
    s = parts[0]
    for k, v in re.findall(r"^(Rss|Pss|Private_Clean|Private_Dirty|Shared_Clean|Shared_Dirty):\s+(\d+)", s, re.M):
        res[k + "_MB"] = round(int(v) / 1024.0, 1)
    if len(parts) > 1:
        mg = parts[1].strip()
        if mg.isdigit():
            res["ksm_mergeable_vmas"] = int(mg)
    return res


def sample_proc_cpu_pct(pid, duration_s=5.0):
    def read_ticks():
        with open(f"/proc/{pid}/stat") as f:
            parts = f.read().rsplit(")", 1)[1].split()
            return int(parts[11]) + int(parts[12])  # utime + stime

    clk_tck = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
    try:
        t0 = time.monotonic()
        c0 = read_ticks()
        time.sleep(duration_s)
        t1 = time.monotonic()
        c1 = read_ticks()
        return round(((c1 - c0) / clk_tck) / max(t1 - t0, 0.01) * 100.0, 1)
    except OSError:
        return None


def parse_qemu_gl_info(instance_dir):
    qlog = Path(instance_dir) / "Log" / "qemu.log"
    info = {"gl_vendor": None, "gl_renderer": None, "gl_version": None, "egl_mode": None}
    if not qlog.is_file():
        return info
    txt = qlog.read_text(errors="replace")
    # Use the last boot's log entries
    for key, pat in [
        ("gl_vendor", r"gl vendor:(.+)"),
        ("gl_renderer", r"gl renderer:(.+)"),
        ("gl_version", r"gl version:(.+)"),
    ]:
        matches = re.findall(pat, txt)
        if matches:
            info[key] = matches[-1].strip()
    if "GBM EGL initialized successfully" in txt:
        info["egl_mode"] = "gbm"
    elif "surfaceless EGL initialized" in txt:
        info["egl_mode"] = "surfaceless/device"
    return info


def wait_boot_stages(port, timeout_s=240):
    target = f"127.0.0.1:{port}"
    run_cmd([HDC_BIN, "tconn", target, "-remove"], timeout=5)
    t0 = time.monotonic()
    hdc_sec = None
    bm_sec = None
    uitest_sec = None
    while time.monotonic() - t0 < timeout_s:
        run_cmd([HDC_BIN, "tconn", target], timeout=5)
        _, targets = run_cmd([HDC_BIN, "list", "targets", "-v"], timeout=5)
        if re.search(rf"{re.escape(target)}\s+.*Connected", targets):
            if hdc_sec is None:
                hdc_sec = round(time.monotonic() - t0, 2)
            if bm_sec is None:
                _, bm = run_cmd([HDC_BIN, "-t", target, "shell", "bm", "dump", "-a"], timeout=8)
                if "com.huawei.hmos." in bm and ("ID: 100:" in bm or "ID: 0:" in bm):
                    bm_sec = round(time.monotonic() - t0, 2)
            run_cmd([HDC_BIN, "-t", target, "shell", "power-shell", "wakeup"], timeout=5)
            run_cmd([HDC_BIN, "-t", target, "shell", "power-shell", "setmode", "602"], timeout=5)
            run_cmd([HDC_BIN, "-t", target, "shell", "uitest", "uiInput", "swipe", "640", "2600", "640", "400", "2000"], timeout=8)
            _, ui = run_cmd(
                [HDC_BIN, "-t", target, "shell", "uitest", "dumpLayout", "-p", f"/data/local/tmp/bench_{port}.json"],
                timeout=20,
            )
            if "DumpLayout saved" in ui:
                uitest_sec = round(time.monotonic() - t0, 2)
                break
        else:
            run_cmd([HDC_BIN, "tconn", target, "-remove"], timeout=5)
        time.sleep(2)
    return {"hdc_ready_s": hdc_sec, "bm_ready_s": bm_sec, "uitest_ready_s": uitest_sec}


def benchmark_ui_ops(port, pid, n_iters=6):
    target = f"127.0.0.1:{port}"
    dump_ms = []
    swipe_ms = []
    shot_ms = []

    # Measure idle CPU first
    idle_cpu = sample_proc_cpu_pct(pid, 4.0) if pid else None

    # Active UI workload + CPU measurement
    clk_tck = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
    def read_ticks():
        with open(f"/proc/{pid}/stat") as f:
            parts = f.read().rsplit(")", 1)[1].split()
            return int(parts[11]) + int(parts[12])

    c0 = read_ticks() if pid else 0
    t_work0 = time.monotonic()

    for i in range(n_iters):
        t0 = time.monotonic()
        run_cmd([HDC_BIN, "-t", target, "shell", "uitest", "uiInput", "swipe", "640", "1800", "640", "800", "1200"], timeout=15)
        swipe_ms.append(round((time.monotonic() - t0) * 1000, 1))

        t0 = time.monotonic()
        run_cmd([HDC_BIN, "-t", target, "shell", "uitest", "dumpLayout", "-p", f"/data/local/tmp/ui_{i}.json"], timeout=15)
        dump_ms.append(round((time.monotonic() - t0) * 1000, 1))

        t0 = time.monotonic()
        run_cmd([HDC_BIN, "-t", target, "shell", "snapshot_display", "-f", f"/data/local/tmp/shot_{i}.jpeg"], timeout=15)
        shot_ms.append(round((time.monotonic() - t0) * 1000, 1))

    active_cpu = None
    if pid:
        try:
            c1 = read_ticks()
            t_work1 = time.monotonic()
            active_cpu = round(((c1 - c0) / clk_tck) / max(t_work1 - t_work0, 0.01) * 100.0, 1)
        except OSError:
            pass

    return {
        "idle_cpu_pct": idle_cpu,
        "active_ui_cpu_pct": active_cpu,
        "swipe_latency_ms_median": round(statistics.median(swipe_ms), 1) if swipe_ms else None,
        "dump_layout_ms_median": round(statistics.median(dump_ms), 1) if dump_ms else None,
        "screenshot_ms_median": round(statistics.median(shot_ms), 1) if shot_ms else None,
        "raw": {"swipe_ms": swipe_ms, "dump_ms": dump_ms, "shot_ms": shot_ms},
    }


def dir_size_mb(path):
    rc, out = run_cmd(["du", "-sm", str(path)], timeout=15)
    if rc == 0 and out.strip():
        return int(out.strip().split()[0])
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", default="rognn/reharmony:7.0.0")
    ap.add_argument("--data-root", default=str(Path.home() / "reharmony-bench"))
    ap.add_argument("--modes", default="sw,nvidia", help="Comma-separated GPU modes to compare")
    ap.add_argument("--gpu-index", default="0", help="NVIDIA GPU index for hardware EGL mode")
    ap.add_argument("--out", default=str(REPO_DIR / "results" / "benchmark_report.json"))
    ap.add_argument("--skip-pool", action="store_true")
    args = ap.parse_args()

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    data_root = Path(args.data_root)
    data_root.mkdir(parents=True, exist_ok=True)

    report = {"image": args.image, "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"), "modes": {}, "memory_tiers": {}, "cow_lifecycle": {}, "pool": {}}
    base_env = {"REHARMONY_IMAGE": args.image, "REHARMONY_DATA_ROOT": str(data_root), "REHARMONY_GPU_INDEX": str(args.gpu_index)}

    modes = [m.strip() for m in args.modes.split(",") if m.strip()]
    for idx, mode in enumerate(modes):
        name = f"bench_{mode}"
        port = 10110 + idx
        env = {**base_env, "REHARMONY_GPU_MODE": mode, "REHARMONY_MEMORY_GB": "4"}
        inst_dir = data_root / "instances" / name

        # Clean previous
        run_cmd([CTL_BIN, "kill", name], env=env)
        run_cmd(["rm", "-rf", str(inst_dir), str(data_root / "instances" / f"{name}.ini")])

        print(f"\n=== [{mode}] Cold Boot Benchmark ({name} on :{port}) ===", flush=True)
        run_cmd([CTL_BIN, "start", name, str(port), "coldboot"], env=env, check=True)
        cold_timing = wait_boot_stages(port, timeout_s=300)
        time.sleep(5)
        pid = container_emu_pid(f"reharmony-{name}")
        cold_mem = sample_container_mem(f"reharmony-{name}")
        gl_info = parse_qemu_gl_info(inst_dir)
        ui_perf = benchmark_ui_ops(port, pid, n_iters=6) if cold_timing["uitest_ready_s"] else {}

        # Write persistence marker before snapshot stop
        target = f"127.0.0.1:{port}"
        run_cmd([HDC_BIN, "-t", target, "shell", "sh -c 'mkdir -p /data/local/tmp/reharmony && echo persist_ok > /data/local/tmp/reharmony/marker'"], timeout=10)

        print(f"=== [{mode}] Graceful Stop (Save Quick Boot Snapshot) ===", flush=True)
        t_stop0 = time.monotonic()
        run_cmd([CTL_BIN, "stop", name, "0"], env=env, timeout=90)
        stop_save_s = round(time.monotonic() - t_stop0, 2)
        disk_after_cold_mb = dir_size_mb(inst_dir)
        has_ram_bin = (inst_dir / "ram.bin").is_file()
        ram_bin_mb = round((inst_dir / "ram.bin").stat().st_size / (1024 * 1024), 1) if has_ram_bin else 0

        print(f"=== [{mode}] Quick Boot Snapshot Restore ({name} on :{port}) ===", flush=True)
        run_cmd([CTL_BIN, "start", name, str(port), "snapshot"], env=env, check=True)
        snap_timing = wait_boot_stages(port, timeout_s=150)
        pid_snap = container_emu_pid(f"reharmony-{name}")
        snap_mem = sample_container_mem(f"reharmony-{name}")
        _, marker_out = run_cmd([HDC_BIN, "-t", target, "shell", "cat /data/local/tmp/reharmony/marker"], timeout=10)
        marker_ok = "persist_ok" in marker_out

        # Fast kill stop timing
        t_kill0 = time.monotonic()
        run_cmd([CTL_BIN, "kill", name], env=env, timeout=30)
        fast_stop_s = round(time.monotonic() - t_kill0, 2)

        report["modes"][mode] = {
            "gl_info": gl_info,
            "cold_boot": cold_timing,
            "cold_mem": cold_mem,
            "ui_perf": ui_perf,
            "snapshot_save_stop_s": stop_save_s,
            "has_ram_bin": has_ram_bin,
            "ram_bin_mb": ram_bin_mb,
            "disk_after_cold_mb": disk_after_cold_mb,
            "snapshot_boot": snap_timing,
            "snapshot_mem": snap_mem,
            "snapshot_marker_persisted": marker_ok,
            "fast_kill_stop_s": fast_stop_s,
        }
        print(json.dumps({mode: report["modes"][mode]}, indent=2), flush=True)

    # CoW Golden Clone & Reset Benchmark + 3-instance pool
    if not args.skip_pool:
        print("\n=== CoW Golden Clone, Instant Reset & 3-Instance Pool ===", flush=True)
        golden_mode = "nvidia" if "nvidia" in report["modes"] and report["modes"]["nvidia"]["cold_boot"]["uitest_ready_s"] else modes[0]
        src_inst = data_root / "instances" / f"bench_{golden_mode}"
        gdir = data_root / "golden" / "golden-hm7"
        run_cmd(["rm", "-rf", str(gdir)])
        run_cmd(["cp", "-a", str(src_inst), str(gdir)], check=True)
        run_cmd(["chmod", "a-w", str(gdir / "userdata.img.qcow2")])

        env_cow = {**base_env, "REHARMONY_GPU_MODE": golden_mode, "CLONE_RAM_SNAPSHOT": "0"}
        # Measure CoW clone without copying 2.5GB ram.bin (chained QCOW2 warm coldboot)
        t0 = time.monotonic()
        run_cmd([CTL_BIN, "clone", "cow_test", str(gdir)], env=env_cow, check=True)
        cow_clone_ms = round((time.monotonic() - t0) * 1000, 1)
        cow_disk_mb = dir_size_mb(data_root / "instances" / "cow_test")

        # Boot chained QCOW2 clone to prove HarmonyOS Emulator works directly with chained backing file!
        run_cmd([CTL_BIN, "start", "cow_test", "10120", "coldboot", str(gdir)], env=env_cow, check=True)
        cow_boot = wait_boot_stages(10120, timeout_s=240)
        # Also test 2 GB on-demand memory tier using chained CoW clone
        run_cmd([CTL_BIN, "kill", "cow_test"], env=env_cow)
        env_2g = {**env_cow, "REHARMONY_MEMORY_GB": "2"}
        run_cmd([CTL_BIN, "start", "cow_test", "10120", "coldboot", str(gdir)], env=env_2g, check=True)
        boot_2g = wait_boot_stages(10120, timeout_s=240)
        time.sleep(4)
        pid_2g = container_emu_pid("reharmony-cow_test")
        mem_2g = sample_container_mem("reharmony-cow_test")
        report["memory_tiers"]["2GB_configured"] = {"boot": boot_2g, "mem": mem_2g}
        # Measure instant reset
        t0 = time.monotonic()
        run_cmd([CTL_BIN, "reset", "cow_test"], env=env_cow, check=True)
        cow_reset_ms = round((time.monotonic() - t0) * 1000, 1)
        cow_reset_disk_mb = dir_size_mb(data_root / "instances" / "cow_test")
        report["cow_lifecycle"] = {
            "golden_mode": golden_mode,
            "cow_clone_ms": cow_clone_ms,
            "cow_clone_disk_mb": cow_disk_mb,
            "cow_chained_qcow2_boot": cow_boot,
            "cow_reset_ms": cow_reset_ms,
            "cow_reset_disk_mb": cow_reset_disk_mb,
        }

        # 3-instance concurrent pool using snapshot clones
        env_pool = {**base_env, "REHARMONY_GPU_MODE": golden_mode, "CLONE_RAM_SNAPSHOT": "1"}
        t_pool0 = time.monotonic()
        run_cmd([CTL_BIN, "pool-up", "3", "10121"], env=env_pool, timeout=420, check=True)
        pool_ready_s = round(time.monotonic() - t_pool0, 2)
        time.sleep(5)
        pool_stats = []
        for i in range(1, 4):
            cname = f"reharmony-pool0{i}"
            pid_i = container_emu_pid(cname)
            pool_stats.append({
                "name": f"pool0{i}",
                "pid": pid_i,
                "mem": sample_container_mem(cname),
                "disk_mb": dir_size_mb(data_root / "instances" / f"pool0{i}"),
            })
        run_cmd([CTL_BIN, "pool-down", "1"], env=env_pool, timeout=60)
        report["pool"] = {"instances": 3, "total_ready_s": pool_ready_s, "details": pool_stats}

    out_path.write_text(json.dumps(report, indent=2))
    print(f"\nSaved full benchmark report to {out_path}", flush=True)


if __name__ == "__main__":
    main()
