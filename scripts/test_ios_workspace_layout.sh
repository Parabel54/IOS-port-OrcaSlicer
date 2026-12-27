#!/usr/bin/env bash
# Install the real SwiftUI app without native libraries on the renderer's booted phone.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/ios_simulator_helpers.sh
source "$ROOT/scripts/ios_simulator_helpers.sh"
DEVICE="${1:?Expected the booted renderer simulator UUID}"
RUNTIME="${2:?Expected the renderer runtime}"
PHONE="${3:?Expected the renderer phone type}"
SOURCE_COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk iphonesimulator --show-sdk-version)"
[[ "$RUNTIME" == com.apple.CoreSimulator.SimRuntime.iOS-"${SDK_VERSION%%.*}"-* ]]
ARCH="$(uname -m)"
TEST_DIR="$ROOT/build_logs/workspace-layout"
WORK_DIR="$(mktemp -d)"
APP="$WORK_DIR/OrcaWorkspaceLayout.app"
BUNDLE="com.orcaslicer.workspace-layout-smoke"
APP_DATA=""
mkdir -p "$TEST_DIR" "$APP"
for result in prepare.png preview.png device.png failure.png prepare.ready.json preview.ready.json device.ready.json \
              layout-complete.txt layout-error.txt workspace-layout.json app.out app.err installed-target.json; do
  if [[ -f "$TEST_DIR/$result" ]]; then unlink "$TEST_DIR/$result"; fi
done
cleanup() {
  test_exit=$?
  if [[ -n "$APP_DATA" ]]; then
    for file in app.err app.out prepare.ready.json preview.ready.json device.ready.json layout-error.txt layout-complete.txt; do
      if [[ -f "$APP_DATA/tmp/$file" ]]; then cp "$APP_DATA/tmp/$file" "$TEST_DIR/" || true; fi
    done
    if [[ "$test_exit" != 0 ]]; then
      ios_test_run 30 xcrun simctl io "$DEVICE" screenshot "$TEST_DIR/failure.png" >/dev/null 2>&1 || true
      ios_test_run 20 xcrun simctl terminate "$DEVICE" "$BUNDLE" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

python3 - "$ROOT/ios/OrcaSlicerApp/Info.plist" "$APP/Info.plist" "$BUNDLE" "$SOURCE_COMMIT" <<'PYINFO'
import plistlib
import sys
from pathlib import Path

source, destination, bundle, revision = sys.argv[1:]
info = plistlib.loads(Path(source).read_bytes())
info.update(CFBundleIdentifier=bundle, CFBundleExecutable="OrcaWorkspaceLayout",
            CFBundleDisplayName="Orca Workspace Layout", CFBundleShortVersionString="1.0",
            MinimumOSVersion="16.0", UIDeviceFamily=[1, 2], CFBundleSupportedPlatforms=["iPhoneSimulator"],
            OrcaBuildSourceRevision=revision, OrcaBuildRevision=revision, OrcaProfileRevision=revision,
            UILaunchScreen={})
Path(destination).write_bytes(plistlib.dumps(info))
PYINFO
cp "$ROOT/ios/OrcaSlicerApp/OrcaSlicerLogo.png" "$ROOT"/ios/OrcaSlicerApp/process_*.json "$APP/"
cp "$ROOT/resources/data/hints.ini" "$APP/"
printf '%s\n' "$SOURCE_COMMIT" "SDK $SDK_VERSION" "$RUNTIME" "$PHONE" "$DEVICE" "$ARCH" > "$TEST_DIR/simulator-target.txt"
xcodebuild -version >> "$TEST_DIR/simulator-target.txt"
# Build one owned object before linking. The batch driver previously invoked
# clang with 32 missing per-file temporary objects on the Intel simulator.
target="$ARCH-apple-ios16.0-simulator"
object="$WORK_DIR/OrcaWorkspaceLayout.o"
ios_test_run 600 xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 5 \
  -sdk "$SDK_PATH" -target "$target" -whole-module-optimization -Onone \
  -module-name OrcaWorkspaceLayout -emit-object \
  -D ORCA_LAYOUT_SMOKE -I "$ROOT/src/ios" -import-objc-header "$ROOT/ios/OrcaSlicerApp/Bridging-Header.h" \
  "$ROOT"/ios/OrcaSlicerApp/*.swift "$ROOT/ios/tests/WorkspaceLayoutSmoke.swift" \
  -o "$object" 2>&1 | tee "$TEST_DIR/build.log"
if [[ ! -s "$object" ]]; then
  echo "Missing workspace object after Swift compilation" | tee -a "$TEST_DIR/build.log" >&2
  exit 1
fi
ios_test_run 120 xcrun --sdk iphonesimulator swiftc -sdk "$SDK_PATH" -target "$target" \
  "$object" -Xlinker -dead_strip_dylibs -o "$APP/OrcaWorkspaceLayout" 2>&1 | tee -a "$TEST_DIR/build.log"
codesign --force --sign - "$APP"
ios_test_run 120 xcrun simctl install "$DEVICE" "$APP" 2>&1 | tee "$TEST_DIR/install.log"
APP_DATA="$(ios_test_run 60 xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)"
[[ -d "$APP_DATA" ]]
ios_test_run 90 xcrun simctl launch --terminate-running-process \
  --stdout="$APP_DATA/tmp/app.out" --stderr="$APP_DATA/tmp/app.err" \
  "$DEVICE" "$BUNDLE" --test-workspace-layout | tee "$TEST_DIR/launch.log"
ios_test_run 190 python3 "$ROOT/scripts/check_ios_workspace_layout.py" \
  "$APP_DATA/tmp" "$TEST_DIR" "$DEVICE" "$SOURCE_COMMIT" "$RUNTIME" "$PHONE"
# The evidence must come from an app that stayed alive through all three captures.
ios_test_run 30 xcrun simctl terminate "$DEVICE" "$BUNDLE"
