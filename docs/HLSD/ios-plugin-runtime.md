# Bundled iOS plugin host

OrcaSlicer includes the bundled [G-code Stamp](../../sandboxes/orca_gcode_stamp_plugin_any.py). Its original Python source registers with the host and supplies the stamp settings. A build with bundled plugins exposes its toggle and optional comment in Process → Post-processing plugins. The toggle defaults to off. Settings persist on this device independently of the process preset. The cloud inventory continues to display account ownership and subscriptions independently.

## Dock Panel Demo

Open Files → Plugins → Dock Panel Demo. This runs the unchanged [desktop script](../../sandboxes/orca_dock_panel_plugin_any.py). Its Python capability creates a panel, registers callbacks and supplies its own HTML. On iPhone and iPad the page opens in a resizable sheet. Refresh reads the active plate again. Parts counts all volumes including modifiers, as in desktop `PluginHostModel`. Copies counts object instances. Hide, Done or a swipe dismisses the sheet and keeps the Python panel for its next invocation. Close ends that panel. Opening the sheet again creates a fresh WebKit document.

The panel exposes a read-only object snapshot. A nonpersistent WebKit page can request Refresh, Hide or Close. A content security policy blocks external resources, and the navigation delegate allows only the local HTML page. Object names are passed as data and escaped by the bundled page. Desktop floating windows, docking beside the 3D canvas and arbitrary plugin APIs remain open.

## G-code execution

The iOS host loads the packaged interpreter on first use by a background worker. Calls are serialized. The isolated interpreter uses only the application's read-only module directory, ignores Python environment variables and site packages, and writes no bytecode. The packaged compatibility module exposes plugin registration, a configuration string, execution results and the G-code post-processing step. Its context supplies the G-code file, output name, File host and empty object and print references. The embedded host check executes the original desktop sample. The app uses a streaming adapter for G-code Stamp that reads its text settings from the original plugin, limits the comment to one line and preserves the original bytes and line endings when inserting the comment after the first line.

The host invokes the plugin after classic post-processing scripts. It commits a successful temporary copy and recalculates Zmod's MD5 header over the final payload if Zmod ran. Failure or cancellation prevents output publication. The printed toolpaths used for Preview come from the slicing engine before the comment is inserted. Upload shares the same processed output. Desktop per-upload callbacks with independent host contexts remain open.

## Packaging and checks

Run these from the repository root after building the arm64 engine. The simulator uses `iphonesimulator` and the same architecture selected for its engine.

```sh
python3 scripts/prepare_ios_plugins.py iphoneos arm64 ios/OrcaSlicerApp/Resources
python3 ios/generate_xcodeproj.py --require-engine iphoneos --with-bundled-plugins
```

The staging tool verifies SHA-256 against the pinned [BeeWare Python 3.13 iOS support package](https://github.com/beeware/Python-Apple-support/releases/tag/3.13-b20). It copies one iOS framework slice, selected pure Python modules and their license. No native Python extension modules or desktop executables are included. The app audit checks the interpreter's identity, platform, architecture, dependencies and bundled source bytes. The standard source-only project can be generated without the plugin flag.

`bash scripts/test_ios_plugin_host.sh` runs a host embedding test with a local CPython development installation and exercises both desktop samples and the streaming adapter. The renderer test opens the actual WebKit page and checks Unicode, HTML escaping, part counts, refresh and close. The linked app UI test opens the plugin on imported geometry, hides and reopens it, then closes it. The simulator workflow separately links the iOS framework and checks the Swift entry point, the streaming adapter and a final Zmod checksum. Confirm a passing source-matched receipt and package audit before relying on an iOS build.

## Remaining compatibility

The Python process shares OrcaSlicer's permissions. Isolation of module discovery provides no sandbox for untrusted code. No plugin code can be supplied via a project file, command line from a preset or Cloud download. Downloaded packages, the user's 18 third-party plugins, Python native wheels, desktop wx panels, per-object and geometry hooks, other plugin SDK APIs, and dependency management remain unverified or unimplemented. Each can require additional host bindings, replacement UI, a compatible compiled dependency or another reviewed distribution path. The [Apple review guidelines](https://developer.apple.com/app-store/review/guidelines/#software-requirements) address downloaded executable functionality separately from the technical capability to run bundled Python.
