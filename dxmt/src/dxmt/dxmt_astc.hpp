#pragma once
/* ============================================================================
 * MADEIRA (dxmt-bc-astc): BC1/BC2/BC3/BC7 blocks re-encoded as ASTC 4x4.
 *
 * WHY: Apple7/Apple8 iPhone GPUs (A14, A15, A16) cannot sample BC textures, so
 * DXMT stores them as RGBA8: 4 bytes a texel instead of 0.5 (BC1) or 1
 * (BC2/BC3/BC7). ASTC 4x4 costs 1 byte a texel, uses the same 4x4 block grid as
 * BC, and every Apple GPU this app runs on samples it.
 *
 * Written from the Khronos Data Format Specification (ASTC chapter); no code of
 * an existing encoder is used. Only what the 4x4 case needs is implemented: one
 * 4x4 weight grid, endpoint modes 8 (RGB direct) and 12 (RGBA direct), one or
 * two partitions, optionally a second weight plane, and constant blocks.
 *
 *  - A 4-colour BC1 block and the colour of an opaque BC3 block map directly: the
 *    endpoints are stored at 8 bits, the 1/3 and 2/3 weights become 21/64 and
 *    43/64 (off by at most 0.5 % of the block's own colour range).
 *  - Everything else is fitted to the decoded texels: a line through the colours,
 *    then, when that is not close enough, a second plane for alpha (or for the
 *    channel that leaves the line) and two partitions; the smallest error wins.
 *
 * Header only and free of DXMT types, so the host test can build it alone
 * (tests/host/check-dxmt-astc.py decodes the blocks with Arm's astcenc).
 * ==========================================================================*/
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>

namespace dxmt::astc {

/* ---- 128-bit block writer ----------------------------------------------- */
struct Bits {
  uint64_t lo = 0, hi = 0;
  void put(unsigned pos, unsigned n, uint32_t value) {
    if (!n) return;
    uint64_t v = value & ((n >= 32) ? 0xffffffffull : ((1ull << n) - 1));
    if (pos < 64) {
      lo |= v << pos;
      if (pos + n > 64) hi |= v >> (64 - pos);
    } else {
      hi |= v << (pos - 64);
    }
  }
  void store(uint8_t out[16]) const {
    for (int i = 0; i < 8; i++) {
      out[i] = (uint8_t)(lo >> (8 * i));
      out[8 + i] = (uint8_t)(hi >> (8 * i));
    }
  }
};

static inline uint64_t reverse64(uint64_t v) {
  v = ((v >> 1) & 0x5555555555555555ull) | ((v & 0x5555555555555555ull) << 1);
  v = ((v >> 2) & 0x3333333333333333ull) | ((v & 0x3333333333333333ull) << 2);
  v = ((v >> 4) & 0x0f0f0f0f0f0f0f0full) | ((v & 0x0f0f0f0f0f0f0f0full) << 4);
  v = ((v >> 8) & 0x00ff00ff00ff00ffull) | ((v & 0x00ff00ff00ff00ffull) << 8);
  v = ((v >> 16) & 0x0000ffff0000ffffull) | ((v & 0x0000ffff0000ffffull) << 16);
  return (v >> 32) | (v << 32);
}

/* ---- quantisation ranges ------------------------------------------------ */
struct Range {
  uint8_t bits, trits, quints;
};

/* A quantiser: value <-> stored code, plus the nearest code for every input. */
struct Quant {
  Range r;
  int levels;
  uint8_t value[256];     /* code -> unquantised value */
  uint8_t nearest[256];   /* 0..255 (colour) or 0..64 (weight) -> code */
};

static inline int range_levels(Range r) {
  return (r.trits ? 3 : r.quints ? 5 : 1) << r.bits;
}

/* Colour endpoint unquantisation, specification table "color unquantization". */
static inline int color_value(Range r, int code) {
  if (!r.trits && !r.quints) {
    int v = 0;
    for (int shift = 8 - r.bits; shift > -8; shift -= r.bits)
      v |= shift >= 0 ? code << shift : code >> -shift;
    return v & 255;
  }
  const int m = code & ((1 << r.bits) - 1), d = code >> r.bits;
  const int A = (m & 1) ? 0x1ff : 0;
  const int b = (m >> 1) & 1, c = (m >> 2) & 1, dd = (m >> 3) & 1, e = (m >> 4) & 1, f = (m >> 5) & 1;
  int B = 0, C = 0;
  if (r.trits) {
    switch (r.bits) {
    case 1: C = 204; break;
    case 2: C = 93; B = (b << 8) | (b << 4) | (b << 2) | (b << 1); break;
    case 3: C = 44; B = (c << 8) | (b << 7) | (c << 3) | (b << 2) | (c << 1) | b; break;
    case 4: C = 22; B = (dd << 8) | (c << 7) | (b << 6) | (dd << 2) | (c << 1) | b; break;
    case 5: C = 11; B = (e << 8) | (dd << 7) | (c << 6) | (b << 5) | (e << 1) | dd; break;
    case 6: C = 5; B = (f << 8) | (e << 7) | (dd << 6) | (c << 5) | (b << 4) | f; break;
    }
  } else {
    switch (r.bits) {
    case 1: C = 113; break;
    case 2: C = 54; B = (b << 8) | (b << 3) | (b << 2); break;
    case 3: C = 26; B = (c << 8) | (b << 7) | (c << 2) | (b << 1) | c; break;
    case 4: C = 13; B = (dd << 8) | (c << 7) | (b << 6) | (dd << 1) | c; break;
    case 5: C = 6; B = (e << 8) | (dd << 7) | (c << 6) | (b << 5) | e; break;
    }
  }
  int T = d * C + B;
  T ^= A;
  return (A & 0x80) | (T >> 2);
}

/* Weight unquantisation to 0..64. */
static inline int weight_value(Range r, int code) {
  int v;
  if (!r.trits && !r.quints) {
    v = 0;
    for (int shift = 6 - r.bits; shift > -6; shift -= r.bits)
      v |= shift >= 0 ? code << shift : code >> -shift;
    v &= 63;
  } else if (!r.bits) {
    static const uint8_t t3[3] = {0, 32, 63}, t5[5] = {0, 16, 32, 47, 63};
    v = r.trits ? t3[code] : t5[code];
  } else {
    const int m = code & ((1 << r.bits) - 1), d = code >> r.bits;
    const int A = (m & 1) ? 0x7f : 0, b = (m >> 1) & 1, c = (m >> 2) & 1;
    int B = 0, C = 0;
    if (r.trits) {
      switch (r.bits) {
      case 1: C = 50; break;
      case 2: C = 23; B = (b << 6) | (b << 2) | b; break;
      case 3: C = 11; B = (c << 6) | (b << 5) | (c << 1) | b; break;
      }
    } else {
      switch (r.bits) {
      case 1: C = 28; break;
      case 2: C = 13; B = (b << 6) | (b << 1); break;
      }
    }
    int T = d * C + B;
    T ^= A;
    v = (A & 0x20) | (T >> 2);
  }
  return v > 32 ? v + 1 : v;
}

struct Tables {
  /* Trit/quint packing: code[t4..t0 in base 3 / q2..q0 in base 5] -> T / Q. */
  uint8_t trit[243], quint[125];
  /* Two-partition masks (bit t set = texel t belongs to partition 1). */
  uint16_t part_mask[1024];
  uint16_t part_seed[1024];
  int parts;

