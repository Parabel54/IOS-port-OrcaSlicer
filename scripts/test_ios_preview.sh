#!/usr/bin/env bash
# Exercise the renderer and bundled plugins before the full slicing dependencies finish.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/ios_simulator_helpers.sh
source "$ROOT/scripts/ios_simulator_helpers.sh"
ARCH="$(uname -m)"
case "$ARCH" in arm64|x86_64) ;; *) echo "Unsupported simulator host: $ARCH" >&2; exit 1 ;; esac
SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk iphonesimulator --show-sdk-version)"
TEST_DIR="$ROOT/build_logs/preview-renderer"
APP="$TEST_DIR/PreviewSmoke.app"
mkdir -p "$APP"
# A rerun must never publish a previous run's frame or receipt.
frames=(prepare-xray.png outline-clear.png outline-left.png outline-right.png painted-filaments.png cursor-half.png cursor-full.png)
for result in preview-renderer.json layered-beads.png failure.png renderer.out renderer.err lifecycle.log "${frames[@]}"; do
  if [[ -f "$TEST_DIR/$result" ]]; then unlink "$TEST_DIR/$result"; fi
done
python3 - "$APP/Info.plist" <<'PYINFO'
import plistlib, sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'com.orcaslicer.preview-smoke',
    'CFBundleExecutable': 'PreviewSmoke', 'CFBundlePackageType': 'APPL',
    'CFBundleName': 'PreviewSmoke', 'CFBundleVersion': '1',
    'CFBundleShortVersionString': '1.0', 'MinimumOSVersion': '16.0',
    'LSRequiresIPhoneOS': True, 'UIDeviceFamily': [1, 2], 'UILaunchScreen': {},
}))
PYINFO
RUNTIME_DIR="$(mktemp -d)"
trap 'rm -rf "$RUNTIME_DIR"' EXIT
layout_requested=0
if [[ "${ORCA_IOS_WORKSPACE_LAYOUT:-0}" == 1 && "$SDK_VERSION" == 27.* ]]; then
  layout_requested=1
