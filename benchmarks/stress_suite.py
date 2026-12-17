#!/usr/bin/env python3
"""
ReHarmony Systematic Performance, Scaling, Load-Interference & Soak Benchmark Suite.

Experiments:
  1. exp1_tuning        : Resolution / vCPU / RAM / GPU-vs-SW configuration matrix
  2. exp2_scaling       : Multi-container concurrency scaling (N=1,2,4,8 GPU; N=1,2,4 SW)
                          measuring KSM physical RAM savings, CPU, VRAM, disk, and p50/p95/p99 UI latency
  3. exp3_load_storage  : Storage backend (tmpfs vs NVMe vs HDD) & controlled CPU contention
                          (0% / 50% / 100% competing load on pinned 4-core cpuset)
  4. exp4_soak          : 20-cycle high-frequency reset & app-test soak (10 chained QCOW2 CoW resets
                          + 10 Quick Boot snapshot restores), tracking latency drift & hdc daemon leaks
"""

import argparse
import concurrent.futures
import json
import math
import multiprocessing
import os
import re
import shutil
import signal
import statistics
import subprocess
import time
from pathlib import Path

HDC_BIN = os.environ.get("HDC_BIN", shutil.which("hdc") or "hdc")
CITYSEARCH_HAP = os.environ.get("TEST_HAP", "")
IMAGE = os.environ.get("REHARMONY_IMAGE", "rognn/reharmony:7.0.0")
GPU_IDS = [int(x) for x in os.environ.get("REHARMONY_GPU_IDS", "0").split(",") if x.strip()]
PIN_CORES = [int(x) for x in os.environ.get("REHARMONY_PIN_CORES", "0,1,2,3").split(",") if x.strip()]


def run(args, timeout=60, env=None):
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    try:
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout, env=full_env)
        return p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        return 124, (e.stdout or "") if isinstance(e.stdout, str) else "TIMEOUT"


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    idx = (len(s) - 1) * p / 100.0
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return round(s[lo], 1)
    return round(s[lo] + (s[hi] - s[lo]) * (idx - lo), 1)


def summarize_lat(vals):
    if not vals:
        return {"n": 0, "p50_ms": None, "p95_ms": None, "p99_ms": None, "mean_ms": None}
    return {
        "n": len(vals),
        "p50_ms": pct(vals, 50),
        "p95_ms": pct(vals, 95),
        "p99_ms": pct(vals, 99),
        "mean_ms": round(statistics.mean(vals), 1),
    }


def kvm_gid():
    return str(os.stat("/dev/kvm").st_gid)


def start_container(
    name,
    port,
    data_dir,
    gpu_mode="nvidia",
    gpu_index=2,
    mem_gb=4,
    cpu_cores=4,
    boot_mode="coldboot",
    screen_config="",
    golden_dir=None,
    cpuset=None,
):
    cname = f"reharmony-{name}"
    run(["docker", "rm", "-f", cname], timeout=20)
    Path(data_dir).mkdir(parents=True, exist_ok=True)
    cmd = [
        "docker", "run", "-d",
        "--name", cname,
        "--user", f"{os.getuid()}:{os.getgid()}",
        "--group-add", kvm_gid(),
        "--device", "/dev/kvm",
        "--shm-size", "1g",
        "-p", f"127.0.0.1:{port}:10000",
        "-e", f"INSTANCE_NAME={name}",
        "-e", f"MEMORY_GB={mem_gb}",
        "-e", f"CPU_CORES={cpu_cores}",
        "-e", "STORAGE_GB=6",
        "-e", "HOT_BOOT=true",
        "-e", f"BOOT_MODE={boot_mode}",
        "-e", f"REHARMONY_GPU_MODE={gpu_mode}",
        "-e", "REHARMONY_GPU_INDEX=0",
        "-v", f"{data_dir}:/data/instances",
    ]
    if screen_config:
        cmd += ["-e", f"SCREEN_CONFIG={screen_config}"]
    if golden_dir:
        cmd += ["-v", f"{golden_dir}:/golden:ro"]
    if gpu_mode == "nvidia":
        cmd += ["--gpus", f"device={gpu_index}", "-e", "NVIDIA_DRIVER_CAPABILITIES=graphics,utility,compute"]
    if cpuset:
        cmd += ["--cpuset-cpus", cpuset]
    cmd.append(IMAGE)
    rc, out = run(cmd, timeout=30)
    if rc != 0:
        raise RuntimeError(f"docker run failed for {cname}: {out}")
    return cname


def stop_container(name, port=None, save_snapshot=False):
    cname = f"reharmony-{name}"
    if port is not None:
        run([HDC_BIN, "tconn", f"127.0.0.1:{port}", "-remove"], timeout=5)
    t0 = time.monotonic()
    if save_snapshot:
        run(["docker", "exec", cname, "hdc", "kill"], timeout=8)
        time.sleep(2)
        run(["docker", "stop", "-t", "60", cname], timeout=75)
    run(["docker", "rm", "-f", cname], timeout=20)
    return round(time.monotonic() - t0, 2)


