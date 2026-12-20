#!/usr/bin/env python3
"""Verify set_sync_iosb() in prepare-file-write.py writes Information before Status with WriteRelease.

On ARM64 weak memory ordering, set_sync_iosb() previously wrote Status before
Information with plain stores, allowing a thread polling GetOverlappedResult()
(ReadAcquire(&Status)) to observe completion before Information was visible.

Run: python -I tests/host/check-set-sync-iosb-order.py
"""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "build/ntdll-unix/prepare-file-write.py"
WINE = ROOT / "wine"

with tempfile.TemporaryDirectory() as td:
    out = Path(td) / "file.c"
    run = subprocess.run([sys.executable, "-I", str(SCRIPT), str(WINE), str(out)],
                         capture_output=True, text=True)
    assert run.returncode == 0, run.stderr
    gen = out.read_text(encoding="utf-8")

start = gen.index("static void set_sync_iosb(")
end = gen.index("\n}\n", start)
body = gen[start:end]

assert "io32->Status = status;" not in body, body
assert "io->Status = status;" not in body, body

info32 = body.index("io32->Information = info;")
rel32 = body.index("WriteRelease( &io32->Status, status );")
assert info32 < rel32, body

info64 = body.index("io->Information = info;")
rel64 = body.index("WriteRelease( &io->Status, status );")
assert info64 < rel64, body

diff = subprocess.run(
    ["git", "-C", str(WINE), "status", "--porcelain", "dlls/ntdll/unix/file.c"],
    capture_output=True, text=True,
)
assert diff.returncode == 0 and diff.stdout.strip() == "", diff.stdout

print("set_sync_iosb order: Information before WriteRelease(Status) for 32-bit and 64-bit, file.c clean")
