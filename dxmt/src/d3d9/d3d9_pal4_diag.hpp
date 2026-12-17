#pragma once
/*
 * d3d9_pal4_diag.hpp -- PAL4 (仙剑四) large-block / missing-2D diagnostic.
 *
 * One package, six rotating variants, 180 Presents each (~3 s at 60 Hz),
 * so a single device test shows which axis (if any) fixes the picture
 * instead of burning one package per guess. The mode is stamped onto
 * each BatchedDraw at queue time and read by the swapchain Present for
 * the rt-copy gate; the frame counter advances only in Present, after
 * the copy, so draws and their Present always share one mode.
 *
 *   0 baseline          -- unmodified behaviour
 *   1 uv-identity       -- FFP texcoord passthrough (no texgen, stage
 *                          index = coord index, identity tex matrix,
 *                          no projected divide) + sane sampler (linear
 *                          min/mag/mip, LOD bias 0, MAXMIPLEVEL 0)
 *   2 tex-transform-off -- D3DTSS_TEXTURETRANSFORMFLAGS forced DISABLE
 *                          (texgen / coord index kept)
 *   3 viewport-full     -- viewport + scissor forced to the full RT0
 *                          extent (incl. the POSITIONT remap)
 *   4 positiont-first   -- POSITIONT element wins over a duplicate
 *                          POSITION, POSITIONT draws get full-RT
 *                          scissor and z forced to 0 in the remap
 *   5 rtcopy-full-only  -- Present copies the drawn RT0 into bb0 only
 *                          when it already matches the backbuffer size
 *
 * Log quotas (pal4-draw / rt-copy) reset every 180-Present window and
 * reserve their bulk for present>=540: a flat cap was exhausted during
 * loading, before the 3D scene that actually looks wrong ever drew.
 *
 * There is deliberately no auto-latch: nothing on the host can tell a
 * "large block" frame from a correct one without a readback heuristic
 * that could latch onto a loading screen. The rotation + [pal4-diag]
 * logs (mode per 180 presents, per-frame draw census, rate-limited
 * draw-state records) are the定位 mechanism; the user reports which
 * mode looked right and the next package keeps only that axis.
 */
#include <atomic>
#include <cstdint>

namespace dxmt {

inline constexpr uint32_t kPal4DiagModes = 6;
inline constexpr uint32_t kPal4DiagFramesPerMode = 180;

inline std::atomic<uint32_t> &
pal4_diag_frame_counter() {
  static std::atomic<uint32_t> counter{0};
  return counter;
}

inline uint32_t
pal4_diag_mode() {
  return (pal4_diag_frame_counter().load(std::memory_order_relaxed) / kPal4DiagFramesPerMode) % kPal4DiagModes;
}

/* Called once per swapchain Present, after the rt-copy. Returns the
 * mode the NEXT frame will draw with. */
inline uint32_t
pal4_diag_advance_frame() {
  uint32_t frame = pal4_diag_frame_counter().fetch_add(1, std::memory_order_relaxed) + 1;
  return (frame / kPal4DiagFramesPerMode) % kPal4DiagModes;
}

inline const char *
pal4_diag_mode_name(uint32_t mode) {
  switch (mode) {
  case 1:
    return "uv-identity";
  case 2:
    return "tex-transform-off";
  case 3:
    return "viewport-full";
  case 4:
    return "positiont-first";
  case 5:
    return "rtcopy-full-only";
  default:
    return "baseline";
  }
}

} // namespace dxmt
