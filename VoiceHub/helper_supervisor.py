#!/usr/bin/env python3
"""Bound a speech helper and its process group; no third-party imports."""
import os
import resource
import select
import signal
import subprocess
import sys
import tempfile
import time


def run(command, timeout, file_limit, output_limit=1024 * 1024, cancel_on_stdin=False):
    os.umask(0o077)
    child = None
    stopped = False

    def stop(_signum, _frame):
        nonlocal stopped
        stopped = True

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, stop)

    def limits():
        resource.setrlimit(resource.RLIMIT_FSIZE, (file_limit, file_limit))
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

    def interrupted(wait):
        if cancel_on_stdin:
            # The parent holds the pipe open without writing to it. EOF is
            # sticky, so cancellation cannot be lost during process launch.
            return bool(select.select([0], [], [], wait)[0])
        if wait:
            time.sleep(wait)
        return False

    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        try:
            if stopped or interrupted(0):
                return 124
            child = subprocess.Popen(command, start_new_session=True, preexec_fn=limits,
                                     stdin=subprocess.DEVNULL if cancel_on_stdin else None,
                                     stdout=out, stderr=err)
            deadline = time.monotonic() + timeout
            status = 124
            while True:
                if stopped or time.monotonic() >= deadline:
                    break
                if max(os.fstat(out.fileno()).st_size, os.fstat(err.fileno()).st_size) > output_limit:
                    status = 125
                    break
                result = child.poll()
                if result is not None:
                    status = result if result >= 0 else 128 - result
                    break
                if interrupted(0.02):
                    break
        finally:
            if child is not None:
                # Also reap descendants left behind by a wrapper that exited.
                # macOS answers EPERM when only zombies remain in the group.
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(child.pid, sig)
                    except (ProcessLookupError, PermissionError):
                        break
                    if sig == signal.SIGTERM:
                        time.sleep(0.2)
                child.wait()
        if status == 0:
            for stream, destination in ((out, sys.stdout.buffer), (err, sys.stderr.buffer)):
                stream.seek(0)
                destination.write(stream.read(output_limit))
        return status


if __name__ == '__main__':
    args = sys.argv[1:]
    cancel_on_stdin = args[0] == '--cancel-on-stdin-eof'
    if cancel_on_stdin:
        args = args[1:]
    raise SystemExit(run(args[2:], float(args[0]), int(args[1]), cancel_on_stdin=cancel_on_stdin))
