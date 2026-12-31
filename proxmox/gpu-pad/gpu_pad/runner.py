"""Run one allowed command under a lock, with a timeout. No hardware needed."""
import fcntl
import os
import subprocess


def run_command(argv, allowed_programs, lock_path, timeout, dry_run=False):
    """Returns ("dry", argv) | ("busy",) | ("refused", reason) | ("timeout",)
    | ("done", returncode, output_tail)."""
    if not argv or argv[0] not in allowed_programs or not os.path.isabs(argv[0]):
        return ("refused", "program not allowed")
    if dry_run:
        return ("dry", list(argv))
    lock = open(lock_path, "w")
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return ("busy",)
        try:
            result = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return ("timeout",)
        except OSError as error:
            return ("refused", str(error))
        text = ((result.stdout or "") + (result.stderr or "")).strip()
        return ("done", result.returncode, text[-300:])
    finally:
        lock.close()
