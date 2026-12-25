
#include <algorithm>
#include "Metal.hpp"
#include "dxmt_format.hpp"
#include "dxmt_presenter.hpp"
#include "util_likely.hpp"
#include "dxmt_mem_census.hpp"
/* dxmt-layer-format-safe: ported from BCD 0.1.1023 tools/patch-dxmt-layer-format.py, Copyright 2026 thebcd69 (BCD), GPL-3.0-only, see LICENSE-BCD.md; modified for Madeira 2026-12-21. */
#include "log/log.hpp"   /* madeira-bcd: layer-safe format */
#include "util_env.hpp"
#include <atomic>


namespace dxmt {

/* madeira-bcd: layer-safe format (tools/patch-dxmt-layer-format.py). Any
   other pixelFormat raises 'CAMetalLayerInvalid' and ends the app: a D3D9
   R5G6B5 back buffer (Warcraft III) did. The present samples the back buffer,
   so such a chain presents into a BGRA8Unorm layer. */
static WMTPixelFormat
madeira_layer_format(WMTPixelFormat format) {
  switch ((uint32_t)ORIGINAL_FORMAT(format)) {
  case WMTPixelFormatBGRA8Unorm:
  case WMTPixelFormatBGRA8Unorm_sRGB:
  case WMTPixelFormatRGBA16Float:
  case WMTPixelFormatRGB10A2Unorm:
  case WMTPixelFormatBGR10A2Unorm:
  case WMTPixelFormatBGRA10_XR:
  case WMTPixelFormatBGRA10_XR_sRGB:
  case WMTPixelFormatBGR10_XR:
  case WMTPixelFormatBGR10_XR_sRGB:
    return format;
  default:
    break;
  }
  static const bool layer_safe_on = env::getEnvVar("DXMT_LAYER_FORMAT_SAFE") == "1";   /* off unless 1 */
  if (!layer_safe_on)
    return format;
  static std::atomic<uint32_t> logged{0};
  if (logged.fetch_add(1, std::memory_order_relaxed) < 4)
    WARN("[layer-format] back buffer format ", (uint32_t)format,
         " is not a CAMetalLayer format; presenting into BGRA8Unorm");
  return WMTPixelFormatBGRA8Unorm;
}

Presenter::Presenter(WMT::Device device, WMT::MetalLayer layer, InternalCommandLibrary &lib, float scale_factor, uint8_t sample_count) :
    device_(device),
    layer_(layer),
    lib_(lib),
    sample_count_(sample_count) {
  layer_.getProps(layer_props_);
  layer_props_.device = device;
  layer_props_.opaque = true;
  layer_props_.display_sync_enabled = false;
  layer_props_.framebuffer_only = false; // how strangely setting it true results in worse performance
  layer_props_.contents_scale = layer_props_.contents_scale * scale_factor;

  WMTTextureInfo texture_info;
  texture_info.type = WMTTextureType2D;
  texture_info.pixel_format = WMTPixelFormatRGBA32Float;
  texture_info.usage = WMTTextureUsageShaderRead;
  texture_info.options = WMTResourceStorageModeShared;
  texture_info.width = DXMT_GAMMA_CP_COUNT;
  texture_info.height = 1;
  texture_info.depth = 1;
  texture_info.mipmap_level_count = 1;
  texture_info.sample_count = 1;
  texture_info.array_length = 1;
  gamma_lut_texture_ = device.newTexture(texture_info);
  mem_census_add(MEMOWN_PRESENTER, mem_census_texture_bytes(texture_info));  /* ml677 */
}

bool
Presenter::changeLayerProperties(
    WMTPixelFormat format, WMTColorSpace colorspace, double width, double height, uint8_t sample_count
) {
  bool should_invalidated = colorspace_ != colorspace;
  should_invalidated |= source_format_ != format;
  source_format_ = format;
  should_invalidated |= sample_count_ != sample_count;
  sample_count_ = sample_count;
  layer_props_.pixel_format = madeira_layer_format(Forget_sRGB(format));
  /* MADEIRA dxmt-layer-bgr10a2 (from Alloy by Flake, patches/dxmt-main/0012, GPL-3.0; credit FlakeIdea/alloy):
   * a R10G10B10A2 back buffer (most Unreal Engine games) gets an RGB10A2Unorm layer. On macOS that layer is
   * composited every frame; BGR10A2Unorm (same ten bits, other order) goes to the display directly. The present
   * pass draws the back buffer into the layer, so only the layer's channel order changes. Whether iOS composites
   * RGB10A2 layers too is UNPROVEN. Opt-in: env.MADEIRA_DXMT_LAYER_BGR10 = 1; unset or 0 = stock. */
  {
    static int on = -1;
    if (on < 0) {
      std::string v = env::getEnvVar("MADEIRA_DXMT_LAYER_BGR10");
      on = (!v.empty() && v != "0") ? 1 : 0;
      if (on)
        WARN("[dxmt-layer-bgr10a2] on: RGB10A2 layers become BGR10A2");
    }
    if (on && layer_props_.pixel_format == WMTPixelFormatRGB10A2Unorm)
      layer_props_.pixel_format = WMTPixelFormatBGR10A2Unorm;
  }
  layer_props_.drawable_height = height;
  layer_props_.drawable_width = width;
  colorspace_ = colorspace;
  if (should_invalidated)
    pso_valid.clear(); // PSO rebuild stays deferred to synchronizeLayerProperties
  // Apply the layer props NOW, even when the PSO rebuild is deferred.
  // Callers (d3d9 applyLayerExtent) read the layer back right after this
  // to learn the drawable extent they are really presenting into; when
  // setProps was deferred with the PSO, that readback returned the stale
  // seed extent (800x600), the caller adopted it as a host pin and wrote
  // it back over the requested 1024x768 -- pinning the drawable at the
  // seed size for the whole session (PAL4). setProps is synchronous
  // (dispatch_sync to main in winemetal), so a readback after this line
  // is the layer's real extent. synchronizeLayerProperties re-applies
  // the same props when it rebuilds the PSO, before any present encodes
  // with the new format, so applying early cannot race a present.
  layer_.setProps(layer_props_);
  return should_invalidated;
}

bool
Presenter::changeLayerColorSpace(WMTColorSpace colorspace) {
  bool should_invalidated = colorspace_ != colorspace;
  colorspace_ = colorspace;
  if (should_invalidated)
    pso_valid.clear();
  return should_invalidated;
}

void
Presenter::changeHDRMetadata(const WMTHDRMetadata *metadata) {
  if (metadata) {
    has_hdr_metadata_ = true;
    hdr_metadata_ = *metadata;
    pso_valid.clear();
  } else {
    if (has_hdr_metadata_) {
      has_hdr_metadata_ = false;
      pso_valid.clear();
    }
  }
}

void
Presenter::changeGammaRamp(const DXMTGammaRamp *gamma_ramp) {
  if (!gamma_ramp && gamma_version_ != 0) {
    gamma_version_ = 0;
    pso_valid.clear();
    return;
  }
  if (gamma_ramp && gamma_version_ != gamma_ramp->version) {
    gamma_version_ = gamma_ramp->version;
    for (uint32_t i = 0; i < DXMT_GAMMA_CP_COUNT; i++) {
      gamma_lut_rgba_[i * 4 + 0] = std::clamp(gamma_ramp->red[i], 0.f, 1.f);
      gamma_lut_rgba_[i * 4 + 1] = std::clamp(gamma_ramp->green[i], 0.f, 1.f);
      gamma_lut_rgba_[i * 4 + 2] = std::clamp(gamma_ramp->blue[i], 0.f, 1.f);
      gamma_lut_rgba_[i * 4 + 3] = 1.0f;
    }
    gamma_lut_texture_.replaceRegion(
          {0, 0, 0}, {DXMT_GAMMA_CP_COUNT, 1, 1}, 0, 0,
          gamma_lut_rgba_.data(),
          DXMT_GAMMA_CP_COUNT * sizeof(float) * 4,
          0);
    pso_valid.clear();
  }
}

void
Presenter::setDisplaySyncEnabled(bool enabled) {
  if (layer_props_.display_sync_enabled == enabled)
    return;

  layer_props_.display_sync_enabled = enabled;
  layer_.setProps(layer_props_);
}

Presenter::PresentState
Presenter::synchronizeLayerProperties() {
  uint64_t display_setting_version = 0;

  WMTQueryDisplaySettingForLayer(
      layer_.handle, &display_setting_version, &display_colorspace_, &display_hdr_metadata_, &display_edr_value_
  );

  if (display_setting_version != display_setting_version_) {
    display_setting_version_ = display_setting_version;
    pso_valid.clear();
  }

  auto final_colorspace = display_setting_version_ > 0 ? display_colorspace_ : colorspace_;
  auto is_hdr = WMT_COLORSPACE_IS_HDR(final_colorspace);
  auto hdr_metadata = display_setting_version_ > 0 ? &display_hdr_metadata_
                      : has_hdr_metadata_          ? &hdr_metadata_
                                                   : nullptr;
  if (unlikely(!pso_valid.test_and_set())) {
    frame_presented_.wait(frame_requested_);
    buildRenderPipelineState(final_colorspace == WMTColorSpaceHDR_PQ, is_hdr && hdr_metadata != nullptr, sample_count_ > 1, gamma_version_ != 0);
    layer_.setProps(layer_props_);
    layer_.setColorSpace(final_colorspace);
  }

  DXMTPresentMetadata metadata;

  metadata.edr_scale = 1.0;
  metadata.max_content_luminance = 10000;
  metadata.max_display_luminance = display_edr_value_.maximum_potential_edr_color_component_value * 100;

  if (is_hdr) {
    metadata.edr_scale = display_edr_value_.maximum_edr_color_component_value /
                display_edr_value_.maximum_potential_edr_color_component_value;

    if (hdr_metadata) {
      metadata.max_content_luminance = std::max<uint32_t>(
          {(uint32_t)metadata.max_display_luminance, hdr_metadata->max_content_light_level,
           hdr_metadata->max_mastering_luminance, hdr_metadata->max_frame_average_light_level}
      );
    }
  }

  if (final_colorspace == WMTColorSpaceHDR_scRGB)
    metadata.edr_scale *= 0.8;

  return {metadata, ++frame_requested_, this};
}

WMT::MetalDrawable
Presenter::encodeCommands(
    WMT::CommandBuffer cmdbuf, WMT::Fence fence, WMT::Texture backbuffer, DXMTPresentMetadata metadata
) {
  auto drawable = layer_.nextDrawable();
  /* iOS-Madeira RAW mode: the unix thunk returns nil inside the
   * frame-skip window (mailbox). Skip the blit — caller drops the
   * present on a nil drawable. */
  if (!drawable)
    return drawable;

  WMTRenderPassInfo info;
  WMT::InitializeRenderPassInfo(info);
  info.colors[0].load_action = WMTLoadActionDontCare;
  info.colors[0].store_action = WMTStoreActionStore;
  info.colors[0].texture = drawable.texture();
  auto encoder = cmdbuf.renderCommandEncoder(info);
  if (fence)
    encoder.waitForFence(fence, WMTRenderStageFragment);
  encoder.setFragmentTexture(backbuffer, 0);
  encoder.setFragmentTexture(gamma_lut_texture_, 1);

  double width = layer_props_.drawable_width;
  double height = layer_props_.drawable_height;

  encoder.setFragmentBytes(&metadata, sizeof(metadata), 0);
  if (backbuffer.width() == (uint64_t)width && backbuffer.height() == (uint64_t)height) {
    encoder.setRenderPipelineState(present_blit_);
  } else {
    encoder.setRenderPipelineState(present_scale_);
  }
  encoder.setViewport({0, 0, width, height, 0, 1});
  encoder.drawPrimitives(WMTPrimitiveTypeTriangle, 0, 3);

  encoder.endEncoding();

  return drawable;
}

constexpr uint32_t kPresentFCIndex_BackbufferSizeMatched = 0x100;
constexpr uint32_t kPresentFCIndex_HDRPQ = 0x101;
constexpr uint32_t kPresentFCIndex_WithHDRMetadata = 0x102;
constexpr uint32_t kPresentFCIndex_BackbufferIsSRGB = 0x103;
constexpr uint32_t kPresentFCIndex_BackbufferIsMS = 0x104;
constexpr uint32_t kPresentFCIndex_GammaEnabled = 0x105;

void
Presenter::buildRenderPipelineState(bool is_pq, bool with_hdr_metadata, bool is_ms, bool gamma_enable) {
  auto pool = WMT::MakeAutoreleasePool();

  auto library = lib_.getLibrary();

  uint32_t true_data = true, false_data = false;
  WMTFunctionConstant constants[6];
  constants[0].data.set(&true_data);
  constants[0].type = WMTDataTypeBool;
  constants[0].index = kPresentFCIndex_BackbufferSizeMatched;
  constants[1].data.set(is_pq ? &true_data : &false_data);
  constants[1].type = WMTDataTypeBool;
  constants[1].index = kPresentFCIndex_HDRPQ;
  constants[2].data.set(with_hdr_metadata ? &true_data : &false_data);
  constants[2].type = WMTDataTypeBool;
  constants[2].index = kPresentFCIndex_WithHDRMetadata;
  constants[3].data.set(Is_sRGBVariant(source_format_) ? &true_data : &false_data);
  constants[3].type = WMTDataTypeBool;
  constants[3].index = kPresentFCIndex_BackbufferIsSRGB;
  constants[4].data.set(is_ms ? &true_data : &false_data);
  constants[4].type = WMTDataTypeBool;
  constants[4].index = kPresentFCIndex_BackbufferIsMS;
  constants[5].data.set(gamma_enable ? &true_data : &false_data);
  constants[5].type  = WMTDataTypeBool;
  constants[5].index = kPresentFCIndex_GammaEnabled;

  WMT::Reference<WMT::Error> error;
  auto vs_present_quad = library.newFunction("vs_present_quad");
  auto fs_present_quad = library.newFunctionWithConstants("fs_present_quad", constants, std::size(constants), error);

  constants[0].data.set(&false_data);
  auto fs_present_quad_scaled =
      library.newFunctionWithConstants("fs_present_quad", constants, std::size(constants), error);
  {
    WMTRenderPipelineInfo present_pipeline;
    WMT::InitializeRenderPipelineInfo(present_pipeline);
    present_pipeline.colors[0].pixel_format = layer_props_.pixel_format;
    present_pipeline.vertex_function = vs_present_quad;
    present_pipeline.fragment_function = fs_present_quad;
    present_blit_ = device_.newRenderPipelineState(present_pipeline, error);
    present_pipeline.fragment_function = fs_present_quad_scaled;
    present_scale_ = device_.newRenderPipelineState(present_pipeline, error);
  }
}

} // namespace dxmt