  static void decode_trits(int T, int t[5]) {
    auto bit = [&](int n) { return (T >> n) & 1; };
    int C;
    if (((T >> 2) & 7) == 7) {
      C = (((T >> 5) & 7) << 2) | (T & 3);
      t[4] = t[3] = 2;
    } else {
      C = T & 31;
      if (((T >> 5) & 3) == 3) {
        t[4] = 2;
        t[3] = bit(7);
      } else {
        t[4] = bit(7);
        t[3] = (T >> 5) & 3;
      }
    }
    if ((C & 3) == 3) {
      t[2] = 2;
      t[1] = (C >> 4) & 1;
      t[0] = (((C >> 3) & 1) << 1) | (((C >> 2) & 1) & ~((C >> 3) & 1));
    } else if (((C >> 2) & 3) == 3) {
      t[2] = 2;
      t[1] = 2;
      t[0] = C & 3;
    } else {
      t[2] = (C >> 4) & 1;
      t[1] = (C >> 2) & 3;
      t[0] = (((C >> 1) & 1) << 1) | ((C & 1) & ~((C >> 1) & 1));
    }
  }

  static void decode_quints(int Q, int q[3]) {
    auto bit = [&](int n) { return (Q >> n) & 1; };
    if (((Q >> 1) & 3) == 3 && ((Q >> 5) & 3) == 0) {
      q[2] = (bit(0) << 2) | ((bit(4) & ~bit(0) & 1) << 1) | (bit(3) & ~bit(0) & 1);
      q[1] = q[0] = 4;
      return;
    }
    int C;
    if (((Q >> 1) & 3) == 3) {
      q[2] = 4;
      C = (((Q >> 3) & 3) << 3) | ((~(Q >> 5) & 3) << 1) | bit(0);
    } else {
      q[2] = (Q >> 5) & 3;
      C = Q & 31;
    }
    if ((C & 7) == 5) {
      q[1] = 4;
      q[0] = (C >> 3) & 3;
    } else {
      q[1] = (C >> 3) & 3;
      q[0] = C & 7;
    }
  }

