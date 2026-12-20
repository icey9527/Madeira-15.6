#!/bin/bash
# Build the ARM64EC PE ntdll from the wine submodule and post-process it the way
# the app needs: strip, then pad with zeros to SizeOfImage + 0x50000 (the loader
# maps the file image; the padding is the slack the iOS mapping path relies on).
# Other PE modules: build/wine-pe/build-modules.sh (the same build tree; it
# strips them with --strip-debug and does not pad). Requires the llvm-mingw
# toolchain (docs/BUILDING.md).
# --enable-winegstreamer keeps winegstreamer's PE rules although GStreamer is
# absent (its unix side is build/ntdll-unix/winegstreamer_unixlib_ios.c); build
# it as `make dlls/winegstreamer/arm64ec-windows/winegstreamer.dll`, never as
# `make -C dlls/winegstreamer`, which would also try the GStreamer-based .so.
set -eu
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Apply the wine ntdll patches here, unconditionally: the wine CI job runs on
# its own runner and may skip build-all.sh's patch stage on a cache hit, so
# this script cannot rely on the patches already being in the checkout.
python3 "$R/tools/ci/patch-wine-ntdll.py"

# MADEIRA: this DLL comes from a source that tools/ci/build-all.sh PATCHES, so a
# missing patch is not a build error -- it just produces the stock ntdll, which
# then ships and silently reverts the fix it was meant to carry.  That happened:
# the arm64x_check_call floor guard was absent from the 4589017 nightly because
# this script never ran, and CI stayed green.  Assert the patched text is there
# BEFORE building, and touch the file so make cannot decide a cached object is
# already up to date.
patched="$R/wine/dlls/ntdll/signal_arm64ec.c"
if ! grep -q "madeira_ec_floor_log" "$patched"; then
    echo "build-ntdll.sh: signal_arm64ec.c does not carry the arm64x_check_call" >&2
    echo "floor guard -- tools/ci/build-all.sh's patch did not run. Refusing to" >&2
    echo "produce a stock ntdll that would silently ship in its place." >&2
    exit 1
fi
touch "$patched"
patched_sync="$R/wine/dlls/ntdll/sync.c"
if ! grep -q "futex-ios" "$patched_sync"; then
    echo "build-ntdll.sh: sync.c does not carry the futex-ios retry guard --" >&2
    echo "tools/ci/build-all.sh's patch did not run. Refusing to produce a" >&2
    echo "stock ntdll that would permanently cache private futex_queues." >&2
    exit 1
fi
touch "$patched_sync"
TC="$R/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
export PATH="$TC:$PATH"
B="$R/wine/build-arm64ec"
if [ ! -f "$B/config.status" ]; then
    # Native CC must be Apple clang: llvm-mingw's gcc is first on PATH but is
    # the Windows cross driver, which cannot run Wine's configure host tests.
    # CROSSCC names the ARM64EC driver used for the PE targets.
    mkdir -p "$B" && cd "$B" && CC=/usr/bin/clang CXX=/usr/bin/clang++ CROSSCC=arm64ec-w64-mingw32-gcc ../configure --enable-archs=arm64ec --without-x --disable-tests --without-freetype --without-gnutls --enable-winegstreamer
fi
cd "$B" && make dlls/ntdll/arm64ec-windows/ntdll.dll
SRC="$B/dlls/ntdll/arm64ec-windows/ntdll.dll"; OUT="$R/app/Madeira/arm64ec-windows/ntdll.dll"
cp "$SRC" "$OUT.tmp"
"$TC/arm64ec-w64-mingw32-strip" "$OUT.tmp"
python3 - "$OUT.tmp" <<'PY'
import struct, sys
p = sys.argv[1]; d = open(p, 'rb').read()
pe = struct.unpack_from('<I', d, 0x3c)[0]
soi = struct.unpack_from('<I', d, pe + 24 + 56)[0]     # OptionalHeader.SizeOfImage
# ml1004: PAD UP TO the target, do not blindly append.
#
# The old code asserted `len(d) == soi` and then appended 0x50000. Stripping
# removes sections and debug data, so the stripped file is SMALLER than
# SizeOfImage (measured: 0x120000 stripped vs 0x140000 SizeOfImage) and the
# assert failed on every single run -- this script has never completed, and the
# file was being padded by hand instead. Appending a fixed 0x50000 would also
# have produced the wrong total even if the assert had passed.
#
# The header comment states the intent: pad to SizeOfImage + 0x50000. Compute
# that target and fill up to it, which reproduces the known-good hand-built
# size exactly (0x140000 + 0x50000 = 0x190000 = 1,638,400 bytes).
target = soi + 0x50000
if len(d) > target:
    raise SystemExit("stripped ntdll is %d bytes, already larger than the "
                     "target SizeOfImage(%d) + 0x50000 = %d -- the padding "
                     "assumption no longer holds, do not guess"
                     % (len(d), soi, target))
pad = target - len(d)
with open(p, 'ab') as f:
    f.write(b'\0' * pad)
final = len(open(p, 'rb').read())
if final != target:
    raise SystemExit("padding produced %d bytes, expected %d" % (final, target))
print("ntdll.dll: stripped %d + pad %d = %d bytes (SizeOfImage %d + 0x50000)"
      % (len(d), pad, final, soi))
PY
mv "$OUT.tmp" "$OUT"; ls -l "$OUT"
