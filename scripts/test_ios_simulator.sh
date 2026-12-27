#!/usr/bin/env bash
# Run the linked mobile ABI against a real iOS Simulator runtime.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="${1:-$(uname -m)}"
if [[ "$ARCH" != "$(uname -m)" || ( "$ARCH" != arm64 && "$ARCH" != x86_64 ) ]]; then
  echo "Simulator architecture must be arm64 or x86_64 and match the Mac host" >&2
  exit 1
fi
# shellcheck source=scripts/ios_simulator_helpers.sh
source "$ROOT/scripts/ios_simulator_helpers.sh"
SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
TEST_DIR="$ROOT/build_logs/simulator-smoke"
mkdir -p "$TEST_DIR"
# Check the exact linked binary first, before generating large fixtures or
# booting CoreSimulator. Keep the result even when dyld prevents a launch.
APP_BUNDLE="$ROOT/build-ios-app/Build/Products/Release-iphonesimulator/OrcaSlicer.app"
{
  git -C "$ROOT" rev-parse HEAD
  shasum -a 256 "$APP_BUNDLE/OrcaSlicer"
  otool -L "$APP_BUNDLE/OrcaSlicer"
  python3 "$ROOT/scripts/audit_ios_app.py" "$APP_BUNDLE" iphonesimulator --arch "$ARCH" --require-plugins
} 2>&1 | tee "$TEST_DIR/preflight.log"
python3 "$ROOT/scripts/make_ios_3mf_fixture.py" "$TEST_DIR/orca-project.3mf" --padding-mib 100 --mesh-subdivisions 600
python3 - "$TEST_DIR/dense-mesh.3mf" <<'PYMESH'
import sys
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as archive:
    model = archive.getinfo('3D/3dmodel.model')
    if model.file_size <= 100 * 1024 * 1024:
        raise SystemExit('Dense 3MF must contain more than 100 MiB of model XML')
    print(f'Dense 3MF model XML: {model.file_size:,} bytes ({model.compress_size:,} bytes compressed)')
