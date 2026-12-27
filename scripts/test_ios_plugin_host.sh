#!/usr/bin/env bash
# Desktop exercise of the embedded C host, isolated Python search path and
# the original Stamp, Dock Panel, Inset, Fuzzy Slices and Twistify plugins. Requires CPython 3.12+.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 -B - "$work" <<'PY'
from pathlib import Path
import shutil
import sys
import sysconfig
from scripts.prepare_ios_plugins import stage_library

if sys.version_info < (3,12):
    raise SystemExit("The embedding test requires a CPython 3.12 or newer development installation")
library = Path(sys.argv[1]) / "OrcaPython"
stage_library(Path(sysconfig.get_path("stdlib")), library)
# The process under test is macOS or Linux. Copy its matching compiled
# stdlib modules into the isolated test library, never the iOS app bundle.
for module in ("math", "_random"):
    candidates = sorted(Path(sysconfig.get_config_var("DESTSHARED")).glob(module + ".*.so"))
    if candidates:
        shutil.copyfile(candidates[0], library / candidates[0].name)
PY
read -r -a includes <<< "$(python3-config --includes)"
read -r -a libs <<< "$(python3-config --embed --ldflags)"
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -Iios/OrcaSlicerApp "${includes[@]}" \
  ios/OrcaSlicerApp/PluginHost.c ios/tests/PluginHostFixture.c ios/tests/plugin_host_smoke.c "${libs[@]}" \
  "-Wl,-rpath,$(python3-config --prefix)/lib" -o "$work/test"
"$work/test" "$work/OrcaPython" "$work/check.gcode" "$work/stamped.gcode"