def wait_ready(port, timeout_s=240, unlock_w=1280, unlock_h=2832):
    target = f"127.0.0.1:{port}"
    run([HDC_BIN, "tconn", target, "-remove"], timeout=5)
    t0 = time.monotonic()
    hdc_s = None
    uitest_s = None
    cx = unlock_w // 2
    y1 = int(unlock_h * 0.90)
    y2 = int(unlock_h * 0.15)
    while time.monotonic() - t0 < timeout_s:
        run([HDC_BIN, "tconn", target], timeout=5)
        _, targets = run([HDC_BIN, "list", "targets", "-v"], timeout=5)
        if re.search(rf"{re.escape(target)}\s+.*Connected", targets):
            if hdc_s is None:
                hdc_s = round(time.monotonic() - t0, 2)
            run([HDC_BIN, "-t", target, "shell", "power-shell", "wakeup"], timeout=5)
            run([HDC_BIN, "-t", target, "shell", "power-shell", "setmode", "602"], timeout=5)
            run([HDC_BIN, "-t", target, "shell", "uitest", "uiInput", "swipe", str(cx), str(y1), str(cx), str(y2), "2000"], timeout=8)
            rc, ui = run([HDC_BIN, "-t", target, "shell", "uitest", "dumpLayout", "-p", f"/data/local/tmp/gate_{port}.json"], timeout=20)
            if rc == 0 and "DumpLayout saved" in ui:
                uitest_s = round(time.monotonic() - t0, 2)
                return {"ready": True, "hdc_s": hdc_s, "uitest_s": uitest_s}
        else:
            run([HDC_BIN, "tconn", target, "-remove"], timeout=5)
        time.sleep(2)
    return {"ready": False, "hdc_s": hdc_s, "uitest_s": None}


def sample_mem(cname):
    rc, out = run(
        [
            "docker", "exec", cname, "bash", "-c",
            "p=$(pgrep -f '/opt/reharmony/emulator/Emulator -start' | head -n 1); "
            "[ -n \"$p\" ] && cat /proc/$p/smaps_rollup",
        ],
        timeout=10,
    )
    res = {}
    if rc == 0:
        for k, v in re.findall(r"^(Rss|Pss|Private_Dirty|Shared_Dirty|Shared_Clean):\s+(\d+)", out, re.M):
            res[k + "_MB"] = round(int(v) / 1024.0, 1)
    return res


def get_emu_host_pid(cname):
    rc, out = run(["docker", "top", cname, "-eo", "pid,args"], timeout=10)
    if rc != 0:
        return None
    for line in out.splitlines()[1:]:
        if "/Emulator " in line and "-start " in line:
            tok = line.strip().split(None, 1)[0]
            if tok.isdigit():
                return int(tok)
    return None


def read_cpu_ticks(pid):
    try:
        with open(f"/proc/{pid}/stat") as f:
            parts = f.read().rsplit(")", 1)[1].split()
            return int(parts[11]) + int(parts[12])
    except OSError:
        return None


def sample_cpu_pct(pids, dur_s=5.0):
    clk = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
    t0 = time.monotonic()
    c0 = {p: read_cpu_ticks(p) for p in pids if p}
    time.sleep(dur_s)
    t1 = time.monotonic()
    c1 = {p: read_cpu_ticks(p) for p in pids if p}
    total = 0.0
    valid = 0
    for p in c0:
        if c0[p] is not None and c1.get(p) is not None:
            total += ((c1[p] - c0[p]) / clk) / max(t1 - t0, 0.01) * 100.0
            valid += 1
    return round(total, 1) if valid else None


def read_ksm():
    d = {}
    for k in ["run", "pages_shared", "pages_sharing", "pages_unshared"]:
        p = Path(f"/sys/kernel/mm/ksm/{k}")
        if p.is_file():
            d[k] = int(p.read_text().strip())
    d["saved_MB"] = round(d.get("pages_sharing", 0) * 4096 / (1024 * 1024), 1)
    return d


def read_gpu_vram(gpu_indices):
    rc, out = run(["nvidia-smi", "--query-gpu=index,memory.used", "--format=csv,noheader,nounits"], timeout=8)
    vram = {}
    if rc == 0:
        for line in out.splitlines():
            parts = [x.strip() for x in line.split(",")]
            if len(parts) == 2 and parts[0].isdigit() and int(parts[0]) in gpu_indices:
                vram[f"gpu{parts[0]}_MB"] = int(parts[1])
    return vram


