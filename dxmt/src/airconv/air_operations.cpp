#include "air_operations.hpp"
#include <cstdlib>

namespace dxmt::air {

ReaderIO<AIRBuilderContext, AIRBuilderContext> get_context() {
  return ReaderIO<AIRBuilderContext, AIRBuilderContext>(
    [](struct AIRBuilderContext ctx) { return ctx; }
  );
};

AIRBuilderResult get_int(uint32_t value) {
  return make_op([=](auto ctx) { return ctx.builder.getInt32(value); });
};

AIRBuilderResult get_float(float value) {
  return make_op([=](auto ctx) {
    return llvm::ConstantFP::get(ctx.llvm, llvm::APFloat{value});
  });
};

AIRBuilderResult call_unpack_impl(
  std::string op, pvalue src, llvm::Type *src_type, llvm::Type *dst_type
) {
  using namespace llvm;
  auto ctx = co_yield get_context();
  auto &context = ctx.llvm;
  auto &module = ctx.module;
  auto att = AttributeList::get(
    context, {{~0U, Attribute::get(context, Attribute::AttrKind::NoUnwind)},
              {~0U, Attribute::get(context, Attribute::AttrKind::WillReturn)},
              {~0U, Attribute::get(context, Attribute::AttrKind::MustProgress)},
              {~0U, Attribute::get(context, Attribute::AttrKind::NoFree)},
              {~0U, Attribute::get(context, Attribute::AttrKind::NoSync)},
              {~0U, Attribute::get(context, Attribute::AttrKind::ReadNone)}}
  );
  auto fn = (module.getOrInsertFunction(
    "air.unpack." + op, llvm::FunctionType::get(dst_type, {src_type}, false),
    att
  ));
  co_return ctx.builder.CreateCall(fn, {src});
};

/* madeira-bcd: byte-aligned vertex fetch (tools/patch-dxmt-vb-align.py) -- set
 * by pull_vertex_input around an SM 4.x vertex attribute pull; builder ops run
 * synchronously on the converting thread. */
thread_local int madeira_vfetch_align1 = 0;

AIRBuilderResult load_from_device_buffer(
  llvm::Type *value_type, pvalue base_addr, pvalue aligned_offest,
  uint32_t element_offset, uint32_t align
) {
  auto ctx = co_yield get_context();
  if (madeira_vfetch_align1)
    align = 1;
  co_return ctx.builder.CreateAlignedLoad(
    value_type,
    ctx.builder.CreateConstGEP1_32(
      value_type,
      ctx.builder.CreateBitCast(
        ctx.builder.CreateGEP(ctx.types._byte, base_addr, {aligned_offest}),
        value_type->getPointerTo((uint32_t)AddressSpace::device)
      ),
      element_offset
    ),
    llvm::MaybeAlign(align)
  );
};

AIRBuilderResult unpack_fvec4_from_addr(
  MTLAttributeFormat format, pvalue base_addr, pvalue aligned_offest
) {
  auto ctx = co_yield get_context();
  auto &types = ctx.types;
  auto &builder = ctx.builder;

  if (format == MTLAttributeFormat::UShort4Normalized) {
    pvalue _xy = co_yield call_unpack_impl(
        "unorm2x16.v2f32", co_yield load_from_device_buffer(types._int, base_addr, aligned_offest, 0, 2), types._int,
        types._float2
    );
    pvalue _zw = co_yield call_unpack_impl(
        "unorm2x16.v2f32", co_yield load_from_device_buffer(types._int, base_addr, aligned_offest, 1, 2), types._int,
        types._float2
    );
    co_return builder.CreateShuffleVector(_xy, _zw, {0, 1, 2, 3});
  }
  if (format == MTLAttributeFormat::Short4Normalized) {
    pvalue _xy = co_yield call_unpack_impl(
        "snorm2x16.v2f32", co_yield load_from_device_buffer(types._int, base_addr, aligned_offest, 0, 2), types._int,
        types._float2
    );
    pvalue _zw = co_yield call_unpack_impl(
        "snorm2x16.v2f32", co_yield load_from_device_buffer(types._int, base_addr, aligned_offest, 1, 2), types._int,
        types._float2
    );
    co_return builder.CreateShuffleVector(_xy, _zw, {0, 1, 2, 3});
  }

  std::string op;
  llvm::Type *src_type = nullptr;
  uint32_t align = 0;
  llvm::Type *dst_type = nullptr;
  switch (format) {
  case MTLAttributeFormat::UCharNormalized:
    op = "unorm1x8.f32";
    src_type = types._byte;
    align = 1;
    dst_type = types._float;
    break;
  case MTLAttributeFormat::UChar2Normalized:
    op = "unorm2x8.v2f32";
    src_type = types._short;
    align = 1;
    dst_type = types._float2;
    break;
  case MTLAttributeFormat::UChar4Normalized:
  case MTLAttributeFormat::UChar4Normalized_BGRA:
    op = "unorm4x8.v4f32";
    src_type = types._int;
    align = 1;
    dst_type = types._float4;
    break;
  case MTLAttributeFormat::CharNormalized:
    op = "snorm1x8.f32";
    src_type = types._byte;
    align = 1;
    dst_type = types._float;
    break;
  case MTLAttributeFormat::Char2Normalized:
    op = "snorm2x8.v2f32";
    src_type = types._short;
    align = 1;
    dst_type = types._float2;
    break;
  case MTLAttributeFormat::Char4Normalized:
    op = "snorm4x8.v4f32";
    src_type = types._int;
    align = 1;
    dst_type = types._float4;
    break;
  case MTLAttributeFormat::UShortNormalized:
    op = "unorm1x16.f32";
    src_type = types._short;
    align = 2;
    dst_type = types._float;
    break;
  case MTLAttributeFormat::UShort2Normalized:
    op = "unorm2x16.v2f32";
    src_type = types._int;
    align = 2;
    dst_type = types._float2;
    break;
  case MTLAttributeFormat::ShortNormalized:
    op = "snorm1x16.f32";
    src_type = types._short;
    align = 2;
    dst_type = types._float;
    break;
  case MTLAttributeFormat::Short2Normalized:
    op = "snorm2x16.v2f32";
    src_type = types._int;
    align = 2;
    dst_type = types._float2;
    break;
  case MTLAttributeFormat::UInt1010102Normalized:
    op = "unorm.rgb10a2.v4f32";
    src_type = types._int;
    align = 4;
    dst_type = types._float4;
    break;
  case MTLAttributeFormat::Int1010102Normalized: {
    pvalue raw = co_yield load_from_device_buffer(types._int, base_addr, aligned_offest, 0, 4);
    auto unpack_signed = [&](int shl_bits, int ashr_bits, float inv_max) -> llvm::Value * {
      llvm::Value *shifted = builder.CreateShl(raw, builder.getInt32(shl_bits));
      llvm::Value *sext = builder.CreateAShr(shifted, builder.getInt32(ashr_bits));
      llvm::Value *fval = builder.CreateSIToFP(sext, types._float);
      llvm::Value *scaled = builder.CreateFMul(fval, llvm::ConstantFP::get(types._float, inv_max));
      llvm::Value *neg_one = llvm::ConstantFP::get(types._float, -1.0f);
      llvm::Value *lt = builder.CreateFCmpOLT(scaled, neg_one);
      return builder.CreateSelect(lt, neg_one, scaled);
    };
    llvm::Value *fx = unpack_signed(22, 22, 1.0f / 511.0f);
    llvm::Value *fy = unpack_signed(12, 22, 1.0f / 511.0f);
    llvm::Value *fz = unpack_signed(2, 22, 1.0f / 511.0f);
    llvm::Value *fw = unpack_signed(0, 30, 1.0f);
    llvm::Value *res = llvm::UndefValue::get(types._float4);
    res = builder.CreateInsertElement(res, fx, uint64_t(0));
    res = builder.CreateInsertElement(res, fy, uint64_t(1));
    res = builder.CreateInsertElement(res, fz, uint64_t(2));
    res = builder.CreateInsertElement(res, fw, uint64_t(3));
    co_return res;
  }
  case MTLAttributeFormat::FloatRG11B10:
    op = "unorm.rg11b10f.v3f32";
    src_type = types._int;
    align = 4;
    dst_type = types._float3;
    break;
  case MTLAttributeFormat::FloatRGB9E5:
    op = "unorm.rgb9e5.v3f32";
    src_type = types._int;
    align = 4;
    dst_type = types._float3;
    break;
  default:
    break;
  }
  assert(src_type && dst_type);
  pvalue ret = co_yield call_unpack_impl(
    op,
    co_yield load_from_device_buffer(
      src_type, base_addr, aligned_offest, 0, align
    ),
    src_type, dst_type
  );
  if (format == MTLAttributeFormat::UChar4Normalized_BGRA) {
    ret = builder.CreateShuffleVector(ret, {2, 1, 0, 3});
  }
  if (dst_type == types._float) {
    ret = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._float4), ret, (int)0
    );
    ret = builder.CreateInsertElement(ret, co_yield get_float(0), (int)1);
    ret = builder.CreateInsertElement(ret, co_yield get_float(0), (int)2);
    ret = builder.CreateInsertElement(ret, co_yield get_float(1), (int)3);
  } else if (dst_type == types._float2) {
    ret = builder.CreateShuffleVector(ret, {0, 1, -1, -1});
    ret = builder.CreateInsertElement(ret, co_yield get_float(0), (int)2);
    ret = builder.CreateInsertElement(ret, co_yield get_float(1), (int)3);
  } else if (dst_type == types._float3) {
    ret = builder.CreateShuffleVector(ret, {0, 1, 2, -1});
    ret = builder.CreateInsertElement(ret, co_yield get_float(1), (int)3);
  }
  co_return ret;
};

