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

# Metal toolchain 32023 (Xcode 27) gave __metal_atomic_fetch_add_explicit a fifth
# memory-flags argument. Xcode 26 also defines __METAL_MEMORY_FLAGS_NONE__ but
# keeps the old 4-argument signature, so probe the toolchain version instead of
# the macro: only patch in the 5-argument call on metal >= 32023.
METAL_VERSION="$(xcrun -sdk macosx metal --version 2>/dev/null | grep -oE '[0-9]{5}' | head -1 || true)"
python3 - "$SRC/air_tessellation.metal" "${METAL_VERSION:-0}" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
version = int(sys.argv[2] or 0)
s = p.read_text()
old = "  return __metal_atomic_fetch_add_explicit(out_count, 1, int(memory_order_relaxed), __METAL_MEMORY_SCOPE_THREADGROUP__);\n"
patched = ("#ifdef __METAL_MEMORY_FLAGS_NONE__\n"
           + old.replace("__);", "__, __METAL_MEMORY_FLAGS_NONE__);")
           + "#else\n" + old + "#endif\n")
# Normalize any patch left by a previous run before deciding.
if patched in s:
    s = s.replace(patched, old, 1)
five = old.replace("__);", "__, __METAL_MEMORY_FLAGS_NONE__);")
if five in s:
    s = s.replace(five, old, 1)
if version >= 32023:
    if old not in s:
        raise SystemExit(f"expected atomic call not found in {p}")
    s = s.replace(old, five, 1)
p.write_text(s)
PY

for name in "${SHADERS[@]}"; do
  [[ -f "$SRC/$name.metal" ]] || { echo "ERROR: missing shader source $SRC/$name.metal (is the dxmt submodule checked out?)" >&2; exit 1; }
  echo "shader $name: compiling"
  mkdir -p "$OUT"
  xcrun -sdk macosx metal -o "$OUT/$name.air" -c "$SRC/$name.metal" \
    -std=metal3.1 --target=air64-apple-macos14.0
  xxd -n "$name" -i "$OUT/$name.air" "$OUT/$name.h"
done