PYMESH
cp "$ROOT/tests/data/utf8_part_names.step" "$TEST_DIR/part-names.STP"
cp "$ROOT/tests/data/texture_import/two_color_png.glb" "$TEST_DIR/textured.glb"
# Use a runtime from the selected Xcode SDK family. Hosted runners can also
# contain several runtime families; keep the build and test toolchains aligned.
SDK_VERSION="$(xcrun --sdk iphonesimulator --show-sdk-version)"
RUNTIME="$(ios_test_runtime "$SDK_VERSION")"
echo "Simulator runtime: $RUNTIME; selected SDK: $SDK_VERSION"
PHONE="$(ios_test_phone "$RUNTIME")"
{
  git -C "$ROOT" rev-parse HEAD
  xcodebuild -version
  echo "SDK $SDK_VERSION"
  echo "$RUNTIME"
  echo "$PHONE"
  uname -m
} | tee "$TEST_DIR/simulator-target.txt"
DEVICE="$(ios_test_run 120 xcrun simctl create OrcaEngineSmoke "$PHONE" "$RUNTIME")"
cleanup() {
  smoke_exit=$?
  if [[ "$smoke_exit" != 0 ]]; then
    if ios_test_run 15 xcrun simctl io "$DEVICE" screenshot "$TEST_DIR/failure.png" >/dev/null 2>&1; then
      printf 'Simulator display at failure, captured with xcrun simctl io.\nDevice: %s\nRuntime: %s\nExit status: %s\n' \
        "$DEVICE" "$RUNTIME" "$smoke_exit" > "$TEST_DIR/failure.txt"
    fi
    ios_test_run 20 xcrun simctl spawn "$DEVICE" log show --last 3m --style compact \
      --predicate 'process == "OrcaSlicer"' > "$TEST_DIR/app-diagnostic.log" 2>&1 || true
    ios_test_run 20 xcrun simctl spawn "$DEVICE" launchctl list > "$TEST_DIR/simulator-processes.log" 2>&1 || true
    ios_test_run 20 xcrun simctl spawn "$DEVICE" log show --last 3m --style compact \
      --predicate 'process == "SpringBoard" OR process == "runningboardd" OR process == "launchd_sim" OR process == "installd"' \
      > "$TEST_DIR/launcher-diagnostic.log" 2>&1 || true
    python3 - "$TEST_DIR" "${APP_DATA:-}" "${APP_BUNDLE:-}" <<'PYDIAG'
from pathlib import Path
import json
import plistlib
import shutil
import sys
output = Path(sys.argv[1])
container = Path(sys.argv[2]) if sys.argv[2] else None
bundle = Path(sys.argv[3]) if sys.argv[3] else None
if bundle and (bundle / 'Info.plist').is_file():
    with (bundle / 'Info.plist').open('rb') as stream:
        (output / 'built-app-info.json').write_text(json.dumps(plistlib.load(stream), indent=2, default=str))
if container and container.is_dir():
    markers = list((container / 'tmp').glob('orca-*-smoke.txt'))
    (output / 'startup-markers.json').write_text(json.dumps([str(path.relative_to(container)) for path in markers]))
    for marker in markers:
        shutil.copy2(marker, output / marker.name)
for crash in sorted((Path.home() / 'Library/Logs/DiagnosticReports').glob('OrcaSlicer*.ips'), key=lambda p: p.stat().st_mtime)[-3:]:
    shutil.copy2(crash, Path(sys.argv[1]) / crash.name)
PYDIAG
  fi
  ios_test_run 20 xcrun simctl shutdown "$DEVICE" >/dev/null 2>&1 || true
  ios_test_run 20 xcrun simctl delete "$DEVICE" >/dev/null 2>&1 || true
}
trap cleanup EXIT
ios_test_run 120 xcrun simctl boot "$DEVICE"
ios_test_run 360 xcrun simctl bootstatus "$DEVICE" -b 2>&1 | tee "$TEST_DIR/boot-$DEVICE.log"
# Capture the built app before the independent native CLI smoke test can fail.
codesign --force --deep --sign - "$APP_BUNDLE"
ios_test_run 240 xcrun simctl install "$DEVICE" "$APP_BUNDLE"
APP_DATA="$(ios_test_run 120 xcrun simctl get_app_container "$DEVICE" com.orcaslicer.ios data)"
mkdir -p "$APP_DATA/Documents"
cp "$TEST_DIR/orca-project.3mf" "$APP_DATA/Documents/ios-import-smoke.3mf"
ios_test_run 90 xcrun simctl launch "$DEVICE" com.orcaslicer.ios --test-view-metadata --test-document-import --test-session-gate --test-instance-history --test-bundled-plugin --test-save-presets \
  | tee "$TEST_DIR/app-launch.log"
# Wait for the app's full profile startup, not just its initial process spawn.
python3 - "$APP_DATA" <<'PYREADY'
from pathlib import Path
import sys
import time
container = Path(sys.argv[1])
stamp = container / 'Documents/OrcaSlicer/.ios-system-profiles-revision'
import_result = container / 'tmp/orca-document-import-smoke.txt'
deadline = time.monotonic() + 180
while not stamp.is_file() or not import_result.is_file():
    if time.monotonic() >= deadline:
        raise SystemExit('App did not finish system-profile startup within 180 seconds')
    time.sleep(1)
# The import marker is written just before SwiftUI displays the imported model.
time.sleep(1)
PYREADY
ios_test_run 20 xcrun simctl io "$DEVICE" screenshot "$TEST_DIR/app-launch.png"
printf 'OrcaSlicer on %s after profile startup and fixture import.\nCapture source: xcrun simctl io, before the native engine smoke test.\nRuntime: %s\nSDK: %s\n' \
  "$PHONE" "$RUNTIME" "$SDK_VERSION" > "$TEST_DIR/app-launch.txt"