/* d3d9-dec3n-fetch (Dec 21 2026): Direct3D 9's DEC3N (10-10-10-2 signed normalized,
 * expanding to (x/511, y/511, z/511, 1)) arrives here as Metal's Int1010102Normalized
 * (d3d9_device.cpp), and UDEC3 (10-10-10-2 unsigned, NOT normalized, (x, y, z, 1)) as the
 * dxmt-private DXSO_ATTR_FORMAT_UDEC3. Metal has no unpack builtin for either, so
 * unpack_fvec4_from_addr stopped on assert(0 && "unused") (TrackMania Nations Forever, 221
 * iPhone17,2: "Assertion failed: (0 && 'unused'), function unpack_fvec4_from_addr, file
 * air_operations.cpp, line 172.") and UDEC3 fell through to assert(value). Both are now
 * shifted out of the raw 32-bit word in the shader. DXMT_D3D9_DEC3N_FETCH=1: this path (off by default; on in TrackMania Nations Forever's own config). */
static bool dec3n_fetch_on() {
  static int on = -1;
  if (on < 0) {
    const char *e = getenv("DXMT_D3D9_DEC3N_FETCH");
    on = (e && e[0] == '1');
  }
  return on;
}

AIRBuilderResult unpack_1010102_xyz1(pvalue base_addr, pvalue byte_offset, bool is_signed) {
  auto ctx = co_yield get_context();
  auto &types = ctx.types;
  auto &builder = ctx.builder;

  pvalue word = co_yield load_from_device_buffer(types._int, base_addr, byte_offset, 0, 4);
  pvalue out = llvm::PoisonValue::get(types._float4);
  for (int lane = 0; lane < 3; lane++) {
    pvalue v;
    if (is_signed) {
      /* bring the lane's 10 bits to the top, then arithmetic-shift back: sign-extended */
      v = builder.CreateShl(word, builder.getInt32(22 - 10 * lane));
      v = builder.CreateAShr(v, builder.getInt32(22));
      v = builder.CreateSIToFP(v, types._float);
      v = builder.CreateFMul(v, co_yield get_float(1.0f / 511.0f));
      /* -512 maps to -1 too (D3D clamps the extra negative value) */
      pvalue m1 = co_yield get_float(-1.0f);
      v = builder.CreateSelect(builder.CreateFCmpOLT(v, m1), m1, v);
    } else {
      v = builder.CreateLShr(word, builder.getInt32(10 * lane));
      v = builder.CreateAnd(v, builder.getInt32(0x3ff));
      v = builder.CreateUIToFP(v, types._float);
    }
    out = builder.CreateInsertElement(out, v, (int)lane);
  }
  out = builder.CreateInsertElement(out, co_yield get_float(1.0f), (int)3);
  co_return out;
}

