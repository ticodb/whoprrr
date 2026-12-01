#!/usr/bin/env python3
"""Measure the selected Whoprrr playback route without changing devices or settings."""
import argparse
import json
import plistlib
import re
import statistics
import subprocess
from pathlib import Path

SOUND_UID = "gg.tico.whopper.sound"


def command(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def default_output(probe):
    for line in command(str(probe), "list").splitlines():
        fields = line.split("\t")
        if len(fields) == 5 and "DEFAULT-OUT" in fields[3]:
            name, transport, _, _, uid = fields
            return {"name": name, "transport": transport, "uid": uid}
    raise RuntimeError("No default Core Audio output was found.")


def processes(executable):
    result = {}
    for line in command("/bin/ps", "-axo", "pid=,comm=").splitlines():
        pid, path = line.strip().split(None, 1)
        name = Path(path).name
        if path == str(executable):
            result[int(pid)] = "Whoprrr"
        elif path == "/usr/sbin/coreaudiod":
            result[int(pid)] = "coreaudiod"
        elif path == str(executable.parent.parent / "Helpers/WhoprrrSoundGuard"):
            result[int(pid)] = "Sound guard"
        elif name.startswith("AUHostingService"):
            result[int(pid)] = "AU host (unattributed)"
    if set(result.values()).issuperset({"Whoprrr", "coreaudiod"}):
        return result
    raise RuntimeError("Start the selected Whoprrr bundle before sampling.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("route", choices=["standard", "sound"])
    parser.add_argument("output", type=Path)
    parser.add_argument("--samples", type=int, default=31, help="Number of two-second CPU intervals")
    args = parser.parse_args()
    if args.samples < 2:
        parser.error("--samples must be at least 2")
    app = args.app.resolve()
    contents = app / "Contents"
    build = plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleVersion"]
    probe = contents / "Helpers" / "WhoprrrSoundGuard"
    start = default_output(probe)
    route = "sound" if start["uid"] == SOUND_UID else "standard"
    if route != args.route:
        raise RuntimeError(f"The default output is on the {route} route. Select {args.route} before sampling.")

    executable = contents / "MacOS" / "Whoprrr"
    pids = processes(executable)
    flags = [flag for pid in pids for flag in ("-pid", str(pid))]
    raw = command("/usr/bin/top", "-l", str(args.samples + 1), "-s", "2", "-R",
                  *flags, "-stats", "pid,command,cpu,mem")
    final_output = default_output(probe)
    same_processes = processes(executable) == pids
    if final_output["uid"] != start["uid"] or not same_processes:
        raise RuntimeError("The default output or measured processes changed during capture. Repeat with a stable session.")

    blocks = re.split(r"(?=^Processes:)", raw, flags=re.MULTILINE)
    windows = [block for block in blocks if block.startswith("Processes:")][1:]
    readings = []
    for window in windows:
        rows = {int(pid): {"cpu": float(cpu), "footprint": memory.rstrip("+-")}
                for pid, cpu, memory in re.findall(r"^(\d+)\s+\S+\s+([0-9.]+)\s+(\S+)", window, re.MULTILINE)}
        if set(rows) != set(pids):
            raise RuntimeError("One or more measured processes were missing from a sample.")
        readings.append({"time": window.splitlines()[1], "processes": rows})
    if len(readings) != args.samples:
        raise RuntimeError("The sampler returned an incomplete capture.")

    report = {"build": build, "route": route, "defaultOutput": start["name"], "transport": start["transport"],
              "cpuUnit": "percent of one core", "memoryUnit": "macOS top physical footprint",
              "processes": pids, "intervals": readings,
              "meanCpuByPid": {pid: statistics.mean(row["processes"][pid]["cpu"] for row in readings) for pid in pids}}
    with args.output.open("x") as file:
        json.dump(report, file, indent=2)
        file.write("\n")


if __name__ == "__main__":
    main()