python3 - "$APP_DATA" "$APP_BUNDLE" <<'PYTEST'
from pathlib import Path
import sys
root = Path(sys.argv[1]) / 'tmp'
metadata = root / 'orca-view-metadata-smoke.txt'
if not metadata.is_file():
    raise SystemExit('Missing small-stack view metadata test result')
print(metadata.read_text())
ownership = root / 'orca-session-gate-smoke.txt'
if not ownership.is_file() or not ownership.read_text().startswith('PASS:'):
    raise SystemExit('Public session ownership test failed or did not run')
print(ownership.read_text())
history = root / 'orca-instance-history-smoke.txt'
if not history.is_file() or not history.read_text().startswith('PASS:'):
    raise SystemExit('Native instance/empty-plate Undo/Redo test failed or did not run')
print(history.read_text())
if (Path(sys.argv[2]) / 'Frameworks/Python.framework/Python').is_file():
    plugin = root / 'orca-plugin-smoke.txt'
    if not plugin.is_file() or not plugin.read_text().startswith('PASS:'):
        raise SystemExit('Bundled post-processing plugin or Zmod verification failed')
    print(plugin.read_text())
saved = root / 'orca-preset-save-smoke.txt'
if not saved.is_file() or not saved.read_text().startswith('PASS:'):
    raise SystemExit(saved.read_text() if saved.is_file() else 'Missing app preset save result')
print(saved.read_text())
camera = root / 'orca-camera-smoke.txt'
if not camera.is_file() or not camera.read_text().startswith('PASS:'):
    raise SystemExit('Camera pan/orbit/zoom smoke test failed')
print(camera.read_text())
print((root / 'orca-document-import-smoke.txt').read_text())
print('PASS: app completed engine and system-profile startup')
PYTEST

xcrun --sdk iphonesimulator clang++ -std=c++17 -arch "$ARCH" \
  -isysroot "$SDK_PATH" -mios-simulator-version-min=16.0 \
  -I "$ROOT/src/ios" "$ROOT/ios/tests/engine_smoke.cpp" \
  "$ROOT/build-ios-iphonesimulator-${ARCH}/engine_bundle/lib/liborca_engine.a" \
  -lc++ -lz -liconv -lexpat -framework Foundation -framework ModelIO \
  -framework Security -framework SystemConfiguration -framework UIKit \
  -framework SceneKit -framework Network -o "$TEST_DIR/engine_smoke"
codesign --force --sign - "$TEST_DIR/engine_smoke"
# Compare the production reader to a desktop AD5X slice independently of the
# mobile slicer's output. This fixture is never sent to a print host.
gzip -dc "$ROOT/ios/tests/fixtures/desktop-ad5x-support.gcode.gz" > "$TEST_DIR/desktop-support.gcode"
echo "1e7195e6ac7fce7ece77eafedd49f7ea241dfa125eb625b05e5abb5ab3d9c23b  $TEST_DIR/desktop-support.gcode" | shasum -a 256 -c -
ios_test_run 90 xcrun simctl spawn "$DEVICE" "$TEST_DIR/engine_smoke" "$TEST_DIR" "$APP_BUNDLE" --desktop-support \
  2>&1 | tee "$TEST_DIR/desktop-support.log"
# Preserve the app sandbox while forcing a new process and C++ session.
ios_test_run 90 xcrun simctl terminate "$DEVICE" com.orcaslicer.ios
ios_test_run 120 xcrun simctl launch "$DEVICE" com.orcaslicer.ios --test-restore-presets --test-sliced-project
python3 - "$APP_DATA" "$TEST_DIR" <<'PYRESTORE'
from pathlib import Path
import sys
import time
marker = Path(sys.argv[1]) / 'tmp/orca-preset-restore-smoke.txt'
deadline = time.monotonic() + 180
while not marker.is_file() and time.monotonic() < deadline:
    time.sleep(1)
if not marker.is_file():
    raise SystemExit('The second app process did not report restored preset values')
result = marker.read_text()
(Path(sys.argv[2]) / marker.name).write_text(result)
if not result.startswith('PASS:'):
    raise SystemExit(result)
