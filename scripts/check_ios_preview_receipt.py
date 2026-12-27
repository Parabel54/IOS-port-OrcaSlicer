#!/usr/bin/env python3
"""Accept actual production-renderer results only for the requested checkout."""
import hashlib
import json
import sys
from pathlib import Path

EXPECTED_FRAMES = {'outline-right.png', 'prepare-xray.png', 'outline-left.png', 'cursor-full.png', 'outline-clear.png', 'painted-filaments.png', 'cursor-half.png'}
EXPECTED_TESTS = {
    "bundled_plugin", "bundled_dock_panel", "bundled_fuzzy_slices", "camera", "painted_filaments_gpu",
    "realistic_view", "realistic_toolpaths", "toolpath_obj_selection",
    "collision_volume_overlay", "imex_toolhead_overlay",
    "progressive_ranges", "progressive_gpu", "layered_beads_gpu", "preview_geometry", "scene_benchmark",
}


def validate(result, source):
    if result.get("source") != source:
        raise ValueError("Renderer receipt belongs to a different source checkout")
    if result.get("completed") is not True:
        raise ValueError("Renderer receipt is incomplete")
    tests = result.get("tests")
    if not isinstance(tests, dict) or not EXPECTED_TESTS.issubset(tests):
        raise ValueError("Renderer receipt is missing required tests")
    failed = sorted(name for name, passed in tests.items() if passed is not True)
    if failed:
        diagnostics = result.get("diagnostics")
        if not isinstance(diagnostics, dict):
            diagnostics = {}
        details = [f"{name}: {diagnostics[name]}" if diagnostics.get(name) else name for name in failed]
        raise ValueError("Renderer tests failed: " + "; ".join(details))
    if result.get("passed") is not True:
        raise ValueError("Renderer tests failed")
    return tests


def validate_archive(path, source):
    result = json.loads(path.read_text())
    tests = validate(result, source)
    frame = path.with_name("layered-beads.png").read_bytes()
    if not frame.startswith(b"\x89PNG\r\n\x1a\n") or result.get("frameSHA256") != hashlib.sha256(frame).hexdigest():
        raise ValueError("Layered bead PNG is missing or does not match the simulator receipt")
    fixtures = result.get('fixtures')
    if not isinstance(fixtures, dict) or set(fixtures) != EXPECTED_FRAMES:
        raise ValueError("Missing simulator fixture images")
    for name in sorted(EXPECTED_FRAMES):
        image = path.with_name(name).read_bytes()
        if not image.startswith(b"\x89PNG\r\n\x1a\n") or fixtures[name] != hashlib.sha256(image).hexdigest():
            raise ValueError(f"Wrong image for {name}")
    for pair in [('cursor-half.png', 'cursor-full.png'), ('outline-clear.png', 'outline-left.png'),
                 ('outline-clear.png', 'outline-right.png'), ('outline-left.png', 'outline-right.png')]:
        if fixtures[pair[0]] == fixtures[pair[1]]:
            raise ValueError(f"Unchanged image for {pair}")
    return tests


def main():
    try:
        tests = validate_archive(Path(sys.argv[1]), sys.argv[2])
    except (OSError, ValueError, TypeError, AttributeError) as error:
        raise SystemExit(str(error)) from error
    for name in sorted(tests):
        print("PASS: " + name)


if __name__ == "__main__":
    main()