def measure_ui_ops(port, n_iters=8, screen_w=1280, screen_h=2832):
    target = f"127.0.0.1:{port}"
    hdc_ms, dump_ms, shot_ms, swipe_ms = [], [], [], []
    errors = 0
    shot_kb = None
    cx = screen_w // 2
    y1, y2 = int(screen_h * 0.65), int(screen_h * 0.30)

    for i in range(n_iters):
        t0 = time.monotonic()
        rc, out = run([HDC_BIN, "-t", target, "shell", "echo", "ok"], timeout=10)
        if rc == 0 and "ok" in out:
            hdc_ms.append((time.monotonic() - t0) * 1000)
        else:
            errors += 1

        t0 = time.monotonic()
        rc, out = run([HDC_BIN, "-t", target, "shell", "uitest", "uiInput", "swipe", str(cx), str(y1), str(cx), str(y2), "800"], timeout=15)
        if rc == 0:
            swipe_ms.append((time.monotonic() - t0) * 1000)
        else:
            errors += 1

        t0 = time.monotonic()
        rc, out = run([HDC_BIN, "-t", target, "shell", "uitest", "dumpLayout", "-p", f"/data/local/tmp/st_{port}_{i}.json"], timeout=20)
        if rc == 0 and "DumpLayout saved" in out:
            dump_ms.append((time.monotonic() - t0) * 1000)
        else:
            errors += 1

        t0 = time.monotonic()
        rc, out = run([HDC_BIN, "-t", target, "shell", "snapshot_display", "-f", f"/data/local/tmp/st_{port}_{i}.jpeg"], timeout=15)
        if rc == 0 and "success" in out.lower():
            shot_ms.append((time.monotonic() - t0) * 1000)
        else:
            errors += 1

    rc, sz_out = run([HDC_BIN, "-t", target, "shell", f"stat -c %s /data/local/tmp/st_{port}_0.jpeg"], timeout=8)
    if rc == 0 and sz_out.strip().isdigit():
        shot_kb = round(int(sz_out.strip()) / 1024.0, 1)

    return {
        "hdc_shell": summarize_lat(hdc_ms),
        "uitest_dump": summarize_lat(dump_ms),
        "screenshot": summarize_lat(shot_ms),
        "swipe": summarize_lat(swipe_ms),
        "screenshot_kb": shot_kb,
        "errors": errors,
        "raw": {"hdc_ms": hdc_ms, "dump_ms": dump_ms, "shot_ms": shot_ms},
    }


def clone_cow_instance(golden_dir, dst_root, name):
    t0 = time.monotonic()
    dst_dir = Path(dst_root) / name
    shutil.rmtree(dst_dir, ignore_errors=True)
    (dst_dir / "Log").mkdir(parents=True, exist_ok=True)
    for fn in ["config.ini", "hardware-qemu.ini", "huawei-settings.cfg", "Camera.properties"]:
        src = Path(golden_dir) / fn
        if src.is_file():
            shutil.copy2(src, dst_dir / fn)

    new_uuid = Path("/proc/sys/kernel/random/uuid").read_text().strip()
    (Path(dst_root) / f"{name}.ini").write_text(f"hvd.ini.encoding=UTF-8\npath=/data/instances/{name}\n")

    cfg = (dst_dir / "config.ini").read_text()
    cfg = re.sub(r"^name=.*", f"name={name}", cfg, flags=re.M)
    cfg = re.sub(r"^uuid=.*", f"uuid={new_uuid}", cfg, flags=re.M)
    cfg = re.sub(r"^instancePath=.*", f"instancePath=/data/instances/{name}", cfg, flags=re.M)
    (dst_dir / "config.ini").write_text(cfg)

    if (dst_dir / "hardware-qemu.ini").is_file():
        hq = (dst_dir / "hardware-qemu.ini").read_text()
        hq = re.sub(r"^hvd\.id=.*", f"hvd.id={name}", hq, flags=re.M)
        hq = re.sub(r"^hvd\.name=.*", f"hvd.name={name}", hq, flags=re.M)
        (dst_dir / "hardware-qemu.ini").write_text(hq)

    if (dst_dir / "huawei-settings.cfg").is_file():
        hs = (dst_dir / "huawei-settings.cfg").read_text()
        hs = re.sub(r"^uniqueId=.*", f"uniqueId={new_uuid}", hs, flags=re.M)
        (dst_dir / "huawei-settings.cfg").write_text(hs)

    sys_dir = "/opt/reharmony/images/system-image/HarmonyOS-7.0.0/phone_all_x86"
    for img, sz in [("system.img", "3670016000"), ("sys_prod.img", "838860800"), ("vendor.img", "209715200")]:
        run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "raw", "-b", f"{sys_dir}/{img}", "-u", str(dst_dir / f"{img}.qcow2"), sz], timeout=10)
    if (Path(golden_dir) / "cache.img").is_file():
        run(["cp", "--sparse=always", "--reflink=auto", str(Path(golden_dir) / "cache.img"), str(dst_dir / "cache.img")], timeout=10)
        run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "raw", "-b", f"/data/instances/{name}/cache.img", "-u", str(dst_dir / "cache.img.qcow2"), "69206016"], timeout=10)
    run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", "/golden/userdata.img.qcow2", "-u", str(dst_dir / "userdata.img.qcow2"), "6442450944"], timeout=10)
    return round((time.monotonic() - t0) * 1000, 1)


