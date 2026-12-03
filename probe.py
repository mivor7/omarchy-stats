#!/usr/bin/env python3
"""Lightweight persistent system telemetry probe for io.github.mivor7.stats.

Reads CPU, GPU (Intel i915/xe RC6 residency + clock, AMD gpu_busy_percent,
NVIDIA via NVML),
RAM, and SSD metrics directly from /proc, /sys, and os.statvfs() with zero
per-sample subprocesses. Automatically exits via PR_SET_PDEATHSIG if the
parent Quickshell process terminates or reloads.
"""

import ctypes
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time


def install_parent_death_guard() -> int:
    ppid = os.getppid()
    try:
        libc = ctypes.CDLL("libc.so.6", use_errno=True)
        # PR_SET_PDEATHSIG = 1
        libc.prctl(1, signal.SIGTERM, 0, 0, 0)
    except Exception:
        pass
    if os.getppid() != ppid or os.getppid() == 1:
        sys.exit(0)
    return ppid


def read_int(path: str, default: int = -1) -> int:
    if not path:
        return default
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return int(fh.read().strip())
    except (OSError, ValueError):
        return default


def discover_temp_path() -> str:
    preferred = ("coretemp", "k10temp", "zenpower", "cpu_thermal", "acpitz")
    candidates = []
    for hwmon in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        try:
            with open(os.path.join(hwmon, "name"), "r", encoding="utf-8") as fh:
                name = fh.read().strip().lower()
        except OSError:
            continue
        if name in preferred:
            rank = preferred.index(name)
            for inp in sorted(glob.glob(os.path.join(hwmon, "temp*_input"))):
                candidates.append((rank, inp))
    if candidates:
        candidates.sort(key=lambda item: item[0])
        return candidates[0][1]

    for zone in sorted(glob.glob("/sys/class/thermal/thermal_zone*")):
        try:
            with open(os.path.join(zone, "type"), "r", encoding="utf-8") as fh:
                ztype = fh.read().strip().lower()
        except OSError:
            continue
        if "pkg" in ztype or "cpu" in ztype or "x86" in ztype:
            tpath = os.path.join(zone, "temp")
            if os.path.isfile(tpath):
                return tpath
    return ""


def discover_gpu_name() -> str:
    try:
        out = subprocess.check_output(
            ["lspci"], text=True, stderr=subprocess.DEVNULL, timeout=1.5
        )
        for line in out.splitlines():
            if any(k in line for k in ("VGA compatible controller", "3D controller", "Display controller")):
                brackets = re.findall(r"\[([^\]]+)\]", line)
                for b in reversed(brackets):
                    if not re.fullmatch(r"[0-9a-fA-F]{4}:[0-9a-fA-F]{4}", b):
                        return b.strip()
                desc = line.split(": ", 1)[-1]
                return re.sub(r"\s*\(rev [^)]+\)\s*$", "", desc).strip()[:32]
    except Exception:
        pass
    return "GPU"


class _NvmlUtil(ctypes.Structure):
    _fields_ = [("gpu", ctypes.c_uint), ("memory", ctypes.c_uint)]


_NVML = {"lib": None, "handle": None}


def discover_nvidia() -> dict:
    """NVIDIA proprietary driver: no sysfs busy counter, so read NVML via ctypes."""
    try:
        lib = ctypes.CDLL("libnvidia-ml.so.1")
        if lib.nvmlInit_v2() != 0:
            return {}
        handle = ctypes.c_void_p()
        if lib.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(handle)) != 0:
            return {}
        name = "GPU"
        buf = ctypes.create_string_buffer(96)
        if lib.nvmlDeviceGetName(handle, buf, 96) == 0:
            name = buf.value.decode("utf-8", "replace").replace("NVIDIA ", "", 1).strip()[:36] or "GPU"
        max_mhz = ctypes.c_uint(0)
        lib.nvmlDeviceGetMaxClockInfo(handle, 0, ctypes.byref(max_mhz))  # NVML_CLOCK_GRAPHICS
        _NVML["lib"] = lib
        _NVML["handle"] = handle
        return {"kind": "nvml", "name": name, "max_mhz": int(max_mhz.value)}
    except Exception:
        return {}