  static int partition_of(int seed, int x, int y) {
    /* A 4x4 block has fewer than 31 texels: coordinates are doubled. */
    x <<= 1;
    y <<= 1;
    seed += 1024; /* (partitions - 1) * 1024 */
    uint32_t p = (uint32_t)seed;
    p ^= p >> 15; p -= p << 17; p += p << 7; p += p << 4;
    p ^= p >> 5; p += p << 16; p ^= p >> 7; p ^= p >> 3;
    p ^= p << 6; p ^= p >> 17;
    uint8_t s[8];
    for (int i = 0; i < 8; i++) {
      s[i] = (p >> (4 * i)) & 15;
      s[i] = (uint8_t)(s[i] * s[i]);
    }
    int sh1, sh2;
    if (seed & 1) {
      sh1 = (seed & 2) ? 4 : 5;
      sh2 = 5; /* two partitions */
    } else {
      sh1 = 5;
      sh2 = (seed & 2) ? 4 : 5;
    }
    for (int i = 0; i < 8; i++)
      s[i] = (uint8_t)(s[i] >> ((i & 1) ? sh2 : sh1));
    int a = (s[0] * x + s[1] * y + (int)(p >> 14)) & 63;
    int b = (s[2] * x + s[3] * y + (int)(p >> 10)) & 63;
    return a >= b ? 0 : 1;
  }