def prepare_golden(golden_dir, work_root):
    golden_p = Path(golden_dir)
    if (golden_p / "userdata.img.qcow2").is_file() and (golden_p / "config.ini").is_file():
        print(f"Reusing existing golden template at {golden_p}", flush=True)
        return
    print(f"=== Creating golden template on NVMe ({golden_p}) ===", flush=True)
    tmp_root = Path(work_root) / "golden_build"
    shutil.rmtree(tmp_root, ignore_errors=True)
    tmp_root.mkdir(parents=True, exist_ok=True)
    start_container("golden0", 10300, str(tmp_root), gpu_mode="nvidia", gpu_index=GPU_IDS[0], mem_gb=4, cpu_cores=4, boot_mode="coldboot")
    w = wait_ready(10300, timeout_s=240)
    if not w["ready"]:
        stop_container("golden0", 10300, save_snapshot=False)
        raise RuntimeError("Failed to boot golden template")
    time.sleep(6)
    stop_container("golden0", 10300, save_snapshot=True)
    shutil.rmtree(golden_p, ignore_errors=True)
    shutil.move(str(tmp_root / "golden0"), str(golden_p))
    os.chmod(golden_p / "userdata.img.qcow2", 0o444)
    shutil.rmtree(tmp_root, ignore_errors=True)
    print(f"Golden template ready at {golden_p}", flush=True)


def run_exp1_tuning(work_root):
    print("\n================ EXP 1: Resolution / vCPU / RAM / Renderer Tuning ================", flush=True)
    profiles = [
        {"id": "1280x2832_4c4g_gpu", "screen": "1280 2832 560 6.75", "w": 1280, "h": 2832, "cpu": 4, "mem": 4, "gpu": "nvidia"},
        {"id": "1280x2832_4c4g_sw",  "screen": "1280 2832 560 6.75", "w": 1280, "h": 2832, "cpu": 4, "mem": 4, "gpu": "sw"},
        {"id": "720x1600_4c4g_sw",   "screen": "720 1600 320 6.2",   "w": 720,  "h": 1600, "cpu": 4, "mem": 4, "gpu": "sw"},
        {"id": "720x1600_2c3g_gpu",  "screen": "720 1600 320 6.2",   "w": 720,  "h": 1600, "cpu": 2, "mem": 3, "gpu": "nvidia"},
    ]
    results = []
    exp_dir = Path(work_root) / "exp1"
    shutil.rmtree(exp_dir, ignore_errors=True)
    exp_dir.mkdir(parents=True, exist_ok=True)

    for idx, prof in enumerate(profiles):
        name = f"tune_{idx}"
        port = 10310 + idx
        print(f"  -> Running profile {prof['id']} on :{port}...", flush=True)
        cname = start_container(
            name, port, str(exp_dir),
            gpu_mode=prof["gpu"], gpu_index=GPU_IDS[0],
            mem_gb=prof["mem"], cpu_cores=prof["cpu"],
            boot_mode="coldboot", screen_config=prof["screen"],
        )
        boot = wait_ready(port, timeout_s=240, unlock_w=prof["w"], unlock_h=prof["h"])
        entry = {"profile": prof, "boot": boot}
        if boot["ready"]:
            time.sleep(4)
            pid = get_emu_host_pid(cname)
            entry["mem"] = sample_mem(cname)
            entry["idle_cpu_pct"] = sample_cpu_pct([pid], 5.0)
            clk = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
            c0 = read_cpu_ticks(pid)
            t0 = time.monotonic()
            ui = measure_ui_ops(port, n_iters=10, screen_w=prof["w"], screen_h=prof["h"])
            c1 = read_cpu_ticks(pid)
            t1 = time.monotonic()
            entry["active_ui_cpu_pct"] = round(((c1 - c0) / clk) / max(t1 - t0, 0.01) * 100.0, 1) if (c0 and c1) else None
            ui.pop("raw", None)
            entry["ui"] = ui
        stop_container(name, port, save_snapshot=False)
        results.append(entry)
        print(f"     done: boot={boot['uitest_s']}s rss={entry.get('mem',{}).get('Rss_MB')}MB idle_cpu={entry.get('idle_cpu_pct')}% active_cpu={entry.get('active_ui_cpu_pct')}% dump_p50={entry.get('ui',{}).get('uitest_dump',{}).get('p50_ms')}ms", flush=True)

    shutil.rmtree(exp_dir, ignore_errors=True)
    return results