def sample_nvidia() -> tuple:
    lib, handle = _NVML["lib"], _NVML["handle"]
    if lib is None:
        return 0.0, 0
    util = _NvmlUtil()
    pct = float(util.gpu) if lib.nvmlDeviceGetUtilizationRates(handle, ctypes.byref(util)) == 0 else 0.0
    clk = ctypes.c_uint(0)
    lib.nvmlDeviceGetClockInfo(handle, 0, ctypes.byref(clk))
    return pct, int(clk.value)


def discover_gpu() -> dict:
    for card in sorted(glob.glob("/sys/class/drm/card[0-9]*")):
        if "-" in os.path.basename(card):
            continue
        busy = os.path.join(card, "device", "gpu_busy_percent")
        if os.path.isfile(busy):
            sclk_files = sorted(glob.glob(os.path.join(card, "device", "hwmon", "hwmon*", "freq1_input")))
            return {
                "kind": "busy_pct",
                "busy_path": busy,
                "freq_hz_path": sclk_files[0] if sclk_files else "",
                "name": discover_gpu_name(),
            }

    for card in sorted(glob.glob("/sys/class/drm/card[0-9]*")):
        if "-" in os.path.basename(card):
            continue
        rc6_paths = sorted(glob.glob(os.path.join(card, "gt", "gt0", "rc6*_residency_ms")))
        if not rc6_paths:
            rc6_paths = sorted(glob.glob(os.path.join(card, "power", "rc6*_residency_ms")))
        if not rc6_paths:
            rc6_paths = sorted(glob.glob(os.path.join(card, "device", "tile*", "gt*", "gtidle", "idle_residency_ms")))
        if rc6_paths:
            act_candidates = [
                os.path.join(card, "gt", "gt0", "rps_act_freq_mhz"),
                os.path.join(card, "gt_act_freq_mhz"),
                os.path.join(card, "device", "tile0", "gt0", "freq0", "act_freq"),
            ]
            max_candidates = [
                os.path.join(card, "gt", "gt0", "rps_max_freq_mhz"),
                os.path.join(card, "gt_max_freq_mhz"),
                os.path.join(card, "gt", "gt0", "rps_RP0_freq_mhz"),
                os.path.join(card, "device", "tile0", "gt0", "freq0", "max_freq"),
            ]
            act_path = next((p for p in act_candidates if os.path.isfile(p)), "")
            max_path = next((p for p in max_candidates if os.path.isfile(p)), "")
            return {
                "kind": "rc6",
                "rc6_paths": rc6_paths,
                "act_freq_path": act_path,
                "max_freq_path": max_path,
                "name": discover_gpu_name(),
            }

    nv = discover_nvidia()
    if nv:
        return nv

    return {"kind": "none", "name": discover_gpu_name()}


def sample_gpu_raw(gpu_cfg: dict):
    now_ms = time.monotonic() * 1000.0
    kind = gpu_cfg.get("kind", "none")
    if kind == "rc6":
        rc6_sum = 0
        for p in gpu_cfg["rc6_paths"]:
            val = read_int(p, 0)
            if val > 0:
                rc6_sum += val
        act_mhz = max(0, read_int(gpu_cfg.get("act_freq_path", ""), 0))
        max_mhz = max(0, read_int(gpu_cfg.get("max_freq_path", ""), 0))
        return {"t_ms": now_ms, "rc6_ms": rc6_sum, "act_mhz": act_mhz, "max_mhz": max_mhz}
    if kind == "nvml":
        pct, act_mhz = sample_nvidia()
        return {"t_ms": now_ms, "pct": pct, "act_mhz": act_mhz, "max_mhz": gpu_cfg.get("max_mhz", 0)}
    if kind == "busy_pct":
        pct = max(0, min(100, read_int(gpu_cfg.get("busy_path", ""), 0)))
        freq_hz = max(0, read_int(gpu_cfg.get("freq_hz_path", ""), 0))
        return {"t_ms": now_ms, "pct": float(pct), "act_mhz": int(round(freq_hz / 1_000_000.0)), "max_mhz": 0}
    return {"t_ms": now_ms, "pct": 0.0, "act_mhz": 0, "max_mhz": 0}


