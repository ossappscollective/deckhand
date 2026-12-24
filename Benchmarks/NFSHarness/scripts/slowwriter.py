#!/usr/bin/env python3
"""A writer that is certainly in the middle of a file when a test kills the server: 256 KiB chunks, an fsync every 8 of them, a
pause between. Writes for `seconds` and prints one line at the end: how many bytes were written and fsynced, and the error
that stopped it (or `none`). Usage: slowwriter.py FILE SECONDS [direct]"""
import os, sys, time

path, seconds = sys.argv[1], float(sys.argv[2])
chunk = os.urandom(256 * 1024)
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
written = synced = 0
error = "none"
start = time.time()
try:
    while time.time() - start < seconds:
        os.write(fd, chunk)
        written += len(chunk)
        if (written // len(chunk)) % 8 == 0:
            os.fsync(fd)
            synced = written
            time.sleep(0.05)
    os.fsync(fd)
    synced = written
    os.close(fd)
except OSError as e:
    error = f"{e.errno} {os.strerror(e.errno)}"
print(f"written={written} synced={synced} error={error} elapsed={time.time() - start:.1f}s", flush=True)