def run_exp2_scaling(golden_dir, work_root):
    print("\n================ EXP 2: Concurrency Scaling (GPU N=1,2,4,8 vs SW N=1,2,4) ================", flush=True)
    plan = [
        ("nvidia", 1),
        ("nvidia", 2),
        ("nvidia", 4),
        ("nvidia", 8),
        ("sw", 1),
        ("sw", 2),
        ("sw", 4),
    ]
    results = []
    exp_dir = Path(work_root) / "exp2"

    for mode, n in plan:
        shutil.rmtree(exp_dir, ignore_errors=True)
        exp_dir.mkdir(parents=True, exist_ok=True)
        print(f"  -> Scaling point: mode={mode}, N={n}...", flush=True)
        vram_before = read_gpu_vram(GPU_IDS)

        t_clone0 = time.monotonic()
        names = [f"sc_{mode}_{n}_{i}" for i in range(n)]
        ports = [10330 + i for i in range(n)]
        for nm in names:
            clone_cow_instance(golden_dir, str(exp_dir), nm)
        clone_total_ms = round((time.monotonic() - t_clone0) * 1000, 1)

        t_boot0 = time.monotonic()
        cnames = []
        for i, (nm, pt) in enumerate(zip(names, ports)):
            gidx = GPU_IDS[i % len(GPU_IDS)]
            cnames.append(
                start_container(
                    nm, pt, str(exp_dir),
                    gpu_mode=mode, gpu_index=gidx,
                    mem_gb=3, cpu_cores=4,
                    boot_mode="coldboot", golden_dir=golden_dir,
                )
            )
            if i < n - 1:
                time.sleep(3)

        # Wait concurrently for all N containers to become uitest-ready
        boot_details = {}
        with concurrent.futures.ThreadPoolExecutor(max_workers=n) as ex:
            futs = {ex.submit(wait_ready, pt, 240): nm for nm, pt in zip(names, ports)}
            for fut in concurrent.futures.as_completed(futs):
                boot_details[futs[fut]] = fut.result()
        total_ready_s = round(time.monotonic() - t_boot0, 2)
        ready_count = sum(1 for v in boot_details.values() if v["ready"])

        # Let KSM settle & merge identical guest pages
        time.sleep(25)
        ksm = read_ksm()
        vram_after = read_gpu_vram(GPU_IDS)
        mems = [sample_mem(c) for c in cnames]
        rss_vals = [m["Rss_MB"] for m in mems if "Rss_MB" in m]
        pss_vals = [m["Pss_MB"] for m in mems if "Pss_MB" in m]
        rss_sum = round(sum(rss_vals), 1)
        pss_sum = round(sum(pss_vals), 1)
        ksm_save_pct = round((1.0 - pss_sum / rss_sum) * 100.0, 1) if rss_sum > 0 else 0.0

        disk_mbs = []
        for nm in names:
            rc, du_out = run(["du", "-sm", str(exp_dir / nm)], timeout=10)
            if rc == 0 and du_out.strip():
                disk_mbs.append(int(du_out.strip().split()[0]))

        pids = [get_emu_host_pid(c) for c in cnames]
        idle_cpu_total = sample_cpu_pct(pids, 5.0)

        # Concurrent UI stress across all ready containers
        ready_ports = [pt for nm, pt in zip(names, ports) if boot_details[nm]["ready"]]
        clk = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
        c0 = {p: read_cpu_ticks(p) for p in pids if p}
        t_ui0 = time.monotonic()
        all_hdc, all_dump, all_shot = [], [], []
        total_errs = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(len(ready_ports), 1)) as ex:
            futs = [ex.submit(measure_ui_ops, pt, 8) for pt in ready_ports]
            for fut in concurrent.futures.as_completed(futs):
                r = fut.result()
                all_hdc.extend(r["raw"]["hdc_ms"])
                all_dump.extend(r["raw"]["dump_ms"])
                all_shot.extend(r["raw"]["shot_ms"])
                total_errs += r["errors"]
        t_ui1 = time.monotonic()
        c1 = {p: read_cpu_ticks(p) for p in pids if p}
        active_cpu_total = 0.0
        for p in c0:
            if c0[p] is not None and c1.get(p) is not None:
                active_cpu_total += ((c1[p] - c0[p]) / clk) / max(t_ui1 - t_ui0, 0.01) * 100.0
        active_cpu_total = round(active_cpu_total, 1)

        for nm, pt in zip(names, ports):
            stop_container(nm, pt, save_snapshot=False)
        shutil.rmtree(exp_dir, ignore_errors=True)

        rec = {
            "mode": mode,
            "n": n,
            "ready_count": ready_count,
            "clone_total_ms": clone_total_ms,
            "total_ready_s": total_ready_s,
            "rss_sum_MB": rss_sum,
            "pss_sum_MB": pss_sum,
            "rss_per_inst_MB": round(rss_sum / max(len(rss_vals), 1), 1),
            "pss_per_inst_MB": round(pss_sum / max(len(pss_vals), 1), 1),
            "ksm_ram_saved_pct": ksm_save_pct,
            "ksm_host_saved_MB": ksm["saved_MB"],
            "disk_mean_MB": round(statistics.mean(disk_mbs), 1) if disk_mbs else None,
            "vram_delta_MB": sum(vram_after.get(k, 0) - vram_before.get(k, 0) for k in vram_after),
            "idle_cpu_total_pct": idle_cpu_total,
            "active_ui_cpu_total_pct": active_cpu_total,
            "active_ui_cpu_per_inst_pct": round(active_cpu_total / max(len(ready_ports), 1), 1),
            "concurrent_ui": {
                "hdc_shell": summarize_lat(all_hdc),
                "uitest_dump": summarize_lat(all_dump),
                "screenshot": summarize_lat(all_shot),
                "total_errors": total_errs,
            },
        }
        results.append(rec)
        print(
            f"     done: ready={ready_count}/{n} in {total_ready_s}s | RSS={rec['rss_per_inst_MB']}MB PSS={rec['pss_per_inst_MB']}MB (-{ksm_save_pct}%) | "
            f"activeCPU={active_cpu_total}% | dump_p50={rec['concurrent_ui']['uitest_dump']['p50_ms']}ms p95={rec['concurrent_ui']['uitest_dump']['p95_ms']}ms errs={total_errs}",
            flush=True,
        )
    return results


