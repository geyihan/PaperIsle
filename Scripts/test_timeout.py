"""Bound one test invocation, including SwiftPM and its child processes."""
import os
import signal
import subprocess
import sys
import time


TIMEOUT_KEY = "PAPERISLE_TEST_TIMEOUT_SECONDS"
DEFAULT_SECONDS = 1800
MAX_SECONDS = 7200
GRACE_SECONDS = 2
POLL_SECONDS = 0.1
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
INVALID, TIMEOUT, CLEANUP_FAILED, START_FAILED, SIGNAL_BASE = 2, 124, 125, 126, 128


def timeout_seconds(raw):
    if not (0 < len(raw) <= len(str(MAX_SECONDS)) and raw.isascii()
            and raw.isdecimal() and 0 < int(raw) <= MAX_SECONDS):
        raise ValueError(f"{TIMEOUT_KEY} must be an integer in 1..{MAX_SECONDS}")
    return int(raw)


def stop_group(child):
    # A driver may exit on TERM before its test worker. Target the group
    # until the deadline, and only then reap the session leader.
    try:
        os.killpg(child.pid, signal.SIGTERM)
        time.sleep(GRACE_SECONDS)
        os.killpg(child.pid, signal.SIGKILL)
    except PermissionError:
        # Darwin may report EPERM if only an unreaped leader remains.
        # Accept that case only after reaping and confirming the group is gone.
        if child.poll() is None:
            raise
        try:
            os.killpg(child.pid, 0)
        except ProcessLookupError:
            return
        raise
    except ProcessLookupError:
        pass
    child.wait(timeout=GRACE_SECONDS)


def main(argv, *, env=None, timed=True, on_live_group=None, deadline=None):
    if not argv or not argv[0]:
        print("Missing test command", file=sys.stderr)
        return INVALID
    try:
        settings = os.environ if env is None else env
        limit = timeout_seconds(settings.get(TIMEOUT_KEY, str(DEFAULT_SECONDS))) if timed else None
    except ValueError as error:
        print(error, file=sys.stderr)
        return INVALID

    cancelled = None

    def cancel(signum, _frame):
        nonlocal cancelled
        cancelled = cancelled or signum

    previous = {sig: signal.signal(sig, cancel) for sig in SIGNALS}
    child = None
    try:
        try:
            child = subprocess.Popen(argv, start_new_session=True, env=env)
        except OSError as error:
            print(f"Cannot start tests (errno {error.errno})", file=sys.stderr)
            return START_FAILED
        if timed and deadline is None:
            deadline = time.monotonic() + limit
        while not cancelled:
            remaining = deadline - time.monotonic() if timed else POLL_SECONDS
            if remaining <= 0:
                break
            try:
                code = child.wait(timeout=min(remaining, POLL_SECONDS))
            except subprocess.TimeoutExpired:
                continue
            if cancelled:
                break
            return code if code >= 0 else SIGNAL_BASE - code
        reason = f"cancelled by signal {cancelled}" if cancelled else f"timed out after {limit}s"
        print(f"Tests {reason}. Stopping test processes.", file=sys.stderr, flush=True)
        try:
            stop_group(child)
        except (OSError, subprocess.TimeoutExpired):
            if on_live_group:
                on_live_group()
            print("Could not confirm test process cleanup", file=sys.stderr)
            return CLEANUP_FAILED
        return SIGNAL_BASE + cancelled if cancelled else TIMEOUT
    finally:
        # A tool can exit successfully while a worker still owns temporary files.
        if on_live_group and child is not None:
            try:
                os.killpg(child.pid, 0)
            except ProcessLookupError:
                pass
            except OSError:
                on_live_group()
            else:
                on_live_group()
        for sig, handler in previous.items():
            signal.signal(sig, handler)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