def compute_gpu_metrics(gpu_cfg: dict, prev_raw: dict, curr_raw: dict) -> dict:
    kind = gpu_cfg.get("kind", "none")
    act_mhz = curr_raw.get("act_mhz", 0)
    max_mhz = curr_raw.get("max_mhz", 0)
    gpu_pct = 0.0
    if kind == "rc6" and prev_raw:
        dt = curr_raw["t_ms"] - prev_raw["t_ms"]
        d_rc6 = max(0.0, float(curr_raw["rc6_ms"] - prev_raw["rc6_ms"]))
        if dt > 0:
            awake_ratio = max(0.0, min(1.0, 1.0 - (d_rc6 / dt)))
            avg_act = (prev_raw.get("act_mhz", act_mhz) + act_mhz) * 0.5
            if max_mhz > 0 and avg_act > 0:
                freq_scale = max(0.15, min(1.0, avg_act / float(max_mhz)))
                gpu_pct = awake_ratio * freq_scale * 100.0
            else:
                gpu_pct = awake_ratio * 100.0
    elif kind in ("busy_pct", "nvml"):
        gpu_pct = curr_raw.get("pct", 0.0)

    return {
        "gpuPct": round(max(0.0, min(100.0, gpu_pct)), 1),
        "gpuFreqMhz": int(act_mhz),
        "gpuMaxFreqMhz": int(max_mhz),
        "gpuName": gpu_cfg.get("name", "GPU"),
    }


def discover_disk_path() -> str:
    pseudo = {"tmpfs", "rootfs", "devtmpfs", "overlay", "ramfs", "proc", "sysfs"}
    root_fs = ""
    try:
        with open("/proc/mounts", "r", encoding="utf-8") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) >= 3 and parts[1] == "/":
                    root_fs = parts[2]
    except OSError:
        pass
    if root_fs and root_fs not in pseudo:
        return "/"
    if os.path.isdir("/home"):
        return "/home"
    return "/"


def read_cpu_times():
    total_tuple = None
    cores = []
    with open("/proc/stat", "r", encoding="utf-8") as fh:
        for line in fh:
            if not line.startswith("cpu"):
                continue
            parts = line.split()
            tag = parts[0]
            nums = [int(x) for x in parts[1:]]
            idle = nums[3] + (nums[4] if len(nums) > 4 else 0)
            total = sum(nums)
            if tag == "cpu":
                total_tuple = (idle, total)
            elif tag[3:].isdigit():
                cores.append((idle, total))
    return total_tuple, cores


def compute_pct(prev, curr) -> float:
    if not prev or not curr:
        return 0.0
    d_idle = curr[0] - prev[0]
    d_total = curr[1] - prev[1]
    if d_total <= 0:
        return 0.0
    busy = max(0, d_total - d_idle)
    return max(0.0, min(100.0, (busy * 100.0) / d_total))


def read_memory():
    info = {}
    with open("/proc/meminfo", "r", encoding="utf-8") as fh:
        for line in fh:
            parts = line.split(":")
            if len(parts) != 2:
                continue
            key = parts[0].strip()
            if key in ("MemTotal", "MemAvailable", "MemFree", "Buffers", "Cached", "SwapTotal", "SwapFree"):
                val_parts = parts[1].strip().split()
                if val_parts:
                    info[key] = int(val_parts[0])

    total_kb = info.get("MemTotal", 0)
    avail_kb = info.get("MemAvailable", info.get("MemFree", 0) + info.get("Buffers", 0) + info.get("Cached", 0))
    used_kb = max(0, total_kb - avail_kb)
    ram_pct = (used_kb * 100.0 / total_kb) if total_kb > 0 else 0.0

    swap_total_kb = info.get("SwapTotal", 0)
    swap_free_kb = info.get("SwapFree", 0)
    swap_used_kb = max(0, swap_total_kb - swap_free_kb)
    swap_pct = (swap_used_kb * 100.0 / swap_total_kb) if swap_total_kb > 0 else 0.0

    gib = 1024.0 * 1024.0
    return {
        "ramPct": round(ram_pct, 1),
        "ramUsedGb": round(used_kb / gib, 1),
        "ramTotalGb": round(total_kb / gib, 1),
        "ramFreeGb": round(avail_kb / gib, 1),
        "swapUsedGb": round(swap_used_kb / gib, 1),
        "swapTotalGb": round(swap_total_kb / gib, 1),
        "swapPct": round(swap_pct, 1),
    }