def _cpu_burner(cores, stop_evt):
    os.sched_setaffinity(0, set(cores))
    x = 0
    while not stop_evt.is_set():
        for _ in range(50000):
            x = (x * 1664525 + 1013904223) & 0xFFFFFFFF


def run_exp3_load_storage(golden_dir, work_root):
    print("\n================ EXP 3: Storage Backends & Controlled CPU Contention ================", flush=True)
    cpuset_str = f"{PIN_CORES[0]}-{PIN_CORES[-1]}"
    storage_results = []
    backends = [
        ("tmpfs_ram", "/dev/shm/reharmony-exp3-tmpfs"),
        ("nvme_ssd", "/tmp/reharmony-exp3-nvme"),
    ]
    hdd_dir = os.environ.get("REHARMONY_HDD_TEST_DIR", "")
    if hdd_dir:
        backends.append(("sata_hdd", hdd_dir))
    for label, bdir in backends:
        shutil.rmtree(bdir, ignore_errors=True)
        Path(bdir).mkdir(parents=True, exist_ok=True)
        print(f"  -> Storage backend: {label} ({bdir})...", flush=True)
        clone_ms = clone_cow_instance(golden_dir, bdir, "io0")
        start_container("io0", 10350, bdir, gpu_mode="nvidia", gpu_index=GPU_IDS[0], mem_gb=4, cpu_cores=4, boot_mode="coldboot", golden_dir=golden_dir, cpuset=cpuset_str)
        boot = wait_ready(10350, timeout_s=240)
        ui = measure_ui_ops(10350, n_iters=8) if boot["ready"] else {}
        ui.pop("raw", None)
        stop_container("io0", 10350, save_snapshot=False)
        shutil.rmtree(bdir, ignore_errors=True)
        rec = {"backend": label, "clone_ms": clone_ms, "boot": boot, "ui": ui}
        storage_results.append(rec)
        print(f"     done: clone={clone_ms}ms boot={boot['uitest_s']}s dump_p50={ui.get('uitest_dump',{}).get('p50_ms')}ms", flush=True)

    cpu_results = []
    cpu_dir = Path(work_root) / "exp3_cpu"
    for load_label, n_burners in [("0pct_baseline", 0), ("50pct_contention", 2), ("100pct_oversubscribed", 4)]:
        shutil.rmtree(cpu_dir, ignore_errors=True)
        cpu_dir.mkdir(parents=True, exist_ok=True)
        print(f"  -> CPU contention: {load_label} ({n_burners} burner procs on cpuset {cpuset_str})...", flush=True)
        stop_evt = multiprocessing.Event()
        burners = [multiprocessing.Process(target=_cpu_burner, args=(PIN_CORES, stop_evt)) for _ in range(n_burners)]
        for b in burners:
            b.start()
        try:
            clone_cow_instance(golden_dir, str(cpu_dir), "cpu0")
            start_container("cpu0", 10355, str(cpu_dir), gpu_mode="nvidia", gpu_index=GPU_IDS[0], mem_gb=4, cpu_cores=4, boot_mode="coldboot", golden_dir=golden_dir, cpuset=cpuset_str)
            boot = wait_ready(10355, timeout_s=240)
            ui = measure_ui_ops(10355, n_iters=10) if boot["ready"] else {}
            ui.pop("raw", None)
            stop_container("cpu0", 10355, save_snapshot=False)
        finally:
            stop_evt.set()
            for b in burners:
                b.join(timeout=5)
                if b.is_alive():
                    b.terminate()
        shutil.rmtree(cpu_dir, ignore_errors=True)
        rec = {"load": load_label, "burners_on_4_cores": n_burners, "boot": boot, "ui": ui}
        cpu_results.append(rec)
        print(f"     done: boot={boot['uitest_s']}s dump_p50={ui.get('uitest_dump',{}).get('p50_ms')}ms p95={ui.get('uitest_dump',{}).get('p95_ms')}ms errs={ui.get('errors')}", flush=True)

    return {"storage_backends": storage_results, "cpu_contention": cpu_results}


