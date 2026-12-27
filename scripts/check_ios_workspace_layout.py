#!/usr/bin/env python3
"""Capture and validate the source-pinned SwiftUI workspace on its live simulator."""
import hashlib
import json
import math
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import time


SCREENS = ("Prepare", "Preview", "Device")


def verify_screen(receipt, source, screen, runtime_version):
    if receipt.get("source") != source or receipt.get("screen") != screen:
        raise ValueError(f"{screen}: unexpected source or selected workspace")
    system = receipt.get("systemVersion", "")

    def version_parts(version):
        return (version + ".0.0").split(".")[:3]

    if (not isinstance(system, str) or not runtime_version.split(".")[0].isdigit()
            or version_parts(system) != version_parts(runtime_version)):
        raise ValueError(f"{screen}: unexpected simulator OS {system!r}")
    if receipt.get("nativeEngine") is not False:
        raise ValueError(f"{screen}: the workspace probe must run without the native engine")
    for key in ("width", "height"):
        value = receipt.get(key)
        if type(value) not in (int, float) or not math.isfinite(value) or value < 200:
            raise ValueError(f"{screen}: invalid workspace {key} {value!r}")
    for content_key, workspace_key in (("contentWidth", "width"), ("contentHeight", "height")):
        value = receipt.get(content_key)
        if type(value) not in (int, float) or not math.isfinite(value) or not 100 <= value <= receipt[workspace_key] + 2:
            raise ValueError(f"{screen}: invalid mounted content {content_key} {value!r}")
    paths, supports = receipt.get("syntheticToolpaths"), receipt.get("supportToolpaths")
    if type(paths) is not int or type(supports) is not int:
        raise ValueError(f"{screen}: missing synthetic path counts")
    if (screen == "Preview" and not 0 < supports < paths) or (screen != "Preview" and (paths or supports)):
        raise ValueError(f"{screen}: unexpected wall/support fixture path counts")


def wait_for(path, app, seconds):
    deadline = time.monotonic() + seconds
    while not path.is_file():
        error = app / "layout-error.txt"
        if error.is_file():
            raise RuntimeError(error.read_text())
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Timed out waiting for {path.name}")
        time.sleep(0.25)


def png_size(data):
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise ValueError("simctl did not produce a PNG screenshot")
    width, height = struct.unpack(">II", data[16:24])
    if min(width, height) < 200:
        raise ValueError(f"Unexpected screenshot size {width}x{height}")
    return width, height


def main(argv):
    app, evidence = (Path(value) for value in argv[:2])
    device, source, runtime, phone = argv[2:]
    catalog = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j"], timeout=30))
    entry = next((item for item in catalog["devices"].get(runtime, []) if item["udid"] == device), {})
    installed_runtime = next((item for item in catalog["runtimes"] if item["identifier"] == runtime), {})
    if entry.get("state") != "Booted" or entry.get("deviceTypeIdentifier") != phone:
        raise ValueError(f"Unexpected installed simulator target {entry!r}")
    version = installed_runtime.get("version", "")
    major = version.split(".")[0]
    if not major.isdigit() or not runtime.startswith(f"com.apple.CoreSimulator.SimRuntime.iOS-{major}-"):
        raise ValueError(f"Runtime {runtime} does not match installed iOS {version!r}")
    target = {"device": device, "deviceType": phone, "runtime": runtime, "runtimeVersion": version,
              "runtimeBuild": installed_runtime.get("buildversion"), "source": source}
    (evidence / "installed-target.json").write_text(json.dumps(target, indent=2) + "\n")

    captured, digests = [], set()
    for screen in SCREENS:
        name = screen.lower()
        ready = app / f"{name}.ready.json"
        wait_for(ready, app, 55)
        shutil.copy2(ready, evidence / ready.name)
        receipt = json.loads(ready.read_text())
        verify_screen(receipt, source, screen, version)
        image = evidence / f"{name}.png"
        subprocess.run(["xcrun", "simctl", "io", device, "screenshot", str(image)], check=True, timeout=25)
        data = image.read_bytes()
        width, height = png_size(data)
        digest = hashlib.sha256(data).hexdigest()
        if digest in digests:
            raise ValueError(f"{screen}: simulator repeated a prior screenshot")
        digests.add(digest)
        captured.append(dict(receipt, screenshot=image.name, pixelWidth=width, pixelHeight=height, sha256=digest))
        print(f"Captured {screen} on iOS {receipt['systemVersion']} ({width}x{height})", flush=True)
        (app / f"{name}.captured").touch()

    wait_for(app / "layout-complete.txt", app, 12)
    (evidence / "workspace-layout.json").write_text(json.dumps(dict(target, captures=captured), indent=2) + "\n")


if __name__ == "__main__":
    main(sys.argv[1:])
