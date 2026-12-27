#!/usr/bin/env bash
# Desktop host exercise of the C entry point, isolated Python search path,
# unmodified Orca plugin registration and post-processing. Requires CPython 3.12+.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 -B - "$work" <<'PY'
from pathlib import Path
import sys
import sysconfig
from scripts.prepare_ios_plugins import stage_library

if sys.version_info < (3,12):
    raise SystemExit("The embedding test requires a CPython 3.12 or newer development installation")
stage_library(Path(sysconfig.get_path("stdlib")), Path(sys.argv[1]) / "OrcaPython")
PY
read -r -a includes <<< "$(python3-config --includes)"
read -r -a libs <<< "$(python3-config --embed --ldflags)"
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -Iios/OrcaSlicerApp "${includes[@]}" \
  ios/OrcaSlicerApp/PluginHost.c ios/tests/plugin_host_smoke.c "${libs[@]}" \
  "-Wl,-rpath,$(python3-config --prefix)/lib" -o "$work/test"
"$work/test" "$work/OrcaPython" "$work/check.gcode" "$work/stamped.gcode"