def sample_hdc_daemon():
    rc, out = run(["pgrep", "-f", "hdc -m"], timeout=5)
    if rc != 0 or not out.strip():
        return {}
    pid = int(out.strip().splitlines()[0])
    info = {"pid": pid}
    try:
        info["open_fds"] = len(os.listdir(f"/proc/{pid}/fd"))
    except OSError:
        pass
    try:
        s = Path(f"/proc/{pid}/status").read_text()
        m = re.search(r"VmRSS:\s+(\d+)\s+kB", s)
        if m:
            info["rss_MB"] = round(int(m.group(1)) / 1024.0, 2)
    except OSError:
        pass
    return info


def run_exp4_soak(golden_dir, work_root):
    print("\n================ EXP 4: 20-Cycle High-Frequency Reset & Snapshot Soak Test ================", flush=True)
    soak_dir = Path(work_root) / "exp4_soak"
    shutil.rmtree(soak_dir, ignore_errors=True)
    soak_dir.mkdir(parents=True, exist_ok=True)
    port = 10360
    target = f"127.0.0.1:{port}"
    hdc_start = sample_hdc_daemon()

    # Part A: 10 consecutive Chained QCOW2 CoW reset -> warm boot -> install & UI test CitySearch -> kill
    cow_cycles = []
    for i in range(1, 11):
        t_rst = clone_cow_instance(golden_dir, str(soak_dir), "soak_cow")
        start_container("soak_cow", port, str(soak_dir), gpu_mode="nvidia", gpu_index=GPU_IDS[0], mem_gb=4, cpu_cores=4, boot_mode="coldboot", golden_dir=golden_dir)
        boot = wait_ready(port, timeout_s=180)
        app_ok = False
        inst_s = None
        if boot["ready"] and Path(CITYSEARCH_HAP).is_file():
            t_i0 = time.monotonic()
            rc1, out1 = run([HDC_BIN, "-t", target, "app", "install", CITYSEARCH_HAP], timeout=60)
            inst_s = round(time.monotonic() - t_i0, 2)
            if rc1 == 0 and "successfully" in out1.lower():
                run([HDC_BIN, "-t", target, "shell", "aa", "start", "-b", "com.samples.citysearch", "-a", "EntryAbility"], timeout=20)
                time.sleep(2.5)
                rc2, out2 = run([HDC_BIN, "-t", target, "shell", "uitest dumpLayout -p /data/local/tmp/soak.json && grep -c com.samples.citysearch /data/local/tmp/soak.json"], timeout=20)
                app_ok = (rc2 == 0 and "DumpLayout saved" in out2 and not out2.strip().endswith("\n0"))
        kill_s = stop_container("soak_cow", port, save_snapshot=False)
        cyc = {"cycle": i, "mode": "cow_reset", "reset_ms": t_rst, "boot_s": boot["uitest_s"], "install_s": inst_s, "app_ui_ok": app_ok, "kill_s": kill_s, "hdc_daemon": sample_hdc_daemon()}
        cow_cycles.append(cyc)
        print(f"  [CoW {i:02d}/10] reset={t_rst}ms boot={boot['uitest_s']}s install={inst_s}s app_ok={app_ok} kill={kill_s}s hdc_fds={cyc['hdc_daemon'].get('open_fds')}", flush=True)

    # Part B: 10 consecutive Quick Boot snapshot restores (boot -> dumpLayout -> swipe -> fast kill so snapshot stays immutable & reusable!)
    snap_dir = soak_dir / "snap_root"
    snap_dir.mkdir(parents=True, exist_ok=True)
    shutil.copytree(golden_dir, snap_dir / "soak_snap")
    os.chmod(snap_dir / "soak_snap" / "userdata.img.qcow2", 0o644)
    # Rewrite config paths for soak_snap
    (snap_dir / "soak_snap.ini").write_text("hvd.ini.encoding=UTF-8\npath=/data/instances/soak_snap\n")
    cfg = (snap_dir / "soak_snap" / "config.ini").read_text()
    cfg = re.sub(r"^name=.*", "name=soak_snap", cfg, flags=re.M)
    cfg = re.sub(r"^instancePath=.*", "instancePath=/data/instances/soak_snap", cfg, flags=re.M)
    (snap_dir / "soak_snap" / "config.ini").write_text(cfg)
    # Save a fresh snapshot under soak_snap name cleanly once
    start_container("soak_snap", port, str(snap_dir), gpu_mode="nvidia", gpu_index=GPU_IDS[0], mem_gb=4, cpu_cores=4, boot_mode="coldboot")
    wait_ready(port, timeout_s=180)
    time.sleep(3)
    stop_container("soak_snap", port, save_snapshot=True)

    snap_cycles = []
    for i in range(1, 11):
        start_container("soak_snap", port, str(snap_dir), gpu_mode="nvidia", gpu_index=GPU_IDS[0], mem_gb=4, cpu_cores=4, boot_mode="snapshot")
        boot = wait_ready(port, timeout_s=90)
        ui_ok = False
        dump_ms = None
        if boot["ready"]:
            t_d0 = time.monotonic()
            rc, out = run([HDC_BIN, "-t", target, "shell", "uitest", "dumpLayout", "-p", "/data/local/tmp/soak_snap.json"], timeout=20)
            dump_ms = round((time.monotonic() - t_d0) * 1000, 1)
            ui_ok = (rc == 0 and "DumpLayout saved" in out)
            run([HDC_BIN, "-t", target, "shell", "uitest", "uiInput", "swipe", "640", "1800", "640", "800", "800"], timeout=15)
        kill_s = stop_container("soak_snap", port, save_snapshot=False)
        cyc = {"cycle": i, "mode": "snapshot_restore", "boot_s": boot["uitest_s"], "dump_ms": dump_ms, "ui_ok": ui_ok, "kill_s": kill_s, "hdc_daemon": sample_hdc_daemon()}
        snap_cycles.append(cyc)
        print(f"  [Snap {i:02d}/10] boot={boot['uitest_s']}s dump={dump_ms}ms ui_ok={ui_ok} kill={kill_s}s hdc_fds={cyc['hdc_daemon'].get('open_fds')}", flush=True)

    hdc_end = sample_hdc_daemon()
    shutil.rmtree(soak_dir, ignore_errors=True)
    return {
        "hdc_daemon_before": hdc_start,
        "hdc_daemon_after": hdc_end,
        "cow_reset_10_cycles": {
            "passed": sum(1 for c in cow_cycles if c["app_ui_ok"]),
            "total": len(cow_cycles),
            "reset_ms_median": round(statistics.median([c["reset_ms"] for c in cow_cycles]), 1),
            "boot_s_median": round(statistics.median([c["boot_s"] for c in cow_cycles if c["boot_s"]]), 2),
            "cycles": cow_cycles,
        },
        "snapshot_restore_10_cycles": {
            "passed": sum(1 for c in snap_cycles if c["ui_ok"]),
            "total": len(snap_cycles),
            "boot_s_median": round(statistics.median([c["boot_s"] for c in snap_cycles if c["boot_s"]]), 2),
            "dump_ms_median": round(statistics.median([c["dump_ms"] for c in snap_cycles if c["dump_ms"]]), 1),
            "cycles": snap_cycles,
        },
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work-root", default="/tmp/reharmony-stress")
    ap.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "results" / "stress_report.json"))
    ap.add_argument("--only", default="all", help="all or comma-separated: exp1,exp2,exp3,exp4")
    args = ap.parse_args()

    work_root = Path(args.work_root)
    work_root.mkdir(parents=True, exist_ok=True)
    golden_dir = work_root / "golden_hm7"
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    selected = {"exp1", "exp2", "exp3", "exp4"} if args.only == "all" else set(args.only.split(","))
    report = json.loads(out_path.read_text()) if out_path.is_file() else {}
    report.update({
        "image": IMAGE,
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
        "host": os.uname().nodename,
        "kernel": os.uname().release,
    })

    def save():
        out_path.write_text(json.dumps(report, indent=2))

    if "exp1" in selected:
        report["exp1_tuning"] = run_exp1_tuning(work_root)
        save()

    if selected & {"exp2", "exp3", "exp4"}:
        prepare_golden(golden_dir, work_root)

    if "exp2" in selected:
        report["exp2_scaling"] = run_exp2_scaling(golden_dir, work_root)
        save()

    if "exp3" in selected:
        report["exp3_load_storage"] = run_exp3_load_storage(golden_dir, work_root)
        save()

    if "exp4" in selected:
        report["exp4_soak"] = run_exp4_soak(golden_dir, work_root)
        save()

    # Cleanup golden after all complete
    if args.only == "all":
        shutil.rmtree(work_root, ignore_errors=True)
    print(f"\n=== ALL SELECTED EXPERIMENTS COMPLETE -> {out_path} ===", flush=True)


if __name__ == "__main__":
    main()
