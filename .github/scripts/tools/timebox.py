#!/usr/bin/env python3
"""timebox.py SECONDS CMD… — run CMD in its own process group; on timeout
kill the whole group (TERM, then KILL) and exit 124. macOS has no `timeout`.
Otherwise exits with CMD's status. Output passes through unchanged."""

import os
import signal
import subprocess
import sys
import time


def signal_group(pgid, sig):
    """Signal process group PGID; False once nothing in it is left. macOS refuses the whole
    group with EPERM when one member cannot be signalled (e.g. a zombie), so then each
    member is signalled on its own."""
    try:
        os.killpg(pgid, sig)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        out = subprocess.run(["pgrep", "-g", str(pgid)], capture_output=True, text=True).stdout
        alive = False
        for pid in out.split():
            try:
                os.kill(int(pid), sig)
                alive = True
            except (ProcessLookupError, PermissionError, ValueError):
                pass
        return alive


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: timebox.py SECONDS CMD...")
    limit = float(sys.argv[1])
    proc = subprocess.Popen(sys.argv[2:], start_new_session=True)
    try:
        sys.exit(proc.wait(timeout=limit))
    except subprocess.TimeoutExpired:
        print(f"[timebox] {' '.join(sys.argv[2:])[:120]} timed out after {limit:.0f} s", file=sys.stderr)
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if not signal_group(proc.pid, sig):
                break
            time.sleep(5)
        try:
            proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        sys.exit(124)
    except KeyboardInterrupt:
        signal_group(proc.pid, signal.SIGTERM)
        raise


if __name__ == "__main__":
    main()
