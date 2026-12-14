#!/usr/bin/env bash
# Compile DXMT's .metal airconv shaders to .air and embed them as C headers.
# The DXMT meson flow does this via its metalir/hexdump generators; the iOS
# static-library flow consumes the headers directly, so this step reproduces
# that generation with the same compiler, flags, and xxd embedding.
set -euo pipefail
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
SRC="$ROOT/dxmt/src/airconv/shaders"
OUT="$ROOT/build/dxmt-ios/shader-headers"
SHADERS=(air_msad air_samplepos air_tessellation)

# Metal toolchain in newer Xcode added a fifth memory-flags argument to
# __metal_atomic_fetch_add_explicit, while Xcode 26 (metalfe-32023.883) defines
# __METAL_MEMORY_FLAGS_NONE__ yet still expects the 4-argument signature.
# Probe the actual compiler rather than guessing by macro or version number.
patch_tessellation_atomic() {
  python3 - "$SRC/air_tessellation.metal" "$1" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
mode = sys.argv[2]
s = p.read_text()
old = "  return __metal_atomic_fetch_add_explicit(out_count, 1, int(memory_order_relaxed), __METAL_MEMORY_SCOPE_THREADGROUP__);\n"
patched = ("#ifdef __METAL_MEMORY_FLAGS_NONE__\n"
           + old.replace("__);", "__, __METAL_MEMORY_FLAGS_NONE__);")
           + "#else\n" + old + "#endif\n")
five = old.replace("__);", "__, __METAL_MEMORY_FLAGS_NONE__);")
if patched in s:
    s = s.replace(patched, old, 1)
if five in s:
    s = s.replace(five, old, 1)
if old not in s:
    raise SystemExit(f"expected atomic call not found in {p}")
if mode == "5":
    s = s.replace(old, five, 1)
p.write_text(s)
PY
}

patch_tessellation_atomic 4
if ! xcrun -sdk macosx metal -o /dev/null -c "$SRC/air_tessellation.metal" \
    -std=metal3.1 --target=air64-apple-macos14.0 >/dev/null 2>&1; then
  patch_tessellation_atomic 5
fi

for name in "${SHADERS[@]}"; do
  [[ -f "$SRC/$name.metal" ]] || { echo "ERROR: missing shader source $SRC/$name.metal (is the dxmt submodule checked out?)" >&2; exit 1; }
  echo "shader $name: compiling"
  mkdir -p "$OUT"
  xcrun -sdk macosx metal -o "$OUT/$name.air" -c "$SRC/$name.metal" \
    -std=metal3.1 --target=air64-apple-macos14.0
  xxd -n "$name" -i "$OUT/$name.air" "$OUT/$name.h"
done