print(result)
marker = marker.with_name('orca-sliced-project-smoke.txt')
deadline = time.monotonic() + 240
while not marker.is_file() and time.monotonic() < deadline:
    time.sleep(1)
if not marker.is_file():
    raise SystemExit('No result for Slice all and the sliced project round trip')
result = marker.read_text()
(Path(sys.argv[2]) / marker.name).write_text(result)
if not result.startswith('PASS:'):
    raise SystemExit(result)
print(result)
time.sleep(2)
PYRESTORE
ios_test_run 60 xcrun simctl io "$DEVICE" screenshot "$TEST_DIR/batch-preview-after-relaunch.png"
ios_test_run 90 xcrun simctl terminate "$DEVICE" com.orcaslicer.ios
# Run the dense import separately so its allocations are released before later tests.
ios_test_run 90 xcrun simctl spawn "$DEVICE" "$TEST_DIR/engine_smoke" "$TEST_DIR" "$APP_BUNDLE" --dense-mesh \
  2>&1 | tee "$TEST_DIR/dense-mesh.log"
ios_test_run 90 xcrun simctl spawn "$DEVICE" "$TEST_DIR/engine_smoke" "$TEST_DIR" "$APP_BUNDLE" --filament-migration \
  > "$TEST_DIR/filament-migration.log" 2>&1 || { cat "$TEST_DIR/filament-migration.log"; exit 1; }
cat "$TEST_DIR/filament-migration.log"
ios_test_run 180 xcrun simctl spawn "$DEVICE" "$TEST_DIR/engine_smoke" "$TEST_DIR" "$APP_BUNDLE" \
  2>&1 | tee "$TEST_DIR/result.log"

# Build test products for the generic simulator so device-specific asset
# thinning does not delay fresh devices. The tests still run on named devices.
ios_test_run 600 xcodebuild build-for-testing -project "$ROOT/ios/OrcaSlicer.xcodeproj" \
  -scheme OrcaSlicerUITests -configuration Release -sdk iphonesimulator \
  -destination "generic/platform=iOS Simulator" -derivedDataPath "$ROOT/build-ios-app" CODE_SIGNING_ALLOWED=NO ARCHS="$ARCH" \
  2>&1 | tee "$TEST_DIR/ui-build.log"
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --force --deep --sign - "$ROOT/build-ios-app/Build/Products/Release-iphonesimulator/OrcaSlicerUITests-Runner.app"
UI_RUN_FILE="$(python3 - "$ROOT/build-ios-app/Build/Products" <<'PYRUNFILE'
from pathlib import Path
import sys
files = list(Path(sys.argv[1]).glob('OrcaSlicerUITests_*.xctestrun'))
if len(files) != 1:
    raise SystemExit(f'Expected one UI test run file, found {files}')
print(files[0])
PYRUNFILE
)"

run_workspace_tests() {
  local result="$1" attachments="$2" log="$3"
  shift 3
  local test_status=0 export_status=0
  ios_test_run 360 xcodebuild test-without-building -xctestrun "$UI_RUN_FILE" \
    -destination "id=$DEVICE" -parallel-testing-enabled NO "$@" \
    -resultBundlePath "$TEST_DIR/$result" 2>&1 | tee "$TEST_DIR/$log" || test_status=$?
  # Keep named screenshots already captured by the UI tests even when a
  # later assertion fails. The test status still takes precedence.
  if [[ -d "$TEST_DIR/$result" || "$test_status" == 0 ]]; then
    ios_test_run 60 xcrun xcresulttool export attachments --path "$TEST_DIR/$result" \
      --output-path "$TEST_DIR/$attachments" || export_status=$?
  fi
  if (( test_status != 0 )); then return "$test_status"; fi
  return "$export_status"
}

