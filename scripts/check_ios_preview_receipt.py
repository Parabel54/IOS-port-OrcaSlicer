#!/usr/bin/env python3
"""Accept actual production-renderer results only for the requested checkout."""
import hashlib
import json
import sys
from pathlib import Path

EXPECTED_TESTS = {"bundled_plugin", "camera", "painted_filaments_gpu", "progressive_ranges", "progressive_gpu", "layered_beads_gpu", "preview_geometry"}


def validate(result, source):
    if result.get("source") != source:
        raise ValueError("Renderer receipt belongs to a different source checkout")
    if result.get("completed") is not True:
        raise ValueError("Renderer receipt is incomplete")
    tests = result.get("tests")
    if not isinstance(tests, dict) or not EXPECTED_TESTS.issubset(tests):
        raise ValueError("Renderer receipt is missing required tests")
    if result.get("passed") is not True or any(value is not True for value in tests.values()):
        raise ValueError("Renderer tests failed")
    return tests


def validate_archive(path, source):
    result = json.loads(path.read_text())
    tests = validate(result, source)
    frame = path.with_name("layered-beads.png").read_bytes()
    if not frame.startswith(b"\x89PNG\r\n\x1a\n") or result.get("frameSHA256") != hashlib.sha256(frame).hexdigest():
        raise ValueError("Layered bead PNG is missing or does not match the simulator receipt")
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