AIRBuilderResult pull_vec4_from_addr_checked(
  MTLAttributeFormat format, pvalue base_addr, pvalue byte_offset
) {
  auto ctx = co_yield get_context();
  auto &types = ctx.types;
  auto &builder = ctx.builder;

  pvalue value = nullptr;

  if (dec3n_fetch_on()) {
    if (format == MTLAttributeFormat::Int1010102Normalized)
      co_return co_yield unpack_1010102_xyz1(base_addr, byte_offset, true);
    if ((uint32_t)format == 0x1000u /* DXSO_ATTR_FORMAT_UDEC3, airconv_public.h */)
      co_return co_yield unpack_1010102_xyz1(base_addr, byte_offset, false);
  }

  switch (format) {
  case MTLAttributeFormat::Char:
    value = co_yield load_from_device_buffer(
      types._byte, base_addr, byte_offset, 0, 1
    );
    value = builder.CreateSExt(value, types._int);
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._int4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::Char2:
    value = co_yield load_from_device_buffer(
      types._char2, base_addr, byte_offset, 0, 1
    );
    value = builder.CreateSExt(value, types._int2);
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::Char4:
    value = co_yield load_from_device_buffer(
      types._char4, base_addr, byte_offset, 0, 1
    );
    value = builder.CreateSExt(value, types._int4);
    break;
  case MTLAttributeFormat::UChar:
    value = co_yield load_from_device_buffer(
      types._byte, base_addr, byte_offset, 0, 1
    );
    value = builder.CreateZExt(value, types._int);
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._int4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UChar2:
    value = co_yield load_from_device_buffer(
      types._char2, base_addr, byte_offset, 0, 1
    );
    value = builder.CreateZExt(value, types._int2);
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UChar4:
    value = co_yield load_from_device_buffer(
      types._char4, base_addr, byte_offset, 0, 1
    );
    value = builder.CreateZExt(value, types._int4);
    break;
  case MTLAttributeFormat::Short:
    value = co_yield load_from_device_buffer(
      types._short, base_addr, byte_offset, 0, 2
    );
    value = builder.CreateSExt(value, types._int);
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._int4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::Short2:
    value = co_yield load_from_device_buffer(
      types._short2, base_addr, byte_offset, 0, 2
    );
    value = builder.CreateSExt(value, types._int2);
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::Short4:
    value = co_yield load_from_device_buffer(
      types._short4, base_addr, byte_offset, 0, 2
    );
    value = builder.CreateSExt(value, types._int4);
    break;
  case MTLAttributeFormat::UShort:
    value = co_yield load_from_device_buffer(
      types._short, base_addr, byte_offset, 0, 2
    );
    value = builder.CreateZExt(value, types._int);
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._int4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UShort2:
    value = co_yield load_from_device_buffer(
      types._short2, base_addr, byte_offset, 0, 2
    );
    value = builder.CreateZExt(value, types._int2);
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UShort4:
    value = co_yield load_from_device_buffer(
      types._short4, base_addr, byte_offset, 0, 2
    );
    value = builder.CreateZExt(value, types._int4);
    break;
  case MTLAttributeFormat::Half:
    value = co_yield load_from_device_buffer(
      types._half, base_addr, byte_offset, 0, 2
    );
    value = ctx.air.CreateConvertToFloat(value);
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._float4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_float(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_float(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_float(1), (int)3);
    break;
  case MTLAttributeFormat::Half2:
    value = co_yield load_from_device_buffer(
      types._half2, base_addr, byte_offset, 0, 2
    );
    value = ctx.air.CreateConvertToFloat(value);
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_float(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_float(1), (int)3);
    break;
  case MTLAttributeFormat::Half4:
    value = co_yield load_from_device_buffer(
      types._half4, base_addr, byte_offset, 0, 2
    );
    value = ctx.air.CreateConvertToFloat(value);
    break;
  case MTLAttributeFormat::Float:
    value = co_yield load_from_device_buffer(
      types._float, base_addr, byte_offset, 0, 4
    );
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._float4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_float(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_float(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_float(1), (int)3);
    break;
  case MTLAttributeFormat::Float2:
    value = co_yield load_from_device_buffer(
      types._float2, base_addr, byte_offset, 0, 4
    );
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_float(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_float(1), (int)3);
    break;
  case MTLAttributeFormat::Float3:
    value = co_yield load_from_device_buffer(
      types._float3, base_addr, byte_offset, 0, 4
    );
    value = builder.CreateShuffleVector(value, {0, 1, 2, -1});
    value = builder.CreateInsertElement(value, co_yield get_float(1), (int)3);
    break;
  case MTLAttributeFormat::Float4:
    value = co_yield load_from_device_buffer(
      types._float4, base_addr, byte_offset, 0, 4
    );
    break;
  case MTLAttributeFormat::UInt:
  case MTLAttributeFormat::Int:
    value = co_yield load_from_device_buffer(
      types._int, base_addr, byte_offset, 0, 4
    );
    value = builder.CreateInsertElement(
      llvm::PoisonValue::get(types._int4), value, (int)0
    );
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)1);
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UInt2:
  case MTLAttributeFormat::Int2:
    value = co_yield load_from_device_buffer(
      types._int2, base_addr, byte_offset, 0, 4
    );
    value = builder.CreateShuffleVector(value, {0, 1, -1, -1});
    value = builder.CreateInsertElement(value, co_yield get_int(0), (int)2);
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UInt3:
  case MTLAttributeFormat::Int3:
    value = co_yield load_from_device_buffer(
      types._int3, base_addr, byte_offset, 0, 4
    );
    value = builder.CreateShuffleVector(value, {0, 1, 2, -1});
    value = builder.CreateInsertElement(value, co_yield get_int(1), (int)3);
    break;
  case MTLAttributeFormat::UInt4:
  case MTLAttributeFormat::Int4:
    value = co_yield load_from_device_buffer(
      types._int4, base_addr, byte_offset, 0, 4
    );
    break;
  case MTLAttributeFormat::UCharNormalized:
  case MTLAttributeFormat::UChar2Normalized:
  case MTLAttributeFormat::UChar4Normalized:
  case MTLAttributeFormat::UChar4Normalized_BGRA:
  case MTLAttributeFormat::CharNormalized:
  case MTLAttributeFormat::Char2Normalized:
  case MTLAttributeFormat::Char4Normalized:
  case MTLAttributeFormat::UShortNormalized:
  case MTLAttributeFormat::UShort2Normalized:
  case MTLAttributeFormat::UShort4Normalized:
  case MTLAttributeFormat::ShortNormalized:
  case MTLAttributeFormat::Short2Normalized:
  case MTLAttributeFormat::Short4Normalized:
  case MTLAttributeFormat::FloatRG11B10:
  case MTLAttributeFormat::FloatRGB9E5:
  case MTLAttributeFormat::Int1010102Normalized:
  case MTLAttributeFormat::UInt1010102Normalized:
    value = co_yield unpack_fvec4_from_addr(format, base_addr, byte_offset);
    break;
  case MTLAttributeFormat::Invalid:
    break;
  }
  assert(value);

  co_return value;
};

