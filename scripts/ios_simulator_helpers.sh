#!/usr/bin/env bash
# Shared bounded CoreSimulator phases and SDK-matched runtime selection.
# CoreSimulator commands can stall without returning a diagnostic. Bound each
# phase so a failed install/launch cannot block subsequent validation builds.
ios_test_run() {
  # Keep the caller's stdin separate from the Python wrapper's own source.
  python3 - "$@" 3<&0 <<'PYRUN'
from pathlib import Path
import subprocess
import sys
import time
seconds = int(sys.argv[1])
command = sys.argv[2:]
print('Simulator phase: ' + ' '.join(command[:4]), file=sys.stderr, flush=True)
started = time.time()
try:
    subprocess.run(command, stdin=3, timeout=seconds, check=True)
except subprocess.TimeoutExpired:
    # CoreSimulator can lose a cold launch request before starting any process.
    # Never retry an app that is running, crashed, or returned an actual error.
    if command[:3] != ['xcrun', 'simctl', 'launch'] or command[4] != 'com.orcaslicer.ios':
        raise
    status = subprocess.run(['xcrun', 'simctl', 'spawn', command[3], 'launchctl', 'list'],
                            capture_output=True, text=True, timeout=20)
    reports = Path.home() / 'Library/Logs/DiagnosticReports'
    crashed = any(p.stat().st_mtime >= started for p in reports.glob('OrcaSlicer*.ips'))
    if status.returncode or command[4] in status.stdout or crashed:
        raise
    print('CoreSimulator did not start Orca; retrying its launch request once', file=sys.stderr, flush=True)
    subprocess.run(command, stdin=3, timeout=seconds, check=True)
PYRUN
}

ios_test_runtime() {
xcrun simctl list runtimes -j | python3 -c '
import json, sys
sdk = sys.argv[1].split(".")
rows = [r for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"]
        and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
        and r["version"].split(".")[0] == sdk[0]]
if not rows:
    raise SystemExit("No available simulator runtime matches selected iOS SDK " + sys.argv[1])
# Xcode 27 can list a hardware-specific image alongside the same
# general runtime. Prefer the latter for phone and tablet coverage.
def general(runtime):
    return all(part.isdigit() for part in runtime["identifier"].split("iOS-", 1)[1].split("-"))
rows.sort(key=lambda r: (r["version"] == sys.argv[1], tuple(map(int, r["version"].split("."))), general(r)))
print(rows[-1]["identifier"])
' "$1"
}

# Prefer the owner's iPhone 15 when the runtime supports it. Newer runtimes
# sometimes omit earlier models from the device type catalog.
ios_test_phone() {
  ios_test_device_type "$1" phone
}

ios_test_device_type() {
  xcrun simctl list runtimes -j | python3 -c '
import json, sys
runtime = next((r for r in json.load(sys.stdin)["runtimes"]
                if r["identifier"] == sys.argv[1] and r["isAvailable"]), None)
if not runtime:
    raise SystemExit("Missing selected simulator runtime " + sys.argv[1])
prefix = "com.apple.CoreSimulator.SimDeviceType."
family = sys.argv[2]
catalog = {
    "phone": ("iPhone-15", "iPhone-16", "iPhone-17", "iPhone-17e", "iPhone-18-Pro"),
    "compact": ("iPhone-SE-3rd-generation", "iPhone-13-mini", "iPhone-16e", "iPhone-17e", "iPhone-15", "iPhone-16"),
    "tablet": ("iPad-Pro-13-inch-M4-8GB", "iPad-Pro-13-inch-M4-16GB",
               "iPad-Pro-13-inch-M5-12GB", "iPad-Pro-13-inch-M5-16GB",
               "iPad-Air-13-inch-M3", "iPad-Air-13-inch-M2"),
}
preferred = catalog[family]
if "supportedDeviceTypes" not in runtime:
    # Older simctl versions do not report device lists. Creation still has to succeed.
    print(prefix + preferred[0])
    sys.exit(0)
types = [entry["identifier"] for entry in runtime["supportedDeviceTypes"]]
choices = [prefix + model for model in preferred if prefix + model in types]
if family == "phone":
    choices.extend(sorted(t for t in types if t.startswith(prefix + "iPhone-")))
elif family == "tablet":
    choices.extend(sorted(t for t in types if t.startswith(prefix + "iPad-")
                          and ("13-inch" in t or "12-9-inch" in t)))
if not choices:
    raise SystemExit("No supported " + family + " device in " + sys.argv[1])
print(choices[0])
' "$1" "$2"
}
