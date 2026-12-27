#!/usr/bin/env bash
# Type-check the linked Swift/C interface without waiting for C++ dependencies.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${1:-iphonesimulator}"
case "$SDK" in
  iphoneos) SWIFT_TARGET=arm64-apple-ios16.0 ;;
  iphonesimulator) SWIFT_TARGET=arm64-apple-ios16.0-simulator ;;
  iphonesimulator-layout)
    # Match the standalone workspace bundle's Swift flags before CoreSimulator boots.
    SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
    xcrun --sdk iphonesimulator swiftc -typecheck -parse-as-library -swift-version 5 \
      -sdk "$SDK_PATH" -target "$(uname -m)-apple-ios16.0-simulator" -D ORCA_LAYOUT_SMOKE \
      -I "$ROOT/src/ios" -import-objc-header "$ROOT/ios/OrcaSlicerApp/Bridging-Header.h" \
      "$ROOT"/ios/OrcaSlicerApp/*.swift "$ROOT/ios/tests/WorkspaceLayoutSmoke.swift"
    exit 0 ;;
  macosx) ;;
  *) echo "Expected iphoneos, iphonesimulator, iphonesimulator-layout or macosx" >&2; exit 2 ;;
esac
check_apple_sources() {
SDK_PATH="$(xcrun --sdk "$SDK" --show-sdk-path)"
xcrun --sdk "$SDK" swiftc -typecheck -parse-as-library -swift-version 5 \
  -D ORCA_LINKED -D ORCA_BUNDLED_PLUGINS -sdk "$SDK_PATH" -target "$SWIFT_TARGET" \
  -I "$ROOT/src/ios" -import-objc-header "$ROOT/ios/OrcaSlicerApp/Bridging-Header.h" \
  "$ROOT/ios/OrcaSlicerApp/OrcaSlicerApp.swift" \
  "$ROOT/ios/OrcaSlicerApp/OrcaEngine.swift" \
  "$ROOT/ios/OrcaSlicerApp/GCodePreviewData.swift" \
  "$ROOT/ios/OrcaSlicerApp/ToolpathOBJExport.swift" \
  "$ROOT/ios/OrcaSlicerApp/PlateMeasurement.swift" \
  "$ROOT/ios/OrcaSlicerApp/NativeOptionReader.swift" \
  "$ROOT/ios/OrcaSlicerApp/WorkspaceShortcuts.swift" \
  "$ROOT/ios/OrcaSlicerApp/SceneBenchmark.swift" \
  "$ROOT/ios/OrcaSlicerApp/PlateSceneView.swift" \
  "$ROOT/ios/OrcaSlicerApp/ProcessOptions.swift" \
  "$ROOT/ios/OrcaSlicerApp/PrinterSetup.swift" \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/ElegooLinkClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/NetworkDiagnostics.swift" \
  "$ROOT/ios/OrcaSlicerApp/DesktopHelp.swift" \
  "$ROOT/ios/OrcaSlicerApp/Publish3MF.swift" \
  "$ROOT/ios/OrcaSlicerApp/ConnectionsPanel.swift" \
  "$ROOT/ios/OrcaSlicerApp/StartupRecovery.swift" \
  "$ROOT/ios/OrcaSlicerApp/StartupRecoveryView.swift" \
  "$ROOT/ios/OrcaSlicerApp/RecentFilePreview.swift" \
  "$ROOT/ios/OrcaSlicerApp/DocumentImport.swift" \
  "$ROOT/ios/OrcaSlicerApp/NativeDocumentPicker.swift" \
  "$ROOT/ios/OrcaSlicerApp/OrcaCloudAPI.swift" \
  "$ROOT/ios/OrcaSlicerApp/NativeCloudSignIn.swift" \
  "$ROOT/ios/OrcaSlicerApp/OrcaCloudAccount.swift" \
  "$ROOT/ios/OrcaSlicerApp/CloudAccountPanel.swift" \
  "$ROOT/ios/OrcaSlicerApp/FlashforgeClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/FlashforgeTCPClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/BundledDockPanel.swift" \
  "$ROOT/ios/OrcaSlicerApp/NativePostProcessing.swift"

python3 -m unittest discover -s "$ROOT/scripts/tests" -p test_ios_settings_catalog.py -v

if [[ "$SDK" == iphonesimulator ]]; then
  PLATFORM_PATH="$(xcrun --sdk "$SDK" --show-sdk-platform-path)"
  xcrun --sdk "$SDK" swiftc -typecheck -parse-as-library -swift-version 5 \
    -sdk "$SDK_PATH" -target "$SWIFT_TARGET" \
    -F "$PLATFORM_PATH/Developer/Library/Frameworks" \
    -I "$PLATFORM_PATH/Developer/usr/lib" \
    "$ROOT/ios/tests/WorkspaceUITests.swift"
fi

}

# On CI the SDKs and host fixtures run independently to keep all failures
# observable. A direct SDK invocation continues to run the complete suite.
if [[ "$SDK" != macosx ]]; then
    check_apple_sources
    if [[ "${ORCA_IOS_SKIP_HOST_FIXTURES:-0}" == 1 ]]; then exit 0; fi
fi

# Each fixture may launch a local HTTP or TCP child. Bound both startup
# and teardown, and stop the whole group on timeout so no server survives.
run_host_fixture() {
    python3 - "$@" <<'PYFIXTURE'
import os, signal, subprocess, sys

name = os.path.basename(sys.argv[1])
print(f"Running host fixture {name}", flush=True)
proc = subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL, start_new_session=True)
try:
    code = proc.wait(timeout=180)
except subprocess.TimeoutExpired:
    print(f"Host fixture {name} timed out after 180s", file=sys.stderr)
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    proc.wait()
    sys.exit(124)
if code:
    sys.exit(f"Host fixture {name} exited with status {code}")
PYFIXTURE
}

bash "$ROOT/scripts/test_ios_sliced_archive.sh"

# Run storage and credential-isolation checks with injected secrets on the Mac host.
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  -D ORCA_RECENT_PARSER_ONLY "$ROOT/ios/OrcaSlicerApp/RecentFilePreview.swift" \
  "$ROOT/ios/tests/recent_file_preview_smoke.swift" -o "$TEST_DIR/recent-file-preview"
run_host_fixture "$TEST_DIR/recent-file-preview"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterSetup.swift" \
  "$ROOT/ios/tests/printer_setup_smoke.swift" -o "$TEST_DIR/printer-setup"
run_host_fixture "$TEST_DIR/printer-setup"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/NetworkDiagnostics.swift" \
  "$ROOT/ios/tests/network_diagnostics_smoke.swift" -o "$TEST_DIR/network-diagnostics"
run_host_fixture "$TEST_DIR/network-diagnostics" "$ROOT/ios/tests/network_diagnostics_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/DesktopHelp.swift" \
  "$ROOT/ios/tests/desktop_help_smoke.swift" -o "$TEST_DIR/desktop-help"
run_host_fixture "$TEST_DIR/desktop-help" "$ROOT/ios/tests/desktop_help_server.py" "$ROOT/resources/data/hints.ini"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/Publish3MF.swift" \
  "$ROOT/ios/tests/publish_3mf_smoke.swift" -o "$TEST_DIR/publish-3mf"
run_host_fixture "$TEST_DIR/publish-3mf"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/WorkspaceShortcuts.swift" \
  "$ROOT/ios/tests/workspace_shortcuts_smoke.swift" -o "$TEST_DIR/workspace-shortcuts"
run_host_fixture "$TEST_DIR/workspace-shortcuts"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/NativeOptionReader.swift" \
  "$ROOT/ios/tests/native_option_reader_smoke.swift" -o "$TEST_DIR/native-option-reader"
run_host_fixture "$TEST_DIR/native-option-reader"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/tests/printer_connections_smoke.swift" -o "$TEST_DIR/printer-connections"
run_host_fixture "$TEST_DIR/printer-connections" "$ROOT/ios/tests/prusa_connect_fixture.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/tests/ultimaker_smoke.swift" -o "$TEST_DIR/ultimaker"
run_host_fixture "$TEST_DIR/ultimaker" "$ROOT/ios/tests/ultimaker_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/tests/obico_smoke.swift" -o "$TEST_DIR/obico"
run_host_fixture "$TEST_DIR/obico" "$ROOT/ios/tests/obico_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/tests/creality_print_smoke.swift" -o "$TEST_DIR/creality-print"
run_host_fixture "$TEST_DIR/creality-print" "$ROOT/ios/tests/creality_print_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/ElegooLinkClient.swift" \
  "$ROOT/ios/tests/elegoo_link_smoke.swift" -o "$TEST_DIR/elegoo-link"
run_host_fixture "$TEST_DIR/elegoo-link" "$ROOT/ios/tests/elegoo_link_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/tests/printer_os_smoke.swift" -o "$TEST_DIR/printer-os"
run_host_fixture "$TEST_DIR/printer-os" "$ROOT/ios/tests/printer_os_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/tests/simplyprint_smoke.swift" -o "$TEST_DIR/simplyprint"
run_host_fixture "$TEST_DIR/simplyprint" "$ROOT/ios/tests/simplyprint_server.py"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/StartupRecovery.swift" \
  "$ROOT/ios/tests/startup_recovery_smoke.swift" -o "$TEST_DIR/startup-recovery"
run_host_fixture "$TEST_DIR/startup-recovery"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/DocumentImport.swift" \
  "$ROOT/ios/tests/document_import_smoke.swift" -o "$TEST_DIR/document-import"
run_host_fixture "$TEST_DIR/document-import"
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/OrcaCloudAPI.swift" \
  "$ROOT/ios/tests/cloud_api_smoke.swift" -o "$TEST_DIR/cloud-api"
run_host_fixture "$TEST_DIR/cloud-api"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/FlashforgeClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/FlashforgeTCPClient.swift" \
  "$ROOT/ios/tests/flashforge_smoke.swift" -o "$TEST_DIR/flashforge"
run_host_fixture "$TEST_DIR/flashforge"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/FlashforgeClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/FlashforgeTCPClient.swift" \
  "$ROOT/ios/tests/flashforge_tcp_smoke.swift" -o "$TEST_DIR/flashforge-tcp"
run_host_fixture "$TEST_DIR/flashforge-tcp" "$ROOT/ios/tests/flashforge_tcp_server.py"
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PrinterConnections.swift" \
  "$ROOT/ios/OrcaSlicerApp/CrealityPrintClient.swift" \
  "$ROOT/ios/OrcaSlicerApp/OrcaCloudAPI.swift" \
  "$ROOT/ios/OrcaSlicerApp/OrcaCloudAccount.swift" \
  "$ROOT/ios/tests/cloud_account_smoke.swift" -o "$TEST_DIR/cloud-account"
run_host_fixture "$TEST_DIR/cloud-account"

python3 "$ROOT/scripts/make_ios_postprocess_fixtures.py" "$TEST_DIR/zmod"
xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/NativePostProcessing.swift" \
  "$ROOT/ios/tests/postprocessing_smoke.swift" -o "$TEST_DIR/post-processing"
run_host_fixture "$TEST_DIR/post-processing" "$TEST_DIR/zmod"

xcrun --sdk macosx swiftc -O -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/GCodePreviewData.swift" \
  "$ROOT/ios/OrcaSlicerApp/PlateMeasurement.swift" \
  "$ROOT/ios/tests/preview_source_smoke.swift" -o "$TEST_DIR/preview-source"
run_host_fixture "$TEST_DIR/preview-source"

xcrun --sdk macosx swiftc -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/PlateMeasurement.swift" \
  "$ROOT/ios/tests/measurement_smoke.swift" -o "$TEST_DIR/measurement"
run_host_fixture "$TEST_DIR/measurement"

xcrun --sdk macosx swiftc -O -parse-as-library -swift-version 5 \
  "$ROOT/ios/OrcaSlicerApp/ToolpathOBJExport.swift" \
  "$ROOT/ios/tests/toolpath_obj_smoke.swift" -o "$TEST_DIR/toolpath-obj"
run_host_fixture "$TEST_DIR/toolpath-obj"