def read_disk(path: str):
    st = os.statvfs(path)
    frsize = st.f_frsize or st.f_bsize or 4096
    total_b = st.f_blocks * frsize
    used_b = max(0, (st.f_blocks - st.f_bfree) * frsize)
    avail_b = max(0, st.f_bavail * frsize)
    denom = used_b + avail_b
    pct = (used_b * 100.0 / denom) if denom > 0 else 0.0
    gib = 1024.0 ** 3
    return {
        "ssdPct": round(pct, 1),
        "ssdUsedGb": round(used_b / gib, 1),
        "ssdTotalGb": round(total_b / gib, 0 if (total_b / gib) >= 100 else 1),
        "ssdFreeGb": round(avail_b / gib, 1),
    }


def read_temp(temp_path: str) -> int:
    raw = read_int(temp_path, -1)
    if raw < 0:
        return -1
    return int(round(raw / 1000.0)) if raw > 250 else raw


def read_freq_ghz(freq_paths) -> float:
    if not freq_paths:
        return 0.0
    vals = []
    for p in freq_paths:
        v = read_int(p, -1)
        if v > 0:
            vals.append(v)
    if not vals:
        return 0.0
    return round((sum(vals) / len(vals)) / 1_000_000.0, 2)


def read_load_and_uptime():
    load1, load5, load15 = 0.0, 0.0, 0.0
    uptime_sec = 0
    try:
        with open("/proc/loadavg", "r", encoding="utf-8") as fh:
            parts = fh.read().split()
            if len(parts) >= 3:
                load1 = round(float(parts[0]), 2)
                load5 = round(float(parts[1]), 2)
                load15 = round(float(parts[2]), 2)
    except (OSError, ValueError):
        pass
    try:
        with open("/proc/uptime", "r", encoding="utf-8") as fh:
            uptime_sec = int(float(fh.read().split()[0]))
    except (OSError, ValueError, IndexError):
        pass
    return load1, load5, load15, uptime_sec


def main() -> int:
    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    ppid = install_parent_death_guard()

    interval = 2.0
    if len(sys.argv) > 1:
        try:
            interval = max(1.0, min(15.0, float(sys.argv[1])))
        except ValueError:
            interval = 2.0

    one_shot = "--once" in sys.argv

    temp_path = discover_temp_path()
    disk_path = discover_disk_path()
    gpu_cfg = discover_gpu()
    freq_paths = sorted(glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq"))

    prev_total, prev_cores = read_cpu_times()
    prev_gpu = sample_gpu_raw(gpu_cfg)
    time.sleep(0.15)

    while True:
        if os.getppid() != ppid or os.getppid() == 1:
            return 0
        try:
            curr_total, curr_cores = read_cpu_times()
            curr_gpu = sample_gpu_raw(gpu_cfg)

            cpu_pct = round(compute_pct(prev_total, curr_total), 1)
            gpu_metrics = compute_gpu_metrics(gpu_cfg, prev_gpu, curr_gpu)

            prev_total, prev_cores = curr_total, curr_cores
            prev_gpu = curr_gpu

            mem = read_memory()
            disk = read_disk(disk_path)
            temp_c = read_temp(temp_path)
            freq_ghz = read_freq_ghz(freq_paths)
            load1, load5, load15, uptime_sec = read_load_and_uptime()

            payload = {
                "cpuPct": cpu_pct,
                "threads": len(curr_cores) or 1,
                "freqGhz": freq_ghz,
                "tempC": temp_c,
                "load1": load1,
                "load5": load5,
                "load15": load15,
                "uptimeSec": uptime_sec,
            }
            payload.update(gpu_metrics)
            payload.update(mem)
            payload.update(disk)

            sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
            sys.stdout.flush()
        except BrokenPipeError:
            return 0
        except Exception:
            pass

        if one_shot:
            return 0
        time.sleep(interval)


if __name__ == "__main__":
    sys.exit(main())
