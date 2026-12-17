#!/usr/bin/env python3
"""
Real Open-Source HarmonyOS App Deployment & UI Automation Test Suite for ReHarmony.

Deploys real open-source HarmonyOS .hap apps to a running ReHarmony container,
launches them via Ability Manager (aa start), verifies foreground ArkUI hierarchy
via uitest dumpLayout, executes automated UI interactions (widget clicks + swipes),
verifies screenshots & process stability, and outputs a structured JSON report.
"""

import argparse
import json
import os
import re
import subprocess
import time
import zipfile
from pathlib import Path

HDC_BIN = os.environ.get("HDC_BIN", "hdc")
REPO_DIR = Path(__file__).resolve().parent.parent

DEFAULT_APPS = []

ALLOW_TEXTS = {"Allow", "允许", "始终允许", "仅在使用期间允许", "Agree", "同意", "OK", "确定", "Continue", "继续"}


def run_hdc(target, args, timeout=60):
    cmd = [HDC_BIN, "-t", target] + args
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout)
        return p.returncode, p.stdout
    except subprocess.TimeoutExpired:
        return 124, "TIMEOUT"


def read_hap_meta(hap_path):
    with zipfile.ZipFile(hap_path) as z:
        m = json.loads(z.read("module.json"))
    bundle = m["app"]["bundleName"]
    ability = m["module"].get("mainElement") or (m["module"].get("abilities", [{}])[0].get("name"))
    return bundle, ability


def parse_bounds(bounds_str):
    m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", bounds_str or "")
    if not m:
        return None
    x1, y1, x2, y2 = map(int, m.groups())
    if x2 <= x1 or y2 <= y1:
        return None
    return (x1, y1, x2, y2)


def collect_nodes(node, out):
    if not isinstance(node, dict):
        return
    attrs = node.get("attributes", {})
    out.append(attrs)
    for ch in node.get("children", []):
        collect_nodes(ch, out)


def dump_layout(target, local_json_path):
    remote = "/data/local/tmp/reharmony_ui.json"
    t0 = time.monotonic()
    rc, out = run_hdc(target, ["shell", "uitest", "dumpLayout", "-p", remote], timeout=25)
    dt_ms = round((time.monotonic() - t0) * 1000, 1)
    if rc != 0 or "DumpLayout saved" not in out:
        return None, dt_ms, out
    rc2, _ = run_hdc(target, ["file", "recv", remote, str(local_json_path)], timeout=20)
    if rc2 != 0 or not Path(local_json_path).is_file():
        return None, dt_ms, "file recv failed"
    try:
        tree = json.loads(Path(local_json_path).read_text(errors="replace"))
        return tree, dt_ms, "ok"
    except Exception as e:
        return None, dt_ms, str(e)


def take_screenshot(target, local_jpg_path):
    remote = "/data/local/tmp/reharmony_shot.jpeg"
    t0 = time.monotonic()
    rc, out = run_hdc(target, ["shell", "snapshot_display", "-f", remote], timeout=20)
    dt_ms = round((time.monotonic() - t0) * 1000, 1)
    if rc != 0:
        return False, dt_ms, 0
    rc2, _ = run_hdc(target, ["file", "recv", remote, str(local_jpg_path)], timeout=20)
    sz = Path(local_jpg_path).stat().st_size if Path(local_jpg_path).is_file() else 0
    return (rc2 == 0 and sz > 1000), dt_ms, sz