  Tables() {
    for (int T = 255; T >= 0; T--) {
      int t[5];
      decode_trits(T, t);
      trit[t[0] + 3 * (t[1] + 3 * (t[2] + 3 * (t[3] + 3 * t[4])))] = (uint8_t)T;
    }
    for (int Q = 127; Q >= 0; Q--) {
      int q[3];
      decode_quints(Q, q);
      if (q[0] < 5 && q[1] < 5 && q[2] < 5)
        quint[q[0] + 5 * (q[1] + 5 * q[2])] = (uint8_t)Q;
    }
    parts = 0;
    for (int seed = 0; seed < 1024; seed++) {
      uint16_t m = 0;
      for (int i = 0; i < 16; i++)
        m |= (uint16_t)(partition_of(seed, i & 3, i >> 2) << i);
      if (!m || m == 0xffff)
        continue;
      bool seen = false;
      for (int i = 0; i < parts && !seen; i++)
        seen = part_mask[i] == m || part_mask[i] == (uint16_t)~m;
      if (seen)
        continue;
      part_mask[parts] = m;
      part_seed[parts++] = (uint16_t)seed;
    }
  }
};

static inline const Tables &tables() {
  static const Tables t;
  return t;
}

/* Bounded integer sequence encoding; `pos` counts from the block's low end. */
static inline unsigned ise_put(Bits &b, unsigned pos, Range r, const uint8_t *codes, int n) {
  const Tables &tb = tables();
  const unsigned start = pos;
  if (!r.trits && !r.quints) {
    for (int i = 0; i < n; i++, pos += r.bits)
      b.put(pos, r.bits, codes[i]);
    return pos - start;
  }
  const int m = (1 << r.bits) - 1;
  if (r.trits) {
    static const uint8_t n_t[5] = {2, 2, 1, 2, 1}, s_t[5] = {0, 2, 4, 5, 7};
    for (int i = 0; i < n; i += 5) {
      int c[5] = {0, 0, 0, 0, 0};
      for (int k = 0; k < 5 && i + k < n; k++) c[k] = codes[i + k];
      auto d = [&](int k) { return c[k] >> r.bits; };
      const int T = tb.trit[d(0) + 3 * (d(1) + 3 * (d(2) + 3 * (d(3) + 3 * d(4))))];
      for (int k = 0; k < 5 && i + k < n; k++) {
        b.put(pos, r.bits, c[k] & m);
        pos += r.bits;
        b.put(pos, n_t[k], T >> s_t[k]);
        pos += n_t[k];
      }
    }
  } else {
    static const uint8_t n_q[3] = {3, 2, 2}, s_q[3] = {0, 3, 5};
    for (int i = 0; i < n; i += 3) {
      int c[3] = {0, 0, 0};
      for (int k = 0; k < 3 && i + k < n; k++) c[k] = codes[i + k];
      const int Q = tb.quint[(c[0] >> r.bits) + 5 * ((c[1] >> r.bits) + 5 * (c[2] >> r.bits))];
      for (int k = 0; k < 3 && i + k < n; k++) {
        b.put(pos, r.bits, c[k] & m);
        pos += r.bits;
        b.put(pos, n_q[k], Q >> s_q[k]);
        pos += n_q[k];
      }
    }
  }
  return pos - start;
}

static inline Quant make_quant(Range r, bool weight) {
  Quant q{};
  q.r = r;
  q.levels = range_levels(r);
  for (int c = 0; c < q.levels; c++)
    q.value[c] = (uint8_t)(weight ? weight_value(r, c) : color_value(r, c));
  for (int v = 0; v <= (weight ? 64 : 255); v++) {
    int best = 0, bd = 1 << 20;
    for (int c = 0; c < q.levels; c++) {
      const int d = std::abs((int)q.value[c] - v);
      if (d < bd) bd = d, best = c;
    }
    q.nearest[v] = (uint8_t)best;
  }
  return q;
}

/* One way of spending the 128 bits. The endpoint range is not a choice: the
 * decoder derives it from the bits left over, so each row states the one it
 * will derive (checked by the host test through the reference decoder). */
struct Mode {
  uint16_t block_mode;      /* low 11 bits, 4x4 grid */
  bool dual, rgba;
  int partitions;
  Quant weight, color;
};

enum ModeId {
  S3_W3, S3_W4, S3_W8, S3_W16, /* one partition, RGB */
  S4_W4, S4_W8, S4_W16,        /* one partition, RGBA */
  D3_W6, D4_W4,                /* two weight planes */
  P3_W4, P3_W6, P4_W4,         /* two partitions */
  MODE_COUNT
};

struct Modes {
  Mode m[MODE_COUNT];
  Modes() {
    /* Weight range field R2 R1 R0 and H, for a 4x4 grid: bits 0-1 = R1 R2,
     * 4 = R0, 5-6 = height - 2, 7-8 = width - 4, 9 = H, 10 = dual plane. */
    auto bm = [](int R, int H, bool dual) {
      return (uint16_t)(((R >> 1) & 3) | ((R & 1) << 4) | (2 << 5) | (H << 9) | ((dual ? 1 : 0) << 10));
    };
    const Range w3{0, 1, 0}, w4{2, 0, 0}, w6{1, 1, 0}, w8{3, 0, 0}, w16{4, 0, 0};
    const Range c256{8, 0, 0}, c192{6, 1, 0}, c48{4, 1, 0}, c40{3, 0, 1}, c24{3, 1, 0}, c16{4, 0, 0};
    auto set = [&](ModeId id, int R, int H, bool dual, bool rgba, int parts, Range w, Range c) {
      m[id] = {bm(R, H, dual), dual, rgba, parts, make_quant(w, true), make_quant(c, false)};
    };
    set(S3_W3, 3, 0, false, false, 1, w3, c256);
    set(S3_W4, 4, 0, false, false, 1, w4, c256);
    set(S3_W8, 7, 0, false, false, 1, w8, c256);
    set(S3_W16, 4, 1, false, false, 1, w16, c192);
    set(S4_W4, 4, 0, false, true, 1, w4, c256);
    set(S4_W8, 7, 0, false, true, 1, w8, c192);
    set(S4_W16, 4, 1, false, true, 1, w16, c48);
    set(D3_W6, 6, 0, true, false, 1, w6, c16);
    set(D4_W4, 4, 0, true, true, 1, w4, c48);
    set(P3_W4, 4, 0, false, false, 2, w4, c40);
    set(P3_W6, 6, 0, false, false, 2, w6, c24);
    set(P4_W4, 4, 0, false, true, 2, w4, c16);
  }
};

static inline const Mode &mode(ModeId id) {
  static const Modes t;
  return t.m[id];
}

/* What will be written: quantised endpoint values and weight codes. */
struct Candidate {
  ModeId id = S3_W4;
  int seed = 0, ccs = 3;
  uint8_t ep[2][8];     /* codes, per partition: R0 R1 G0 G1 B0 B1 [A0 A1] */
  uint8_t w[2][16];     /* codes, per plane */
  uint32_t err = ~0u;
};

static inline void write_block(const Candidate &c, uint8_t out[16]) {
  const Mode &m = mode(c.id);
  Bits b, wb;
  b.put(0, 11, m.block_mode);
  b.put(11, 2, (uint32_t)m.partitions - 1);
  const int nv = m.rgba ? 8 : 6;
  const uint32_t cem = m.rgba ? 12 : 8;
  uint8_t ep[16];
  unsigned pos;
  if (m.partitions == 1) {
    b.put(13, 4, cem);
    pos = 17;
  } else {
    b.put(13, 10, (uint32_t)c.seed);
    b.put(23, 2, 0);
    b.put(25, 4, cem);
    pos = 29;
  }
  for (int p = 0; p < m.partitions; p++)
    memcpy(ep + p * nv, c.ep[p], (size_t)nv);
  ise_put(b, pos, m.color.r, ep, nv * m.partitions);
  uint8_t w[32];
  int nw = 16;
  if (m.dual) {
    nw = 32;
    for (int i = 0; i < 16; i++) w[2 * i] = c.w[0][i], w[2 * i + 1] = c.w[1][i];
  } else {
    memcpy(w, c.w[0], 16);
  }
  const unsigned wbits = ise_put(wb, 0, m.weight.r, w, nw);
  /* Weights fill the block from the top, bit reversed. */
  b.hi |= reverse64(wb.lo);
  b.lo |= reverse64(wb.hi);
  if (m.dual)
    b.put(128 - wbits - 2, 2, (uint32_t)c.ccs);
  b.store(out);
}

static inline void write_solid(const uint8_t c[4], uint8_t out[16]) {
  static const uint8_t head[8] = {0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
  memcpy(out, head, 8);
  for (int i = 0; i < 4; i++) out[8 + 2 * i] = out[9 + 2 * i] = c[i];
}

/* ---- fitting ------------------------------------------------------------ */
static inline int clamp255(float v) {
  return v <= 0.f ? 0 : v >= 255.f ? 255 : (int)(v + 0.5f);
}

/* Fit one line (channels in `chans`) through the texels of `mask`. */
static inline void fit_line(const uint8_t *px, uint16_t mask, unsigned chans, float e0[4], float e1[4]) {
  float mean[4] = {0, 0, 0, 0};
  int n = 0;
  int lo[4] = {255, 255, 255, 255}, hi[4] = {0, 0, 0, 0};
  for (int i = 0; i < 16; i++) {
    if (!((mask >> i) & 1)) continue;
    n++;
    for (int c = 0; c < 4; c++) {
      const int v = px[4 * i + c];
      mean[c] += (float)v;
      if (v < lo[c]) lo[c] = v;
      if (v > hi[c]) hi[c] = v;
    }
  }
  float inv = n ? 1.f / (float)n : 0.f;
  float axis[4];
  int big = 0;
  for (int c = 0; c < 4; c++) {
    mean[c] *= inv;
    if (!((chans >> c) & 1)) lo[c] = hi[c] = 0;
    if (hi[c] - lo[c] > hi[big] - lo[big]) big = c;
  }
  float cov[4][4] = {};
  for (int i = 0; i < 16; i++) {
    if (!((mask >> i) & 1)) continue;
    float d[4];
    for (int c = 0; c < 4; c++) d[c] = ((chans >> c) & 1) ? (float)px[4 * i + c] - mean[c] : 0.f;
    for (int a = 0; a < 4; a++)
      for (int c = a; c < 4; c++) cov[a][c] += d[a] * d[c];
  }
  for (int a = 0; a < 4; a++)
    for (int c = 0; c < a; c++) cov[a][c] = cov[c][a];
  for (int c = 0; c < 4; c++) axis[c] = cov[big][c];
  for (int it = 0; it < 4; it++) {
    float t[4], mx = 0.f;
    for (int a = 0; a < 4; a++) {
      t[a] = cov[a][0] * axis[0] + cov[a][1] * axis[1] + cov[a][2] * axis[2] + cov[a][3] * axis[3];
      mx = std::max(mx, std::fabs(t[a]));
    }
    if (mx < 1e-6f) break;
    for (int a = 0; a < 4; a++) axis[a] = t[a] / mx;
  }
  float len = axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2] + axis[3] * axis[3];
  float t0 = 0.f, t1 = 0.f;
  if (len > 1e-6f) {
    t0 = 1e9f;
    t1 = -1e9f;
    for (int i = 0; i < 16; i++) {
      if (!((mask >> i) & 1)) continue;
      float t = 0.f;
      for (int c = 0; c < 4; c++)
        if ((chans >> c) & 1) t += ((float)px[4 * i + c] - mean[c]) * axis[c];
      t0 = std::min(t0, t);
      t1 = std::max(t1, t);
    }
    t0 /= len;
    t1 /= len;
  }
  for (int c = 0; c < 4; c++) {
    if (!((chans >> c) & 1)) continue;
    e0[c] = mean[c] + axis[c] * t0;
    e1[c] = mean[c] + axis[c] * t1;
  }
}

/* Weight codes of a quantiser in ascending order of their value. */
struct Ordered {
  uint8_t code[16];
  float value[16];
  int n;
};
static inline const Ordered &ordered(ModeId id) {
  struct All {
    Ordered o[MODE_COUNT];
    All() {
      for (int i = 0; i < MODE_COUNT; i++) {
        const Quant &q = mode((ModeId)i).weight;
        o[i].n = q.levels;
        for (int c = 0; c < q.levels; c++) o[i].code[c] = (uint8_t)c;
        std::sort(o[i].code, o[i].code + q.levels, [&](uint8_t a, uint8_t b) { return q.value[a] < q.value[b]; });
        for (int c = 0; c < q.levels; c++) o[i].value[c] = (float)q.value[o[i].code[c]] / 64.f;
      }
    }
  };
  static const All a;
  return a.o[id];
}

/* Quantise the endpoints of partition p, keep the order CEM 8/12 needs, pick
 * the weights of `plane` for the channels it drives, and add up the error. */
static inline uint32_t assign(Candidate &c, const uint8_t *px, uint16_t mask, int p, int plane, unsigned chans,
                              const int ev[2][4], float *lsq) {
  const Mode &m = mode(c.id);
  const Ordered &o = ordered(c.id);
  float d[4] = {0, 0, 0, 0}, len = 0.f;
  for (int k = 0; k < 4; k++)
    if ((chans >> k) & 1) {
      d[k] = (float)(ev[1][k] - ev[0][k]);
      len += d[k] * d[k];
    }
  const float inv = len > 0.f ? 1.f / len : 0.f;
  uint32_t err = 0;
  for (int i = 0; i < 16; i++) {
    if (!((mask >> i) & 1)) continue;
    float t = 0.f;
    for (int k = 0; k < 4; k++)
      if ((chans >> k) & 1) t += ((float)px[4 * i + k] - (float)ev[0][k]) * d[k];
    t *= inv;
    int j = (int)(t * (float)(o.n - 1) + 0.5f);
    j = j < 0 ? 0 : j >= o.n ? o.n - 1 : j;
    if (j > 0 && t - o.value[j - 1] < o.value[j] - t) j--;
    else if (j + 1 < o.n && o.value[j + 1] - t < t - o.value[j]) j++;
    c.w[plane][i] = o.code[j];
    const int w = m.weight.value[o.code[j]];
    for (int k = 0; k < 4; k++)
      if ((chans >> k) & 1) {
        const int v = (ev[0][k] * (64 - w) + ev[1][k] * w + 32) >> 6;
        const int e = v - (int)px[4 * i + k];
        err += (uint32_t)(e * e);
      }
    if (lsq) {
      const float b = o.value[j], a = 1.f - b;
      lsq[0] += a * a;
      lsq[1] += a * b;
      lsq[2] += b * b;
      for (int k = 0; k < 4; k++) {
        lsq[3 + k] += a * (float)px[4 * i + k];
        lsq[7 + k] += b * (float)px[4 * i + k];
      }
    }
  }
  (void)p;
  return err;
}

static inline void quantise(Candidate &c, int p, const float e0[4], const float e1[4], int ev[2][4]) {
  const Mode &m = mode(c.id);
  uint8_t q[2][4];
  int sum[2] = {0, 0};
  for (int k = 0; k < 4; k++) {
    if (k == 3 && !m.rgba) {
      ev[0][3] = ev[1][3] = 255;
      continue;
    }
    q[0][k] = m.color.nearest[clamp255(e0[k])];
    q[1][k] = m.color.nearest[clamp255(e1[k])];
    ev[0][k] = m.color.value[q[0][k]];
    ev[1][k] = m.color.value[q[1][k]];
    if (k < 3) sum[0] += ev[0][k], sum[1] += ev[1][k];
  }
  /* The decoder swaps and blue-contracts when the second endpoint is darker. */
  const int s = sum[1] < sum[0];
  if (s)
    for (int k = 0; k < (m.rgba ? 4 : 3); k++) std::swap(ev[0][k], ev[1][k]);
  for (int k = 0; k < (m.rgba ? 4 : 3); k++) {
    c.ep[p][2 * k] = q[s][k];
    c.ep[p][2 * k + 1] = q[1 - s][k];
  }
}

/* Try one mode. `split` is the channel of the second plane (dual modes) or the
 * index into the partition table (two-partition modes). */
static inline void try_mode(Candidate &best, const uint8_t *px, ModeId id, int split = 0) {
  const Mode &m = mode(id);
  Candidate c;
  c.id = id;
  const unsigned all = m.rgba ? 15u : 7u;
  uint16_t masks[2] = {0xffff, 0};
  if (m.partitions == 2) {
    const Tables &t = tables();
    masks[1] = t.part_mask[split];
    masks[0] = (uint16_t)~masks[1];
    c.seed = t.part_seed[split];
  }
  const unsigned ch0 = m.dual ? all & ~(1u << split) : all;
  if (m.dual) c.ccs = split;
  c.err = 0;
  for (int p = 0; p < m.partitions; p++) {
    float e0[4] = {0, 0, 0, 255}, e1[4] = {0, 0, 0, 255};
    fit_line(px, masks[p], ch0, e0, e1);
    if (m.dual) fit_line(px, masks[p], 1u << split, e0, e1);
    int ev[2][4];
    float lsq[2][11] = {};
    Candidate a = c;
    quantise(a, p, e0, e1, ev);
    uint32_t err = assign(a, px, masks[p], p, 0, ch0, ev, lsq[0]);
    if (m.dual) err += assign(a, px, masks[p], p, 1, 1u << split, ev, lsq[1]);
    /* One least-squares pass over the endpoints. */
    if (err) {
      bool ok = false;
      for (int pl = 0; pl < (m.dual ? 2 : 1); pl++) {
        const float *l = lsq[pl], det = l[0] * l[2] - l[1] * l[1];
        if (det < 1e-3f) continue;
        for (int k = 0; k < 4; k++) {
          if (!(((pl ? 1u << split : ch0) >> k) & 1)) continue;
          e0[k] = (l[3 + k] * l[2] - l[7 + k] * l[1]) / det;
          e1[k] = (l[7 + k] * l[0] - l[3 + k] * l[1]) / det;
          ok = true;
        }
      }
      if (ok) {
        Candidate r = c;
        quantise(r, p, e0, e1, ev);
        uint32_t e2 = assign(r, px, masks[p], p, 0, ch0, ev, nullptr);
        if (m.dual) e2 += assign(r, px, masks[p], p, 1, 1u << split, ev, nullptr);
        if (e2 < err) a = r, err = e2;
      }
    }
    const uint32_t sum = c.err + err;
    memcpy(c.ep[p], a.ep[p], 8);
    for (int i = 0; i < 16; i++)
      if ((masks[p] >> i) & 1) c.w[0][i] = a.w[0][i], c.w[1][i] = a.w[1][i];
    c.err = sum;
    if (sum >= best.err) return;
  }
  best = c;
}

/* Two groups of texels, then the partition patterns closest to that split. */
static inline int near_partitions(const uint8_t *px, int out[], int want) {
  int a = 0, b = 0, dmax = -1;
  auto dist = [&](int i, const float *c) {
    float s = 0;
    for (int k = 0; k < 4; k++) s += ((float)px[4 * i + k] - c[k]) * ((float)px[4 * i + k] - c[k]);
    return s;
  };
  float ca[4], cb[4];
  for (int k = 0; k < 4; k++) ca[k] = (float)px[k];
  for (int i = 0; i < 16; i++) {
    const float s = dist(i, ca);
    if ((int)s > dmax) dmax = (int)s, a = i;
  }
  for (int k = 0; k < 4; k++) ca[k] = (float)px[4 * a + k];
  dmax = -1;
  for (int i = 0; i < 16; i++) {
    const float s = dist(i, ca);
    if ((int)s > dmax) dmax = (int)s, b = i;
  }
  for (int k = 0; k < 4; k++) cb[k] = (float)px[4 * b + k];
  uint16_t m = 0;
  for (int it = 0; it < 3; it++) {
    m = 0;
    float sa[4] = {}, sb[4] = {};
    int na = 0, nb = 0;
    for (int i = 0; i < 16; i++) {
      const bool in_b = dist(i, cb) < dist(i, ca);
      if (in_b) m |= (uint16_t)(1u << i), nb++;
      else na++;
      for (int k = 0; k < 4; k++) (in_b ? sb : sa)[k] += (float)px[4 * i + k];
    }
    if (!na || !nb) return 0;
    for (int k = 0; k < 4; k++) ca[k] = sa[k] / (float)na, cb[k] = sb[k] / (float)nb;
  }
  const Tables &t = tables();
  int score[8], n = 0;
  for (int i = 0; i < t.parts; i++) {
    int s = __builtin_popcount((unsigned)(t.part_mask[i] ^ m));
    s = std::min(s, 16 - s);
    if (n == want && s >= score[n - 1]) continue;
    int j = n < want ? n++ : n - 1;
    for (; j > 0 && score[j - 1] > s; j--) score[j] = score[j - 1], out[j] = out[j - 1];
    score[j] = s;
    out[j] = i;
  }
  return n;
}

/* 16 RGBA8 texels -> one ASTC 4x4 block. `good` is the summed squared error at
 * which the search stops (over 16 texels and 4 channels). */
static inline void encode_texels(const uint8_t px[64], uint8_t out[16], uint32_t good = 96) {
  uint32_t first;
  memcpy(&first, px, 4);
  bool solid = true, opaque = true, rgb_flat = true;
  for (int i = 0; i < 16; i++) {
    uint32_t v;
    memcpy(&v, px + 4 * i, 4);
    solid = solid && v == first;
    opaque = opaque && px[4 * i + 3] == 255;
    rgb_flat = rgb_flat && !memcmp(px + 4 * i, px, 3);
  }
  if (solid) {
    write_solid(px, out);
    return;
  }
  Candidate best;
  if (opaque) {
    try_mode(best, px, S3_W8);
    if (best.err > good) try_mode(best, px, S3_W16);
  } else {
    try_mode(best, px, S4_W8);
    if (best.err > good) try_mode(best, px, S4_W16);
    if (best.err > good && !rgb_flat) try_mode(best, px, D4_W4, 3);
  }
  /* Partitions with alpha have coarse endpoints: only for a poor block. */
  if (best.err > (opaque ? good : 8 * good) && !rgb_flat) {
    int idx[4];
    const int n = near_partitions(px, idx, 2);
    for (int i = 0; i < n && best.err > good; i++) {
      if (opaque) {
        try_mode(best, px, P3_W6, idx[i]);
        if (best.err > good) try_mode(best, px, P3_W4, idx[i]);
      } else {
        try_mode(best, px, P4_W4, idx[i]);
      }
    }
    if (best.err > 8 * good)
      for (int k = 0; k < 3; k++) try_mode(best, px, opaque ? D3_W6 : D4_W4, k);
  }
  write_block(best, out);
}

/* ---- BC blocks ---------------------------------------------------------- */
/* The colour half of a BC1/BC2/BC3 block with constant alpha, no fitting.
 * False when it needs one (transparent texels of a 3-colour BC1 block). */
static inline bool encode_color_direct(const uint8_t *blk, bool bc1, uint8_t alpha, uint8_t out[16]) {
  const uint16_t c0 = (uint16_t)(blk[0] | (blk[1] << 8)), c1 = (uint16_t)(blk[2] | (blk[3] << 8));
  uint32_t idx = (uint32_t)blk[4] | ((uint32_t)blk[5] << 8) | ((uint32_t)blk[6] << 16) | ((uint32_t)blk[7] << 24);
  const bool three = bc1 && c0 <= c1;
  if (three && (idx & (idx >> 1) & 0x55555555u))
    return false;
  uint8_t e[2][4];
  const uint16_t cc[2] = {c0, c1};
  for (int i = 0; i < 2; i++) {
    const uint32_t r = cc[i] >> 11, g = (cc[i] >> 5) & 63, b = cc[i] & 31;
    e[i][0] = (uint8_t)((r << 3) | (r >> 2));
    e[i][1] = (uint8_t)((g << 2) | (g >> 4));
    e[i][2] = (uint8_t)((b << 3) | (b >> 2));
    e[i][3] = alpha;
  }
  /* All texels on one endpoint: a constant block. */
  if (c0 == c1 || idx == 0 || idx == 0x55555555u) {
    write_solid(e[idx == 0x55555555u ? 1 : 0], out);
    return true;
  }
  Candidate c;
  c.id = three ? S3_W3 : alpha == 255 ? S3_W4 : S4_W4;
  const int swap = e[1][0] + e[1][1] + e[1][2] < e[0][0] + e[0][1] + e[0][2];
  for (int k = 0; k < 4; k++) {
    c.ep[0][2 * k] = e[swap][k];
    c.ep[0][2 * k + 1] = e[1 - swap][k];
  }
  /* index -> step from endpoint 0 to endpoint 1 */
  static const uint8_t step4[4] = {0, 3, 1, 2}, step3[4] = {0, 2, 1, 1};
  for (int i = 0; i < 16; i++) {
    const int s = (three ? step3 : step4)[(idx >> (2 * i)) & 3], top = three ? 2 : 3;
    c.w[0][i] = (uint8_t)(swap ? top - s : s);
  }
  write_block(c, out);
  return true;
}

} // namespace dxmt::astc