fi
# Keep build failures observable without preventing the unlinked workspace
# from using the same simulator when this opt-in check is requested.
set +e
(
trap - EXIT
set -e
ios_test_run 180 python3 "$ROOT/scripts/prepare_ios_plugins.py" iphonesimulator "$ARCH" "$RUNTIME_DIR"
mkdir -p "$APP/Frameworks"
ditto "$RUNTIME_DIR/OrcaPython" "$APP/OrcaPython"
for framework in Python math _random; do
  ditto "$RUNTIME_DIR/$framework.framework" "$APP/Frameworks/$framework.framework"
  if [[ "$framework" == Python ]]; then rm -rf "$APP/Frameworks/Python.framework/Headers"; fi
  codesign --force --sign - "$APP/Frameworks/$framework.framework"
done
ios_test_run 90 xcrun --sdk iphonesimulator clang -target "$ARCH-apple-ios16.0-simulator" -isysroot "$SDK_PATH" \
  -I "$RUNTIME_DIR/Python.framework/Headers" -c "$ROOT/ios/OrcaSlicerApp/PluginHost.c" -o "$RUNTIME_DIR/PluginHost.o"
ios_test_run 90 xcrun --sdk iphonesimulator clang -target "$ARCH-apple-ios16.0-simulator" -isysroot "$SDK_PATH" \
  -c "$ROOT/ios/tests/PluginHostFixture.c" -o "$RUNTIME_DIR/PluginHostFixture.o"
ios_test_run 240 xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 5 \
  -sdk "$SDK_PATH" -target "$ARCH-apple-ios16.0-simulator" \
  -D ORCA_BUNDLED_PLUGINS -import-objc-header "$ROOT/ios/tests/PluginHostFixture.h" \
  "$RUNTIME_DIR/PluginHost.o" "$RUNTIME_DIR/PluginHostFixture.o" -F "$RUNTIME_DIR" -framework Python -Xlinker -rpath -Xlinker @executable_path/Frameworks \
  "$ROOT/ios/OrcaSlicerApp/NativePostProcessing.swift" "$ROOT/ios/OrcaSlicerApp/BundledDockPanel.swift" \
  "$ROOT/ios/OrcaSlicerApp/GCodePreviewData.swift" "$ROOT/ios/OrcaSlicerApp/PlateMeasurement.swift" "$ROOT/ios/OrcaSlicerApp/PlateSceneView.swift" "$ROOT/ios/tests/PreviewSmokeApp.swift" \
  "$ROOT/ios/OrcaSlicerApp/SceneBenchmark.swift" \
  "$ROOT/ios/OrcaSlicerApp/ToolpathOBJExport.swift" "$ROOT/ios/tests/toolpath_obj_selection.swift" \
  -Xlinker -dead_strip_dylibs -framework UIKit -framework SceneKit -framework Metal -framework WebKit -o "$APP/PreviewSmoke" \
  2>&1 | tee "$TEST_DIR/build.log"
codesign --force --sign - "$APP"
otool -L "$APP/PreviewSmoke" > "$TEST_DIR/libraries.log"
python3 "$ROOT/scripts/audit_ios_app.py" "$APP" iphonesimulator --arch "$ARCH" --require-plugins
)
renderer_build_status=$?
set -e
if (( renderer_build_status != 0 && layout_requested == 0 )); then exit "$renderer_build_status"; fi
RUNTIME="$(ios_test_runtime "$SDK_VERSION")"
PHONE="$(ios_test_phone "$RUNTIME")"
{
  git -C "$ROOT" rev-parse HEAD
  xcodebuild -version
  echo "SDK $SDK_VERSION"
  echo "$RUNTIME"
  echo "$PHONE"
  uname -m
} | tee "$TEST_DIR/simulator-target.txt"
DEVICE="$(ios_test_run 120 xcrun simctl create OrcaPreviewSmoke "$PHONE" "$RUNTIME")"
record_renderer_failure() {
  if [[ -n "${APP_DATA:-}" ]]; then
    for file in preview-renderer.json layered-beads.png "${frames[@]}"; do
      if [[ -f "$APP_DATA/tmp/$file" ]]; then cp "$APP_DATA/tmp/$file" "$TEST_DIR/" || true; fi
    done
  fi
  ios_test_run 30 xcrun simctl io "$DEVICE" screenshot "$TEST_DIR/failure.png" >/dev/null 2>&1 || true
  ios_test_run 30 xcrun simctl spawn "$DEVICE" log show --last 8m --style compact \
    --predicate 'eventMessage CONTAINS[c] "PreviewSmoke" OR eventMessage CONTAINS[c] "com.orcaslicer.preview-smoke"' \
    > "$TEST_DIR/lifecycle.log" 2>&1 || true
  for report in "$HOME"/Library/Logs/DiagnosticReports/PreviewSmoke*.ips \
                "$HOME/Library/Developer/CoreSimulator/Devices/$DEVICE/data"/Library/Logs/CrashReporter/PreviewSmoke*.ips; do
    if [[ -f "$report" && "$report" -nt "$APP/PreviewSmoke" ]]; then cp "$report" "$TEST_DIR/" || true; fi
  done
}
# Registered by the parent EXIT trap. Only the renderer subshell resets its trap.
# shellcheck disable=SC2329
cleanup() {
  test_exit=$?
  rm -rf "$RUNTIME_DIR"
  ios_test_run 30 xcrun simctl spawn "$DEVICE" log show --last 8m --style compact \
    --predicate 'process == "PreviewSmoke"' > "$TEST_DIR/app.log" 2>&1 || true
  if [[ -n "${APP_DATA:-}" ]]; then
    for file in renderer.err renderer.out; do
      if [[ -f "$APP_DATA/tmp/$file" ]]; then cp "$APP_DATA/tmp/$file" "$TEST_DIR/" || true; fi
    done
  fi
  if (( renderer_build_status == 0 && ${renderer_status:-$test_exit} != 0 )) && [[ "${renderer_failure_recorded:-0}" == 0 ]]; then
    record_renderer_failure
  fi
  ios_test_run 20 xcrun simctl shutdown "$DEVICE" >/dev/null 2>&1 || true
  ios_test_run 20 xcrun simctl delete "$DEVICE" >/dev/null 2>&1 || true
}
trap cleanup EXIT
ios_test_run 120 xcrun simctl boot "$DEVICE"
ios_test_run 360 xcrun simctl bootstatus "$DEVICE" -b 2>&1 | tee "$TEST_DIR/boot.log"
# Preserve both results when a renderer check fails after the shared boot.
# Keep errexit enabled inside each test rather than suppressing its failures
# through a conditional around the renderer commands.
set +e
renderer_status="$renderer_build_status"
if (( renderer_build_status == 0 )); then
(
trap - EXIT
set -e
ios_test_run 240 xcrun simctl install "$DEVICE" "$APP" 2>&1 | tee "$TEST_DIR/install.log"
# Resolve the installation while the simulator is idle. Avoid making the
# renderer receipt depend on another simctl call during a cold Metal launch.
APP_DATA="$(ios_test_run 120 xcrun simctl get_app_container "$DEVICE" com.orcaslicer.preview-smoke data)"
[[ -d "$APP_DATA" ]]
printf '%s\n' "$APP_DATA" > "$RUNTIME_DIR/renderer-container"
SOURCE_COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
SIMCTL_CHILD_ORCA_GRAPHICS_SOURCE="$SOURCE_COMMIT" \
  ios_test_run 90 xcrun simctl launch --stdout="$APP_DATA/tmp/renderer.out" --stderr="$APP_DATA/tmp/renderer.err" \
    "$DEVICE" com.orcaslicer.preview-smoke | tee "$TEST_DIR/launch.log"
ios_test_run 255 python3 - "$APP_DATA" "$TEST_DIR" <<'PYRESULT'
from pathlib import Path
import json, shutil, sys, time
source = Path(sys.argv[1]) / 'tmp/preview-renderer.json'
deadline = time.monotonic() + 240
phase = None
while True:
    try:
        receipt = json.loads(source.read_text())
        if receipt.get('phase') != phase:
            phase = receipt.get('phase')
            print(f'Renderer phase: {phase}', flush=True)
        completed = receipt.get('completed') is True
    except (FileNotFoundError, json.JSONDecodeError):
        completed = False
    if completed:
        break
    if time.monotonic() >= deadline:
        if source.is_file():
            shutil.copy2(source, Path(sys.argv[2]) / source.name)
        raise SystemExit('No completed renderer result within 240 seconds; any partial receipt was preserved')
    time.sleep(1)
shutil.copy2(source, Path(sys.argv[2]) / source.name)
beads = source.with_name('layered-beads.png')
if beads.is_file():
    shutil.copy2(beads, Path(sys.argv[2]) / beads.name)
for name in ['prepare-xray.png', 'outline-clear.png', 'outline-left.png', 'outline-right.png', 'painted-filaments.png', 'cursor-half.png', 'cursor-full.png']:
    frame = source.with_name(name)
    if frame.is_file():
        shutil.copy2(frame, Path(sys.argv[2]) / name)
PYRESULT
ios_test_run 20 python3 "$ROOT/scripts/check_ios_preview_receipt.py" \
  "$TEST_DIR/preview-renderer.json" "$SOURCE_COMMIT"
# A receipt must come from a still-running app, not a process that crashed later.
ios_test_run 90 xcrun simctl terminate "$DEVICE" com.orcaslicer.preview-smoke
)
renderer_status=$?
fi
if [[ -f "$RUNTIME_DIR/renderer-container" ]]; then
  APP_DATA="$(cat "$RUNTIME_DIR/renderer-container")"
fi
layout_status=0
if (( layout_requested )); then
  if (( renderer_status != 0 && renderer_build_status == 0 )); then
    record_renderer_failure
    renderer_failure_recorded=1
    ios_test_run 20 xcrun simctl terminate "$DEVICE" com.orcaslicer.preview-smoke >/dev/null 2>&1 || true
  fi
  bash "$ROOT/scripts/test_ios_workspace_layout.sh" "$DEVICE" "$RUNTIME" "$PHONE"
  layout_status=$?
fi
set -e
if (( renderer_status != 0 )); then exit "$renderer_status"; fi
exit "$layout_status"