def test_single_app(target, name, hap_path, work_dir, steps=5):
    hap_p = Path(hap_path)
    bundle, ability = read_hap_meta(hap_p)
    res = {
        "app": name,
        "bundle": bundle,
        "ability": ability,
        "hap_kb": round(hap_p.stat().st_size / 1024.0, 1),
        "install_ok": False,
        "launch_ok": False,
        "ui_verified": False,
        "actions_executed": 0,
        "process_alive_after": False,
        "screenshot_ok": False,
    }
    print(f"\n--- Testing {name} ({bundle}/{ability}, {res['hap_kb']} KB) ---", flush=True)

    # Wake & unlock screen
    run_hdc(target, ["shell", "power-shell", "wakeup"], timeout=8)
    run_hdc(target, ["shell", "power-shell", "setmode", "602"], timeout=8)

    # Clean install
    run_hdc(target, ["uninstall", bundle], timeout=25)
    t0 = time.monotonic()
    rc, out = run_hdc(target, ["app", "install", str(hap_p)], timeout=120)
    res["install_s"] = round(time.monotonic() - t0, 2)
    if rc != 0 or "successfully" not in out.lower():
        res["install_error"] = out.strip()[-300:]
        print(f"  INSTALL FAILED: {res['install_error']}", flush=True)
        return res
    res["install_ok"] = True

    # Launch ability
    t0 = time.monotonic()
    rc, out = run_hdc(target, ["shell", "aa", "start", "-b", bundle, "-a", ability], timeout=30)
    res["launch_cmd_s"] = round(time.monotonic() - t0, 2)
    if rc != 0 or "successfully" not in out.lower():
        res["launch_error"] = out.strip()[-300:]
        print(f"  LAUNCH FAILED: {res['launch_error']}", flush=True)
        return res
    res["launch_ok"] = True
    time.sleep(4.0)

    # Dismiss any HarmonyOS runtime permission dialogs (Allow / Agree / OK) so app UI reaches foreground
    layout_path = work_dir / f"{name}_initial.json"
    tree, dump_ms, status = None, 0.0, ""
    nodes, app_nodes = [], []
    dialogs_dismissed = 0
    for attempt in range(4):
        tree, dump_ms, status = dump_layout(target, layout_path)
        if not tree:
            time.sleep(1.5)
            continue
        nodes = []
        collect_nodes(tree, nodes)
        app_nodes = [n for n in nodes if n.get("bundleName") == bundle]
        # Check if a system permission dialog is covering the foreground
        allow_btn = None
        for n in nodes:
            if n.get("text", "").strip() in ALLOW_TEXTS and n.get("bundleName") != bundle:
                b = parse_bounds(n.get("bounds", ""))
                if b:
                    allow_btn = ((b[0] + b[2]) // 2, (b[1] + b[3]) // 2, n.get("text", "").strip())
                    break
        if allow_btn:
            run_hdc(target, ["shell", "uitest", "uiInput", "click", str(allow_btn[0]), str(allow_btn[1])], timeout=15)
            dialogs_dismissed += 1
            time.sleep(2.0)
            continue
        if app_nodes:
            break
        time.sleep(2.0)

    res["dialogs_dismissed"] = dialogs_dismissed
    res["initial_dump_ms"] = dump_ms
    if not tree:
        res["ui_error"] = status
        return res

    res["total_ui_nodes"] = len(nodes)
    res["app_ui_nodes"] = len(app_nodes)
    res["ui_verified"] = len(app_nodes) > 0
    res["sample_texts"] = [n.get("text", "").strip() for n in app_nodes if n.get("text", "").strip()][:8]

    # Take initial screenshot
    shot_ok, shot_ms, shot_bytes = take_screenshot(target, work_dir / f"{name}_initial.jpeg")
    res["screenshot_ok"] = shot_ok
    res["screenshot_ms"] = shot_ms
    res["screenshot_bytes"] = shot_bytes

    # Automated UI interactions: click distinct clickable widgets + swipe
    clicked_centers = set()
    action_latencies = []
    for step in range(steps):
        clickable = []
        for n in app_nodes:
            if str(n.get("clickable", "")).lower() == "true" or n.get("type") in ("Button", "TabBar", "ListItem", "Text"):
                b = parse_bounds(n.get("bounds", ""))
                if not b:
                    continue
                cx, cy = (b[0] + b[2]) // 2, (b[1] + b[3]) // 2
                # Avoid status bar / gesture nav edge
                if 150 <= cy <= 2550 and 40 <= cx <= 1240 and (cx // 40, cy // 40) not in clicked_centers:
                    clickable.append((cx, cy, n.get("type", ""), n.get("text", "")[:24]))

        t_act = time.monotonic()
        if clickable and step % 2 == 0:
            cx, cy, wtype, wtxt = clickable[0]
            clicked_centers.add((cx // 40, cy // 40))
            run_hdc(target, ["shell", "uitest", "uiInput", "click", str(cx), str(cy)], timeout=15)
        else:
            run_hdc(target, ["shell", "uitest", "uiInput", "swipe", "640", "1900", "640", "800", "1000"], timeout=15)
        action_latencies.append(round((time.monotonic() - t_act) * 1000, 1))
        res["actions_executed"] += 1
        time.sleep(0.8)

        # Refresh layout
        tree2, _, _ = dump_layout(target, work_dir / f"{name}_step{step}.json")
        if tree2:
            nodes2 = []
            collect_nodes(tree2, nodes2)
            app_nodes = [n for n in nodes2 if n.get("bundleName") == bundle] or app_nodes

    res["action_latency_ms_avg"] = round(sum(action_latencies) / max(len(action_latencies), 1), 1)
    # Check process still running (no crash)
    _, ps_out = run_hdc(target, ["shell", "ps", "-ef"], timeout=10)
    res["process_alive_after"] = bundle in ps_out
    # Capture post-interaction screenshot
    shot2_ok, _, shot2_bytes = take_screenshot(target, work_dir / f"{name}_after.jpeg")
    res["post_screenshot_ok"] = shot2_ok
    res["post_screenshot_bytes"] = shot2_bytes

    # Force-stop & uninstall cleanly
    run_hdc(target, ["shell", "aa", "force-stop", bundle], timeout=15)
    run_hdc(target, ["uninstall", bundle], timeout=25)

    passed = res["install_ok"] and res["launch_ok"] and res["ui_verified"] and res["process_alive_after"] and res["screenshot_ok"]
    res["passed"] = passed
    print(
        f"  RESULT: passed={passed} install={res['install_s']}s launch={res['launch_cmd_s']}s "
        f"nodes={res['app_ui_nodes']}/{res['total_ui_nodes']} actions={res['actions_executed']} "
        f"avg_act={res['action_latency_ms_avg']}ms alive={res['process_alive_after']}",
        flush=True,
    )
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", default="127.0.0.1:10010")
    ap.add_argument("--steps", type=int, default=5)
    ap.add_argument("--work-dir", default=str(REPO_DIR / "results" / "real_apps"))
    ap.add_argument("--out", default=str(REPO_DIR / "results" / "real_apps_report.json"))
    ap.add_argument("--hap", action="append", help="App entries as name=/path/to/app.hap (repeatable)")
    args = ap.parse_args()

    work_dir = Path(args.work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    # Ensure HDC connection
    subprocess.run([HDC_BIN, "tconn", args.target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)

    apps = []
    if args.hap:
        for item in args.hap:
            n, p = item.split("=", 1)
            apps.append((n, p))
    else:
        apps = [(n, p) for n, p in DEFAULT_APPS if Path(p).is_file()]

    results = []
    for name, path in apps:
        results.append(test_single_app(args.target, name, path, work_dir, steps=args.steps))

    summary = {
        "target": args.target,
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
        "total_apps": len(results),
        "passed_apps": sum(1 for r in results if r.get("passed")),
        "apps": results,
    }
    out_path.write_text(json.dumps(summary, indent=2))
    print(f"\n=== Real App Suite Summary: {summary['passed_apps']}/{summary['total_apps']} PASSED ===", flush=True)
    print(f"Saved report to {out_path}", flush=True)
    if summary["passed_apps"] != summary["total_apps"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
