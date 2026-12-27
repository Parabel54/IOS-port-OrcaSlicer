"""Run an isolated Mac fixture and close any inherited pipes held by its helpers."""

import os
import signal
import subprocess
import sys


def run(command, timeout=180):
    name = os.path.basename(command[0])
    print(f"Running host fixture {name}", flush=True)
    proc = subprocess.Popen(command, stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        code = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f"Host fixture {name} timed out after {timeout}s", file=sys.stderr)
        return 124
    finally:
        # A Swift precondition failure skips defer. A surviving mock server
        # can hold stderr open and block the CI tee after the test has exited.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
    if code:
        print(f"Host fixture {name} exited with status {code}", file=sys.stderr)
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Expected a test executable")
    sys.exit(run(sys.argv[1:]))
