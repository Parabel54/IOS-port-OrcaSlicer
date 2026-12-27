# iOS renderer validation

The fast validation workflow runs device SDK checks, simulator/UI-test source
checks, Mac host fixtures and a standalone graphics harness on both the Intel
build host and an Apple Silicon Xcode 27 runner.
Host fixtures exercise storage, document coordination, protocol requests and
post-processing with injected test data. They do not authenticate a real account
or connect to a physical printer.

## iOS 27, phone and tablet

The Xcode 27 jobs verify the SDK family before choosing a matching installed
runtime. The main phone target prefers iPhone 15. Read the recorded runtime
and model in `simulator-target.txt` for the actual selection. The linked
simulator job builds ARM64 libraries and installs the unsigned app, imports
a large 3MF, runs engine fixtures and exercises the SwiftUI workspace. Its
compact phone and 13-inch iPad checks require the expected sidebar behavior
and content width. A passing SDK compile alone cannot verify those layouts.

The faster `workspace-layout-ios27` artifact comes from the same SwiftUI
workspace compiled without the slicer, using a test-only mesh and synthetic
walls, infill and supports. The app signals readiness separately for Prepare,
Preview and Device before each simulator capture. Keep the three images,
source hash, runtime and geometry together. Review navigation, camera cube,
controls, plate visibility and whether a support color can be distinguished.
The linked app must still render toolpaths from a real slice.

On physical iOS 27 hardware, check a large import, background the app while
scrubbing Preview, resume, then close and reopen the app. The earlier
SceneKit exit watchdog occurred on iOS 26.4. Test the same transitions with
the intended installation method because simulator lifecycle checks cannot
establish the behavior of a third-party container.

## Graphics harness

`PreviewSmokeApp` is a test-only UIKit application compiled with the production
`PlateSceneView.swift`. It uses the selected iOS SDK's simulator runtime and does
not link the slicing engine. Its independent checks cover camera transforms and
projection, painted-filament GPU colors, progressive primitive ranges, actual
progressive GPU pixels, adjacent layers in the memory-saving renderer and
static preview geometry. The layered test measures repeated changes in
brightness across adjacent walls of the same filament. Its GPU snapshot is
retained with the JSON results for visual inspection.

The same app exercises the [bundled plugin host](ios-plugin-runtime.md). It
verifies G-code Stamp output and the Zmod checksum, the Dock Panel Demo, and
the original Fuzzy Slices script. The Fuzzy Slices check loads the signed
`math` and `_random` frameworks through the bundled interpreter and requires
actual jitter on the contour and hole of a fixture layer. Python failures
appear in the renderer receipt and simulator logs.

The app writes an atomic JSON receipt after each check. Progress receipts remain
incomplete until the complete suite finishes. A receipt contains the checkout
commit, named boolean results, completion/summary flags and camera assertion
locations with measured values. The script preserves a partial receipt on a
stalled run. Unified logs and failure screenshots supplement this durable data.

Acceptance requires explicit completion, the exact checked-out commit, every
required check and literal true results. A green summary or an incomplete file
cannot pass. The app must still be running when the script terminates it; a later
crash therefore fails the gate as well.

## Execution boundaries

The shared timeout helper forwards caller stdin separately from its own Python
source. Each simulator phase is bounded, including 360 seconds for cold runtime
migration and 240 seconds for app installation. Separate boot/install logs retain
infrastructure failures even when the simulator cannot serve unified logs.
Runtime selection stays within the chosen SDK's iOS version family.
Fresh devices isolate test state and are shut down/deleted during cleanup.

Full-app test products build for the generic simulator platform, reusing the
app's generic resource compilation. Device-specific thinning does not belong in
that build. The 600-second build bound remains separate from boot, install and
test bounds. Actual test-without-building commands select the intended phone or
tablet device and retain their required assertions.

SDK/interface checks, focused graphics, C++ implementation builds, native engine
execution, full-app UI tests and physical-device/printer acceptance are separate
evidence. Native integration builds the bridge against real dependencies before
bundling the engine and exercising simulator slicing/UI flows. Comparing a PR
checkout's tree with its source tree pins results to exact code. Job status alone
is insufficient evidence for a successful graphics or native-runtime result.

The full-app import fixture also requires a session-ownership receipt. It invokes
public model/configuration/painting/plate/undo actions under each import, slice
and preset ownership flag, and compares native bounds, settings, paint counts and
host history state. Every blocked action must leave them intact; a valid edit
must work when ownership is released. This deterministic fixture tests command
guards without intentionally racing native code.

A separate full-app history receipt exercises native instance deletion through
Undo/Redo, empty-plate settings, first-primitive history and failed snapshot
restoration. It uses real native serialization and public host commands; a
source/SDK check alone does not execute this fixture.

The native ABI executable prints an entry marker and line-buffered fixture
results. A timeout or abort retains completed assertions in the result log;
the marker distinguishes entering the executable from merely building it.