# A narrow phone and a large tablet exercise real adaptive SwiftUI layouts.
ios_test_run 20 xcrun simctl shutdown "$DEVICE"
ios_test_run 20 xcrun simctl delete "$DEVICE"
for variant in compact tablet; do
  device_type="$(ios_test_device_type "$RUNTIME" "$variant")"
  printf '%s %s\n' "$variant" "$device_type" | tee -a "$TEST_DIR/simulator-target.txt"
  DEVICE="$(ios_test_run 120 xcrun simctl create "OrcaWorkspace-$variant" "$device_type" "$RUNTIME")"
  ios_test_run 120 xcrun simctl boot "$DEVICE"
  ios_test_run 360 xcrun simctl bootstatus "$DEVICE" -b 2>&1 | tee "$TEST_DIR/boot-$DEVICE.log"
  ios_test_run 240 xcrun simctl install "$DEVICE" "$APP_BUNDLE"
  APP_DATA="$(ios_test_run 120 xcrun simctl get_app_container "$DEVICE" com.orcaslicer.ios data)"
  mkdir -p "$APP_DATA/Documents"
  cp "$TEST_DIR/orca-project.3mf" "$APP_DATA/Documents/ios-import-smoke.3mf"
  cp "$TEST_DIR/desktop-support.gcode" "$APP_DATA/Documents/ios-support-smoke.gcode"
  cp "$TEST_DIR/cube.gcode" "$APP_DATA/Documents/ios-gcode-smoke.gcode"
  ios_test_run 90 xcrun simctl launch "$DEVICE" com.orcaslicer.ios --test-view-metadata --test-document-import
  python3 - "$APP_DATA" "$variant" <<'PYLAYOUT'
from pathlib import Path
import json
import sys
import time
root = Path(sys.argv[1]) / 'tmp'
deadline = time.monotonic() + 180
previous = None
while True:
    marker = root/'orca-document-import-smoke.txt'
    geometry = root/'orca-workspace-layout.json'
    try:
        layout = json.loads(geometry.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        layout = None
    if marker.is_file() and layout and layout == previous and layout['height'] > layout['width']:
        break
    previous = layout
    if time.monotonic() > deadline:
        raise SystemExit('Responsive workspace did not finish loading/rotating')
    time.sleep(1)
if sys.argv[2] == 'compact':
    assert layout['width'] <= 400 and not layout['sidebar'], layout
else:
    assert layout['width'] >= 1000 and layout['sidebar'], layout
print('PASS: responsive workspace', sys.argv[2], layout)
PYLAYOUT
  ios_test_run 20 xcrun simctl io "$DEVICE" screenshot "$TEST_DIR/$variant-workspace.png"
  cp "$APP_DATA/tmp/orca-workspace-layout.json" "$TEST_DIR/$variant-workspace.json"
  # Fail if a marker was written but the app subsequently crashed.
  ios_test_run 20 xcrun simctl terminate "$DEVICE" com.orcaslicer.ios
  if [[ "$variant" == compact ]]; then
    run_workspace_tests compact-preview.xcresult compact-ui-attachments compact-ui-test.log \
      -only-testing:OrcaSlicerUITests/WorkspaceUITests/testPreviewNavigation \
      -only-testing:OrcaSlicerUITests/WorkspaceUITests/testDesktopSupportPreview \
      -only-testing:OrcaSlicerUITests/WorkspaceUITests/testGCodePreview
  fi
  if [[ "$variant" == tablet ]]; then
    # Rotate the simulated device through XCTest. A multitasking app cannot
    # force interface orientation through UIWindowScene.requestGeometryUpdate.
    run_workspace_tests tablet-orientation.xcresult ui-attachments ui-test.log
    # XCTest may reinstall the app and replace its data container.
    APP_DATA="$(ios_test_run 120 xcrun simctl get_app_container "$DEVICE" com.orcaslicer.ios data)"
    cp "$APP_DATA/tmp/orca-workspace-landscape.json" "$TEST_DIR/tablet-landscape.json"
  fi
  ios_test_run 20 xcrun simctl shutdown "$DEVICE"
  ios_test_run 20 xcrun simctl delete "$DEVICE"
done
