/*
 * Private diagnostic interface for MTLD3D9Device (tests only, not visible to apps).
 * Lifetime: pointer is BORROWED; callers must NOT AddRef/Release.
 * Does not inherit IUnknown; lifetime governed by IDirect3DDevice9 refcount.
 */
#pragma once

#include "d3d9.h"

#include <cstdint>

namespace dxmt {

struct IDxmtDiag9 {
  virtual UINT STDMETHODCALLTYPE GetLosableResourceCount() = 0;
};

// {D2C7B12B-D9D9-4D9D-8AAA-BBCCDDEE0001}
//
// Private dxmt diag UUID. Random fourth-version GUID; no app or
// upstream tooling enumerates QI tables for this value.
inline constexpr GUID IID_IDxmtDiag9 = {0xD2C7B12B, 0xD9D9, 0x4D9D, {0x8A, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x00, 0x01}};


// Epoch22 black-frame variant rotation (PAL4: FFP PSO builds, presents run,
// backbuffer census all black at stage0 colorOp/alphaOp=MODULATE with alpha
// test GREATER). Present drives a frame-level rotation: each variant holds
// for a 30-present window, an rt-stat readback runs on the window's first and
// last present, and the first non-black CANDIDATE variant latches for the
// session as a workaround. Probe variants (magenta / red clear) are trivially
// non-black when geometry or the clear path works, so they never latch: they
// only localise which stage eats the frame. Rotation starts at present 60
// and a non-black baseline window latches baseline immediately, so a healthy
// title sees no visual change. MADEIRA_DIAG22=0 disables the whole rotation.
enum Diag22Variant : uint32_t {
  kDiagBaseline = 0,
  kDiagDiffuseOpaque,
  kDiagTextureOpaque,
  kDiagTexAlphaOne,
  kDiagMagenta,
  kDiagMagentaCullNone,
  kDiagMagentaDepthAlways,
  kDiagMagentaFlipWinding,
  kDiagMagentaAllOff,
  kDiagUvCenter,
  kDiagMip0TtOff,
  kDiagRedClear,
  kDiagFullscreenRed,
  kDiagCombo,
  kDiagCount,
};

struct Diag22Traits {
  const char *name;
  bool candidate;      // non-black result latches for the session
  uint8_t color_mode;  // 0 original combiner, 1 SELECTARG1 DIFFUSE,
                       // 2 SELECTARG1 TEXTURE, 3 SELECTARG1 CONSTANT (magenta)
  bool alpha_const1;   // stage0 alpha SELECTARG1 CONSTANT, constant alpha = 1
  bool alpha_test_off;
  bool blend_off;
  bool cull_none;
  bool flip_winding;   // front-face winding Clockwise -> CounterClockwise
  bool depth_always;
  bool uv_center;      // stage0 texcoord matrix collapses uv to (0.5, 0.5)
  bool mip0_tt_off;    // sampler pinned to mip 0 + texture transform disabled
  bool red_clear;      // Clear(D3DCLEAR_TARGET) colour forced red
  bool fullscreen_red; // red clear injected at Present, after the draws
};

inline const Diag22Traits &
diag22_traits(uint32_t variant) {
  static const Diag22Traits table[kDiagCount] = {
      // name, cand, color, a1, atOff, blendOff, cullNone, flip, depthAlways,
      // uvCenter, mip0TtOff, redClear, fullscreenRed
      {"baseline", true, 0, false, false, false, false, false, false, false, false, false, false},
      {"diffuse-opaque", true, 1, true, true, false, false, false, false, false, false, false, false},
      {"texture-opaque", true, 2, true, true, false, false, false, false, false, false, false, false},
      {"tex-alpha1", true, 0, true, true, false, false, false, false, false, false, false, false},
      {"magenta", false, 3, true, true, false, false, false, false, false, false, false, false},
      {"magenta-cull-none", false, 3, true, true, false, true, false, false, false, false, false, false},
      {"magenta-depth-always", false, 3, true, true, false, false, false, true, false, false, false, false},
      {"magenta-flip-winding", false, 3, true, true, false, false, true, false, false, false, false, false},
      {"magenta-all-off", false, 3, true, true, true, true, false, true, false, false, false, false},
      {"uv-center", false, 0, true, true, false, false, false, false, true, false, false, false},
      {"mip0-tt-off", true, 0, true, true, false, false, false, false, false, true, false, false},
      {"red-clear", false, 0, false, false, false, false, false, false, false, false, true, false},
      {"fullscreen-red", false, 0, false, false, false, false, false, false, false, false, false, true},
      {"combo", true, 0, true, true, true, true, false, true, false, true, false, false},
  };
  return table[variant < kDiagCount ? variant : 0];
}

} // namespace dxmt