AIRBuilderResult pull_vec4_from_addr(
  MTLAttributeFormat format, pvalue base_addr, pvalue byte_offset
) {
  return make_op([=](struct AIRBuilderContext ctx) -> llvm::Expected<pvalue> {
    using namespace llvm;
    auto &context = ctx.llvm;
    auto &builder = ctx.builder;

    auto current = builder.GetInsertBlock();

    auto is_null_binding = builder.CreateICmpEQ(
      builder.CreatePtrToInt(base_addr, ctx.types._long), builder.getInt64(0)
    );

    auto pull_vertex =
      llvm::BasicBlock::Create(context, "", current->getParent());
    auto continuation =
      llvm::BasicBlock::Create(context, "", current->getParent());

    builder.CreateCondBr(is_null_binding, continuation, pull_vertex);
    builder.SetInsertPoint(pull_vertex);

    auto ret =
      pull_vec4_from_addr_checked(format, base_addr, byte_offset).build(ctx);
    if (auto err = ret.takeError()) {
      return err;
    }
    auto value = ret.get();

    builder.CreateBr(continuation);
    builder.SetInsertPoint(continuation);

    auto phi = builder.CreatePHI(value->getType(), 2);
    phi->addIncoming(ConstantAggregateZero::get(value->getType()), current);
    phi->addIncoming(value, pull_vertex);

    return phi;
  });
};

}; // namespace dxmt::air