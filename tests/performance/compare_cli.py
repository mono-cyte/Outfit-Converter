from __future__ import annotations

import argparse
import ctypes
from ctypes import wintypes
import hashlib
import json
from pathlib import Path
import shutil
import statistics
import subprocess
import time


class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("cb", wintypes.DWORD),
        ("PageFaultCount", wintypes.DWORD),
        ("PeakWorkingSetSize", ctypes.c_size_t),
        ("WorkingSetSize", ctypes.c_size_t),
        ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
        ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
        ("PagefileUsage", ctypes.c_size_t),
        ("PeakPagefileUsage", ctypes.c_size_t),
    ]


def open_process(pid: int):
    if not hasattr(ctypes, "WinDLL"):
        return None
    handle = ctypes.windll.kernel32.OpenProcess(0x1000, False, pid)
    return handle or None


def peak_working_set(handle) -> int | None:
    if handle is None:
        return None
    counters = PROCESS_MEMORY_COUNTERS()
    counters.cb = ctypes.sizeof(counters)
    ok = ctypes.windll.psapi.GetProcessMemoryInfo(
        handle, ctypes.byref(counters), counters.cb
    )
    return counters.PeakWorkingSetSize if ok else None


def output_manifest(root: Path) -> dict[str, dict[str, int | str]]:
    manifest: dict[str, dict[str, int | str]] = {}
    for path in sorted(p for p in root.rglob("*") if p.is_file()):
        if path.name.startswith(".outfit-converter-") and path.name.endswith(".json"):
            continue
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        relative = path.relative_to(root).as_posix()
        manifest[relative] = {
            "size": path.stat().st_size,
            "sha256": digest.hexdigest(),
        }
    return manifest


def prepare_inputs(ref_root: Path, run_root: Path) -> tuple[Path, Path]:
    if run_root.exists():
        raise FileExistsError(f"Run directory already exists: {run_root}")
    run_root.mkdir(parents=True)
    ref_copy = run_root / "ref"
    shutil.copytree(ref_root, ref_copy)
    return ref_copy, run_root / "out"


def run_one(
    label: str,
    exe: Path,
    config: Path,
    ref_root: Path,
    mods_root: Path,
    work_dir: Path,
) -> dict:
    ref_copy, out_dir = prepare_inputs(ref_root, work_dir / label)
    log_path = work_dir / f"{label}.log"
    with log_path.open("wb") as log:
        started = time.perf_counter()
        process = subprocess.Popen(
            [
                str(exe),
                "run",
                "--force",
                "-c",
                str(config),
                "--ref",
                str(ref_copy),
                "--mods",
                str(mods_root),
                "--out",
                str(out_dir),
            ],
            stdout=log,
            stderr=subprocess.STDOUT,
        )
        handle = open_process(process.pid)
        peak = peak_working_set(handle)
        while process.poll() is None:
            current = peak_working_set(handle)
            if current is not None:
                peak = max(peak or 0, current)
            time.sleep(0.02)
        elapsed_ms = (time.perf_counter() - started) * 1000
        current = peak_working_set(handle)
        if current is not None:
            peak = max(peak or 0, current)
        if handle is not None:
            ctypes.windll.kernel32.CloseHandle(handle)

    manifest = output_manifest(out_dir)
    result = {
        "label": label,
        "elapsed_ms": elapsed_ms,
        "peak_working_set_bytes": peak,
        "file_count": len(manifest),
        "manifest": manifest,
        "log": str(log_path),
        "exit_code": process.returncode,
    }
    record_path = work_dir / f"{label}.json"
    record_path.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    if process.returncode != 0:
        raise RuntimeError(
            f"{label} exited with {process.returncode}; see {log_path}"
        )
    return result


def summary_stats(results: list[dict]) -> dict:
    elapsed = [item["elapsed_ms"] for item in results]
    memory = [
        item["peak_working_set_bytes"]
        for item in results
        if item["peak_working_set_bytes"] is not None
    ]
    return {
        "runs": len(results),
        "elapsed_ms": {
            "median": statistics.median(elapsed),
            "min": min(elapsed),
            "max": max(elapsed),
            "stdev": statistics.stdev(elapsed) if len(elapsed) > 1 else 0.0,
        },
        "peak_working_set_bytes": {
            "median": statistics.median(memory) if memory else None,
            "max": max(memory) if memory else None,
        },
    }


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Compare CLI output bytes, wall time, and peak working set."
    )
    parser.add_argument("--old-exe", type=Path, required=True)
    parser.add_argument("--new-exe", type=Path, required=True)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--ref-root", type=Path, required=True)
    parser.add_argument("--mods-root", type=Path, required=True)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=7)
    parser.add_argument("--warmup", type=int, default=1)
    args = parser.parse_args()
    if args.runs < 1 or args.warmup < 0:
        parser.error("--runs must be positive and --warmup must be non-negative")

    work_dir = args.work_dir.resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    executables = {"old": args.old_exe.resolve(), "new": args.new_exe.resolve()}
    results: dict[str, list[dict]] = {"old": [], "new": []}

    for index in range(args.warmup):
        order = ("old", "new") if index % 2 == 0 else ("new", "old")
        for side in order:
            run_one(
                f"warmup-{index}-{side}",
                executables[side],
                args.config.resolve(),
                args.ref_root.resolve(),
                args.mods_root.resolve(),
                work_dir,
            )

    for index in range(args.runs):
        order = ("old", "new") if index % 2 == 0 else ("new", "old")
        for side in order:
            result = run_one(
                f"run-{index}-{side}",
                executables[side],
                args.config.resolve(),
                args.ref_root.resolve(),
                args.mods_root.resolve(),
                work_dir,
            )
            results[side].append(result)
            print(
                f"{result['label']}: {result['elapsed_ms']:.1f} ms, "
                f"peak={result['peak_working_set_bytes']}, "
                f"files={result['file_count']}",
                flush=True,
            )

    for index in range(args.runs):
        old_manifest = results["old"][index]["manifest"]
        new_manifest = results["new"][index]["manifest"]
        if old_manifest != new_manifest:
            old_only = sorted(old_manifest.keys() - new_manifest.keys())
            new_only = sorted(new_manifest.keys() - old_manifest.keys())
            changed = sorted(
                key
                for key in old_manifest.keys() & new_manifest.keys()
                if old_manifest[key] != new_manifest[key]
            )
            raise AssertionError(
                f"Output mismatch in pair {index}: old_only={old_only}, "
                f"new_only={new_only}, changed={changed}"
            )

    old_stats = summary_stats(results["old"])
    new_stats = summary_stats(results["new"])
    old_median = old_stats["elapsed_ms"]["median"]
    new_median = new_stats["elapsed_ms"]["median"]
    report = {
        "old": old_stats,
        "new": new_stats,
        "median_elapsed_reduction_percent": (old_median - new_median)
        / old_median
        * 100,
        "output_bytes_identical": True,
        "ordering": "AB/BA",
        "note": "Processes are fresh; the OS disk cache is not reset between runs.",
    }
    report_path = work_dir / "summary.json"
    report_path.write_text(
        json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8"
    )
    print(json.dumps(report, indent=2, ensure_ascii=False))
    print(f"Report: {report_path}")


if __name__ == "__main__":
    main()
