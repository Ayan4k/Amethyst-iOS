/*
 * wg_loopback.c - see wg_loopback.h.
 *
 * All primitives (BLAKE2s, HMAC/HKDF, ChaCha20-Poly1305, X25519) are
 * implemented here from their public specifications (RFC 7693, RFC 8439,
 * RFC 7748) and the WireGuard protocol description.  No dynamic
 * allocation, no platform dependencies beyond <string.h>.
 */
#define _POSIX_C_SOURCE 199309L
#include "wg_loopback.h"
#include "wg_loopback_internal.h"

#include <string.h>
#include <time.h>

/* ------------------------------------------------------------------ */
/* small helpers                                                       */
/* ------------------------------------------------------------------ */

static void secure_zero(void *p, size_t len)
{
    volatile uint8_t *v = (volatile uint8_t *)p;
    while (len--)
        *v++ = 0;
}

static int ct_equal(const uint8_t *a, const uint8_t *b, size_t len)
{
    uint8_t diff = 0;
    size_t i;
    for (i = 0; i < len; i++)
        diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

static uint32_t load32_le(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t load64_le(const uint8_t *p)
{
    return (uint64_t)load32_le(p) | ((uint64_t)load32_le(p + 4) << 32);
}

static void store32_le(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void store64_le(uint8_t *p, uint64_t v)
{
    store32_le(p, (uint32_t)v);
    store32_le(p + 4, (uint32_t)(v >> 32));
}

static void store32_be(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static void store64_be(uint8_t *p, uint64_t v)
{
    store32_be(p, (uint32_t)(v >> 32));
    store32_be(p + 4, (uint32_t)v);
}

static uint32_t rotr32(uint32_t x, int n)
{
    return (x >> n) | (x << (32 - n));
}

/* ------------------------------------------------------------------ */
/* BLAKE2s (RFC 7693)                                                  */
/* ------------------------------------------------------------------ */

typedef struct {
    uint32_t h[8];
    uint64_t bytes_done; /* bytes already compressed */
    uint8_t buf[64];
    size_t buflen;
    size_t outlen;
} blake2s_ctx;

static const uint32_t blake2s_iv[8] = {
    0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
    0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u
};

static const uint8_t blake2s_sigma[10][16] = {
    { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    { 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
    { 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4 },
    { 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8 },
    { 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13 },
    { 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9 },
    { 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11 },
    { 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10 },
    { 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5 },
    { 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0 }
};

#define BLAKE2S_G(a, b, c, d, x, y)                                       \
    do {                                                                  \
        v[a] = v[a] + v[b] + (x);                                        \
        v[d] = rotr32(v[d] ^ v[a], 16);                                  \
        v[c] = v[c] + v[d];                                              \
        v[b] = rotr32(v[b] ^ v[c], 12);                                  \
        v[a] = v[a] + v[b] + (y);                                        \
        v[d] = rotr32(v[d] ^ v[a], 8);                                   \
        v[c] = v[c] + v[d];                                              \
        v[b] = rotr32(v[b] ^ v[c], 7);                                   \
    } while (0)

static void blake2s_compress(blake2s_ctx *ctx, const uint8_t block[64],
                             uint64_t total_bytes, int is_last)
{
    uint32_t m[16];
    uint32_t v[16];
    int i, round;

    for (i = 0; i < 16; i++)
        m[i] = load32_le(block + 4 * i);
    for (i = 0; i < 8; i++) {
        v[i] = ctx->h[i];
        v[i + 8] = blake2s_iv[i];
    }
    v[12] ^= (uint32_t)total_bytes;
    v[13] ^= (uint32_t)(total_bytes >> 32);
    if (is_last)
        v[14] = ~v[14];

    for (round = 0; round < 10; round++) {
        const uint8_t *s = blake2s_sigma[round];
        BLAKE2S_G(0, 4, 8, 12, m[s[0]], m[s[1]]);
        BLAKE2S_G(1, 5, 9, 13, m[s[2]], m[s[3]]);
        BLAKE2S_G(2, 6, 10, 14, m[s[4]], m[s[5]]);
        BLAKE2S_G(3, 7, 11, 15, m[s[6]], m[s[7]]);
        BLAKE2S_G(0, 5, 10, 15, m[s[8]], m[s[9]]);
        BLAKE2S_G(1, 6, 11, 12, m[s[10]], m[s[11]]);
        BLAKE2S_G(2, 7, 8, 13, m[s[12]], m[s[13]]);
        BLAKE2S_G(3, 4, 9, 14, m[s[14]], m[s[15]]);
    }
    for (i = 0; i < 8; i++)
        ctx->h[i] ^= v[i] ^ v[i + 8];
}

static void blake2s_init(blake2s_ctx *ctx, size_t outlen,
                         const uint8_t *key, size_t key_len)
{
    int i;
    for (i = 0; i < 8; i++)
        ctx->h[i] = blake2s_iv[i];
    /* parameter block: digest length, key length, fanout 1, depth 1 */
    ctx->h[0] ^= 0x01010000u ^ ((uint32_t)key_len << 8) ^ (uint32_t)outlen;
    ctx->bytes_done = 0;
    ctx->buflen = 0;
    ctx->outlen = outlen;
    if (key_len > 0) {
        memset(ctx->buf, 0, 64);
        memcpy(ctx->buf, key, key_len);
        ctx->buflen = 64; /* key block counts as a full block */
    }
}

static void blake2s_update(blake2s_ctx *ctx, const uint8_t *data, size_t len)
{
    while (len > 0) {
        size_t take;
        if (ctx->buflen == 64) {
            ctx->bytes_done += 64;
            blake2s_compress(ctx, ctx->buf, ctx->bytes_done, 0);
            ctx->buflen = 0;
        }
        take = 64 - ctx->buflen;
        if (take > len)
            take = len;
        memcpy(ctx->buf + ctx->buflen, data, take);
        ctx->buflen += take;
        data += take;
        len -= take;
    }
}

static void blake2s_final(blake2s_ctx *ctx, uint8_t *out)
{
    uint8_t full[32];
    int i;
    ctx->bytes_done += ctx->buflen;
    memset(ctx->buf + ctx->buflen, 0, 64 - ctx->buflen);
    blake2s_compress(ctx, ctx->buf, ctx->bytes_done, 1);
    for (i = 0; i < 8; i++)
        store32_le(full + 4 * i, ctx->h[i]);
    memcpy(out, full, ctx->outlen);
    secure_zero(ctx, sizeof(*ctx));
    secure_zero(full, sizeof(full));
}

void wgint_blake2s(uint8_t out[32], const uint8_t *key, size_t key_len,
                   const uint8_t *data, size_t data_len)
{
    blake2s_ctx ctx;
    blake2s_init(&ctx, 32, key, key_len);
    if (data_len > 0)
        blake2s_update(&ctx, data, data_len);
    blake2s_final(&ctx, out);
}

void wgint_blake2s_mac16(uint8_t out[16], const uint8_t key[32],
                         const uint8_t *data, size_t data_len)
{
    blake2s_ctx ctx;
    blake2s_init(&ctx, 16, key, 32);
    if (data_len > 0)
        blake2s_update(&ctx, data, data_len);
    blake2s_final(&ctx, out);
}

/* Hash of two concatenated parts, 32-byte output (protocol helper). */
static void hash2(uint8_t out[32], const uint8_t *a, size_t a_len,
                  const uint8_t *b, size_t b_len)
{
    blake2s_ctx ctx;
    blake2s_init(&ctx, 32, NULL, 0);
    if (a_len > 0)
        blake2s_update(&ctx, a, a_len);
    if (b_len > 0)
        blake2s_update(&ctx, b, b_len);
    blake2s_final(&ctx, out);
}

/* ------------------------------------------------------------------ */
/* HMAC-BLAKE2s and WireGuard KDF (HKDF with empty info)               */
/* ------------------------------------------------------------------ */

void wgint_hmac_blake2s(uint8_t out[32], const uint8_t *key, size_t key_len,
                        const uint8_t *data1, size_t len1,
                        const uint8_t *data2, size_t len2)
{
    uint8_t key_block[64];
    uint8_t pad[64];
    uint8_t inner[32];
    blake2s_ctx ctx;
    size_t i;

    memset(key_block, 0, sizeof(key_block));
    if (key_len > 64)
        wgint_blake2s(key_block, NULL, 0, key, key_len);
    else if (key_len > 0)
        memcpy(key_block, key, key_len);

    for (i = 0; i < 64; i++)
        pad[i] = (uint8_t)(key_block[i] ^ 0x36);
    blake2s_init(&ctx, 32, NULL, 0);
    blake2s_update(&ctx, pad, 64);
    if (len1 > 0)
        blake2s_update(&ctx, data1, len1);
    if (len2 > 0)
        blake2s_update(&ctx, data2, len2);
    blake2s_final(&ctx, inner);

    for (i = 0; i < 64; i++)
        pad[i] = (uint8_t)(key_block[i] ^ 0x5c);
    blake2s_init(&ctx, 32, NULL, 0);
    blake2s_update(&ctx, pad, 64);
    blake2s_update(&ctx, inner, 32);
    blake2s_final(&ctx, out);

    secure_zero(key_block, sizeof(key_block));
    secure_zero(pad, sizeof(pad));
    secure_zero(inner, sizeof(inner));
}

/*
 * Kdf_n(chaining_key, input): t0 = HMAC(ck, input),
 * t1 = HMAC(t0, 0x01), t2 = HMAC(t0, t1 || 0x02), t3 likewise.
 * Outputs are written only after all derivation, so out1 may alias ck.
 */
static void kdf(int n, const uint8_t ck[32], const uint8_t *input,
                size_t input_len, uint8_t *out1, uint8_t *out2,
                uint8_t *out3)
{
    uint8_t t0[32], t1[32], t2[32], t3[32];
    uint8_t counter;

    wgint_hmac_blake2s(t0, ck, 32, input, input_len, NULL, 0);
    counter = 1;
    wgint_hmac_blake2s(t1, t0, 32, &counter, 1, NULL, 0);
    if (n >= 2) {
        counter = 2;
        wgint_hmac_blake2s(t2, t0, 32, t1, 32, &counter, 1);
    }
    if (n >= 3) {
        counter = 3;
        wgint_hmac_blake2s(t3, t0, 32, t2, 32, &counter, 1);
    }
    if (out1)
        memcpy(out1, t1, 32);
    if (n >= 2 && out2)
        memcpy(out2, t2, 32);
    if (n >= 3 && out3)
        memcpy(out3, t3, 32);
    secure_zero(t0, sizeof(t0));
    secure_zero(t1, sizeof(t1));
    secure_zero(t2, sizeof(t2));
    secure_zero(t3, sizeof(t3));
}

/* ------------------------------------------------------------------ */
/* ChaCha20 (RFC 8439)                                                 */
/* ------------------------------------------------------------------ */

#define CHACHA_QR(a, b, c, d)                                             \
    do {                                                                  \
        x[a] += x[b]; x[d] = (x[d] ^ x[a]) << 16 | (x[d] ^ x[a]) >> 16;  \
        x[c] += x[d]; x[b] = (x[b] ^ x[c]) << 12 | (x[b] ^ x[c]) >> 20;  \
        x[a] += x[b]; x[d] = (x[d] ^ x[a]) << 8  | (x[d] ^ x[a]) >> 24;  \
        x[c] += x[d]; x[b] = (x[b] ^ x[c]) << 7  | (x[b] ^ x[c]) >> 25;  \
    } while (0)

static void chacha20_block(const uint8_t key[32], const uint8_t nonce[12],
                           uint32_t counter, uint8_t out[64])
{
    uint32_t x[16], orig[16];
    int i, round;

    x[0] = 0x61707865u; x[1] = 0x3320646eu;
    x[2] = 0x79622d32u; x[3] = 0x6b206574u;
    for (i = 0; i < 8; i++)
        x[4 + i] = load32_le(key + 4 * i);
    x[12] = counter;
    for (i = 0; i < 3; i++)
        x[13 + i] = load32_le(nonce + 4 * i);
    memcpy(orig, x, sizeof(x));

    for (round = 0; round < 10; round++) {
        CHACHA_QR(0, 4, 8, 12);
        CHACHA_QR(1, 5, 9, 13);
        CHACHA_QR(2, 6, 10, 14);
        CHACHA_QR(3, 7, 11, 15);
        CHACHA_QR(0, 5, 10, 15);
        CHACHA_QR(1, 6, 11, 12);
        CHACHA_QR(2, 7, 8, 13);
        CHACHA_QR(3, 4, 9, 14);
    }
    for (i = 0; i < 16; i++)
        store32_le(out + 4 * i, x[i] + orig[i]);
    secure_zero(x, sizeof(x));
    secure_zero(orig, sizeof(orig));
}

static void chacha20_xor(uint8_t *out, const uint8_t *in, size_t len,
                         const uint8_t key[32], const uint8_t nonce[12],
                         uint32_t initial_counter)
{
    uint8_t block[64];
    uint32_t counter = initial_counter;
    size_t i;

    while (len > 0) {
        size_t take = len < 64 ? len : 64;
        chacha20_block(key, nonce, counter++, block);
        for (i = 0; i < take; i++)
            out[i] = (uint8_t)(in[i] ^ block[i]);
        out += take;
        in += take;
        len -= take;
    }
    secure_zero(block, sizeof(block));
}

/* ------------------------------------------------------------------ */
/* Poly1305 (RFC 8439), 26-bit limbs                                   */
/* ------------------------------------------------------------------ */

typedef struct {
    uint64_t r[5];
    uint64_t s[5]; /* s[i] = 5 * r[i] */
    uint64_t a[5]; /* accumulator */
    uint8_t pad[16];
    uint8_t buf[16];
    size_t buflen;
} poly1305_ctx;

static void poly1305_init(poly1305_ctx *ctx, const uint8_t key[32])
{
    uint32_t t0 = load32_le(key), t1 = load32_le(key + 4);
    uint32_t t2 = load32_le(key + 8), t3 = load32_le(key + 12);
    int i;

    ctx->r[0] = t0 & 0x3ffffffULL;
    ctx->r[1] = (((uint64_t)t0 >> 26) | ((uint64_t)t1 << 6)) & 0x3ffff03ULL;
    ctx->r[2] = (((uint64_t)t1 >> 20) | ((uint64_t)t2 << 12)) & 0x3ffc0ffULL;
    ctx->r[3] = (((uint64_t)t2 >> 14) | ((uint64_t)t3 << 18)) & 0x3f03fffULL;
    ctx->r[4] = ((uint64_t)t3 >> 8) & 0x00fffffULL;
    for (i = 0; i < 5; i++) {
        ctx->s[i] = ctx->r[i] * 5;
        ctx->a[i] = 0;
    }
    memcpy(ctx->pad, key + 16, 16);
    ctx->buflen = 0;
}

static void poly1305_block(poly1305_ctx *ctx, const uint8_t block[16],
                           int full_block)
{
    uint32_t t0 = load32_le(block), t1 = load32_le(block + 4);
    uint32_t t2 = load32_le(block + 8), t3 = load32_le(block + 12);
    uint64_t d[5], c;
    uint64_t *a = ctx->a, *r = ctx->r, *s = ctx->s;

    a[0] += t0 & 0x3ffffffULL;
    a[1] += (((uint64_t)t0 >> 26) | ((uint64_t)t1 << 6)) & 0x3ffffffULL;
    a[2] += (((uint64_t)t1 >> 20) | ((uint64_t)t2 << 12)) & 0x3ffffffULL;
    a[3] += (((uint64_t)t2 >> 14) | ((uint64_t)t3 << 18)) & 0x3ffffffULL;
    a[4] += ((uint64_t)t3 >> 8) | (full_block ? (1ULL << 24) : 0);

    d[0] = a[0]*r[0] + a[1]*s[4] + a[2]*s[3] + a[3]*s[2] + a[4]*s[1];
    d[1] = a[0]*r[1] + a[1]*r[0] + a[2]*s[4] + a[3]*s[3] + a[4]*s[2];
    d[2] = a[0]*r[2] + a[1]*r[1] + a[2]*r[0] + a[3]*s[4] + a[4]*s[3];
    d[3] = a[0]*r[3] + a[1]*r[2] + a[2]*r[1] + a[3]*r[0] + a[4]*s[4];
    d[4] = a[0]*r[4] + a[1]*r[3] + a[2]*r[2] + a[3]*r[1] + a[4]*r[0];

    c = d[0] >> 26; a[0] = d[0] & 0x3ffffffULL; d[1] += c;
    c = d[1] >> 26; a[1] = d[1] & 0x3ffffffULL; d[2] += c;
    c = d[2] >> 26; a[2] = d[2] & 0x3ffffffULL; d[3] += c;
    c = d[3] >> 26; a[3] = d[3] & 0x3ffffffULL; d[4] += c;
    c = d[4] >> 26; a[4] = d[4] & 0x3ffffffULL;
    a[0] += c * 5;
    c = a[0] >> 26; a[0] &= 0x3ffffffULL; a[1] += c;
}

static void poly1305_update(poly1305_ctx *ctx, const uint8_t *data,
                            size_t len)
{
    while (len > 0) {
        size_t take;
        if (ctx->buflen == 16) {
            poly1305_block(ctx, ctx->buf, 1);
            ctx->buflen = 0;
        }
        take = 16 - ctx->buflen;
        if (take > len)
            take = len;
        memcpy(ctx->buf + ctx->buflen, data, take);
        ctx->buflen += take;
        data += take;
        len -= take;
    }
}

static void poly1305_final(poly1305_ctx *ctx, uint8_t tag[16])
{
    uint64_t *a = ctx->a;
    uint64_t c, g[5], mask, not_mask, h[5], f0, f1;
    int64_t g4;
    int i;

    if (ctx->buflen == 16) {
        poly1305_block(ctx, ctx->buf, 1);
    } else if (ctx->buflen > 0) {
        ctx->buf[ctx->buflen] = 1;
        memset(ctx->buf + ctx->buflen + 1, 0, 16 - ctx->buflen - 1);
        poly1305_block(ctx, ctx->buf, 0);
    }

    /* full carry propagation */
    c = a[1] >> 26; a[1] &= 0x3ffffffULL; a[2] += c;
    c = a[2] >> 26; a[2] &= 0x3ffffffULL; a[3] += c;
    c = a[3] >> 26; a[3] &= 0x3ffffffULL; a[4] += c;
    c = a[4] >> 26; a[4] &= 0x3ffffffULL; a[0] += c * 5;
    c = a[0] >> 26; a[0] &= 0x3ffffffULL; a[1] += c;

    /* g = a + 5 - 2^130; select g if a >= 2^130 - 5, else a */
    g[0] = a[0] + 5;          c = g[0] >> 26; g[0] &= 0x3ffffffULL;
    g[1] = a[1] + c;          c = g[1] >> 26; g[1] &= 0x3ffffffULL;
    g[2] = a[2] + c;          c = g[2] >> 26; g[2] &= 0x3ffffffULL;
    g[3] = a[3] + c;          c = g[3] >> 26; g[3] &= 0x3ffffffULL;
    g4 = (int64_t)(a[4] + c) - (int64_t)(1ULL << 26);
    g[4] = (uint64_t)g4;
    mask = (uint64_t)(-(int64_t)(g4 >= 0)); /* all-ones iff select g */
    not_mask = ~mask;
    for (i = 0; i < 5; i++)
        h[i] = (a[i] & not_mask) | (g[i] & mask);

    /* tag = (h mod 2^128) + pad (mod 2^128) */
    f0 = h[0] + (h[1] << 26) + (h[2] << 52);
    f1 = (h[2] >> 12) + (h[3] << 14) + (h[4] << 40);
    f0 += load64_le(ctx->pad);
    f1 += load64_le(ctx->pad + 8) + (f0 < load64_le(ctx->pad) ? 1 : 0);
    store64_le(tag, f0);
    store64_le(tag + 8, f1);
    secure_zero(ctx, sizeof(*ctx));
}

/* ------------------------------------------------------------------ */
/* ChaCha20-Poly1305 AEAD                                              */
/* ------------------------------------------------------------------ */

static void aead_tag(const uint8_t key[32], const uint8_t nonce[12],
                     const uint8_t *ad, size_t ad_len,
                     const uint8_t *ciphertext, size_t ciphertext_len,
                     uint8_t tag[16])
{
    uint8_t block0[64];
    uint8_t lengths[16];
    static const uint8_t zeros[16] = { 0 };
    poly1305_ctx ctx;

    chacha20_block(key, nonce, 0, block0);
    poly1305_init(&ctx, block0);
    secure_zero(block0, sizeof(block0));

    if (ad_len > 0)
        poly1305_update(&ctx, ad, ad_len);
    if (ad_len % 16 != 0)
        poly1305_update(&ctx, zeros, 16 - (ad_len % 16));
    if (ciphertext_len > 0)
        poly1305_update(&ctx, ciphertext, ciphertext_len);
    if (ciphertext_len % 16 != 0)
        poly1305_update(&ctx, zeros, 16 - (ciphertext_len % 16));
    store64_le(lengths, (uint64_t)ad_len);
    store64_le(lengths + 8, (uint64_t)ciphertext_len);
    poly1305_update(&ctx, lengths, 16);
    poly1305_final(&ctx, tag);
}

void wgint_aead_encrypt(uint8_t *out, const uint8_t key[32],
                        const uint8_t nonce[12],
                        const uint8_t *ad, size_t ad_len,
                        const uint8_t *plaintext, size_t plaintext_len)
{
    if (plaintext_len > 0)
        chacha20_xor(out, plaintext, plaintext_len, key, nonce, 1);
    aead_tag(key, nonce, ad, ad_len, out, plaintext_len,
             out + plaintext_len);
}

int wgint_aead_decrypt(uint8_t *out, const uint8_t key[32],
                       const uint8_t nonce[12],
                       const uint8_t *ad, size_t ad_len,
                       const uint8_t *ciphertext_and_tag, size_t total_len)
{
    uint8_t expected[16];
    size_t ciphertext_len;

    if (total_len < 16)
        return -1;
    ciphertext_len = total_len - 16;
    aead_tag(key, nonce, ad, ad_len, ciphertext_and_tag, ciphertext_len,
             expected);
    if (!ct_equal(expected, ciphertext_and_tag + ciphertext_len, 16)) {
        secure_zero(expected, sizeof(expected));
        return -1;
    }
    secure_zero(expected, sizeof(expected));
    if (ciphertext_len > 0)
        chacha20_xor(out, ciphertext_and_tag, ciphertext_len, key, nonce, 1);
    return 0;
}

/* ------------------------------------------------------------------ */
/* X25519 (RFC 7748)                                                   */
/*                                                                     */
/* Field arithmetic mod p = 2^255 - 19 in 16 limbs of 16 bits.  This   */
/* is deliberately simple and auditable; a handshake needs only a few  */
/* scalar multiplications, so the speed is ample for loopback.  All    */
/* operations run in data-independent time at the source level (fixed  */
/* loops, masked conditional swaps/subtractions); no claim is made     */
/* about compiler- or microarchitecture-level side channels.           */
/* ------------------------------------------------------------------ */

typedef struct {
    uint32_t v[16]; /* little-endian, each < 2^16, value < p */
} fe;

static const fe fe_p = { {
    0xffed, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff,
    0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0x7fff
} };

/* If a >= p, replace a with a - p.  a must be < 2^256 with limbs < 2^16. */
static void fe_cond_sub_p(fe *a)
{
    uint32_t diff[16];
    uint32_t borrow = 0;
    uint32_t mask;
    int i;

    for (i = 0; i < 16; i++) {
        uint32_t d = a->v[i] - fe_p.v[i] - borrow;
        borrow = (d >> 16) & 1; /* underflow sets high bits */
        diff[i] = d & 0xffff;
    }
    /* borrow == 1 means a < p: keep a.  Otherwise take diff. */
    mask = 0u - (borrow ^ 1u);
    for (i = 0; i < 16; i++)
        a->v[i] = (a->v[i] & ~mask) | (diff[i] & mask);
}

static void fe_add(fe *out, const fe *a, const fe *b)
{
    uint32_t carry = 0;
    int i;
    fe r;

    for (i = 0; i < 16; i++) {
        uint32_t s = a->v[i] + b->v[i] + carry;
        r.v[i] = s & 0xffff;
        carry = s >> 16;
    }
    /* a, b < 2^255 in all uses, so r < 2p + small; two conditional
     * subtractions always canonicalise.  (carry out of the top limb
     * would mean a value >= 2^256, which cannot occur here.) */
    fe_cond_sub_p(&r);
    fe_cond_sub_p(&r);
    *out = r;
}

static void fe_sub(fe *out, const fe *a, const fe *b)
{
    /* out = a + (p - b), canonicalised by fe_add.  Requires b <= p. */
    fe pb;
    uint32_t borrow = 0;
    int i;

    for (i = 0; i < 16; i++) {
        uint32_t d = fe_p.v[i] - b->v[i] - borrow;
        borrow = (d >> 16) & 1;
        pb.v[i] = d & 0xffff;
    }
    fe_add(out, a, &pb);
}

static void fe_mul(fe *out, const fe *a, const fe *b)
{
    uint64_t acc[32];
    fe r;
    int i, j, pass;

    for (i = 0; i < 32; i++)
        acc[i] = 0;
    for (i = 0; i < 16; i++)
        for (j = 0; j < 16; j++)
            acc[i + j] += (uint64_t)a->v[i] * b->v[j];

    /*
     * Reduce mod 2^255 - 19.  Since 2^256 = 38 (mod p), a limb at
     * position k >= 16 folds into position k - 16 multiplied by 38.
     * Alternate folding with carry normalisation until nothing is left
     * above limb 15; each pass shrinks the excess by orders of
     * magnitude, so a fixed small number of passes suffices.
     */
    for (pass = 0; pass < 6; pass++) {
        uint64_t carry = 0;
        for (i = 31; i >= 16; i--) {
            acc[i - 16] += acc[i] * 38;
            acc[i] = 0;
        }
        for (i = 0; i < 31; i++) {
            carry = acc[i] >> 16;
            acc[i] &= 0xffff;
            acc[i + 1] += carry;
        }
        acc[31] &= 0xffff;
    }
    for (i = 0; i < 16; i++)
        r.v[i] = (uint32_t)acc[i];
    fe_cond_sub_p(&r);
    fe_cond_sub_p(&r);
    *out = r;
    secure_zero(acc, sizeof(acc));
}

static void fe_cswap(fe *a, fe *b, uint32_t swap)
{
    uint32_t mask = 0u - swap;
    int i;
    for (i = 0; i < 16; i++) {
        uint32_t t = mask & (a->v[i] ^ b->v[i]);
        a->v[i] ^= t;
        b->v[i] ^= t;
    }
}

static void fe_inv(fe *out, const fe *a)
{
    /* a^(p-2) by square-and-multiply; the exponent is public. */
    static const uint32_t exp_limbs[16] = {
        0xffeb, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff,
        0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0x7fff
    };
    fe r;
    int i, bit;

    for (i = 0; i < 16; i++)
        r.v[i] = 0;
    r.v[0] = 1;
    for (bit = 254; bit >= 0; bit--) {
        fe_mul(&r, &r, &r);
        if ((exp_limbs[bit / 16] >> (bit % 16)) & 1)
            fe_mul(&r, &r, a);
    }
    *out = r;
}

static void fe_from_bytes(fe *out, const uint8_t in[32])
{
    int i;
    for (i = 0; i < 16; i++)
        out->v[i] = (uint32_t)in[2 * i] | ((uint32_t)in[2 * i + 1] << 8);
    out->v[15] &= 0x7fff; /* mask the top bit, per RFC 7748 */
}

static void fe_to_bytes(uint8_t out[32], const fe *a)
{
    int i;
    for (i = 0; i < 16; i++) {
        out[2 * i] = (uint8_t)a->v[i];
        out[2 * i + 1] = (uint8_t)(a->v[i] >> 8);
    }
}

int wgint_x25519(uint8_t out[32], const uint8_t scalar[32],
                 const uint8_t u_coordinate[32])
{
    uint8_t k[32];
    fe x1, x2, z2, x3, z3;
    uint32_t swap = 0;
    int i, bit;
    uint8_t any = 0;

    memcpy(k, scalar, 32);
    k[0] &= 248;
    k[31] &= 127;
    k[31] |= 64;

    fe_from_bytes(&x1, u_coordinate);
    x3 = x1;
    for (i = 0; i < 16; i++) {
        x2.v[i] = 0;
        z2.v[i] = 0;
        z3.v[i] = 0;
    }
    x2.v[0] = 1;
    z3.v[0] = 1;

    for (bit = 254; bit >= 0; bit--) {
        uint32_t kbit = (k[bit / 8] >> (bit % 8)) & 1;
        fe a, aa, b, bb, e, c, d, da, cb, t;
        static const fe a24 = { { 121665 & 0xffff, 121665 >> 16,
                                   0, 0, 0, 0, 0, 0,
                                   0, 0, 0, 0, 0, 0, 0, 0 } };

        swap ^= kbit;
        fe_cswap(&x2, &x3, swap);
        fe_cswap(&z2, &z3, swap);
        swap = kbit;

        fe_add(&a, &x2, &z2);          /* A  = x2 + z2          */
        fe_mul(&aa, &a, &a);           /* AA = A^2              */
        fe_sub(&b, &x2, &z2);          /* B  = x2 - z2          */
        fe_mul(&bb, &b, &b);           /* BB = B^2              */
        fe_sub(&e, &aa, &bb);          /* E  = AA - BB          */
        fe_add(&c, &x3, &z3);          /* C  = x3 + z3          */
        fe_sub(&d, &x3, &z3);          /* D  = x3 - z3          */
        fe_mul(&da, &d, &a);           /* DA = D * A            */
        fe_mul(&cb, &c, &b);           /* CB = C * B            */
        fe_add(&t, &da, &cb);
        fe_mul(&x3, &t, &t);           /* x3 = (DA + CB)^2      */
        fe_sub(&t, &da, &cb);
        fe_mul(&t, &t, &t);
        fe_mul(&z3, &x1, &t);          /* z3 = x1 * (DA - CB)^2 */
        fe_mul(&x2, &aa, &bb);         /* x2 = AA * BB          */
        fe_mul(&t, &a24, &e);
        fe_add(&t, &aa, &t);
        fe_mul(&z2, &e, &t);           /* z2 = E * (AA + a24*E) */
    }
    fe_cswap(&x2, &x3, swap);
    fe_cswap(&z2, &z3, swap);

    fe_inv(&z2, &z2);
    fe_mul(&x2, &x2, &z2);
    fe_to_bytes(out, &x2);

    for (i = 0; i < 32; i++)
        any |= out[i];
    secure_zero(k, sizeof(k));
    return any == 0 ? -1 : 0;
}

void wg_public_key(const uint8_t private_key[WG_KEY_LEN],
                   uint8_t public_key_out[WG_KEY_LEN])
{
    static const uint8_t basepoint[32] = { 9 };
    (void)wgint_x25519(public_key_out, private_key, basepoint);
}

/* ------------------------------------------------------------------ */
/* WireGuard responder protocol                                        */
/* ------------------------------------------------------------------ */

static const char wg_construction[] =
    "Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s";          /* 37 bytes */
static const char wg_identifier[] =
    "WireGuard v1 zx2c4 Jason@zx2c4.com";             /* 34 bytes */
static const char wg_label_mac1[] = "mac1----";       /* 8 bytes  */

#define WG_MSG_INITIATION 1u
#define WG_MSG_RESPONSE   2u
#define WG_MSG_TRANSPORT  4u

/* 2^64 - 2^13 - 1 */
#define WG_REJECT_AFTER_MESSAGES (UINT64_MAX - 8192u)

static void aead_with_counter(uint8_t *out, const uint8_t key[32],
                              uint64_t counter, const uint8_t *ad,
                              size_t ad_len, const uint8_t *plaintext,
                              size_t plaintext_len)
{
    uint8_t nonce[12];
    memset(nonce, 0, 4);
    store64_le(nonce + 4, counter);
    wgint_aead_encrypt(out, key, nonce, ad, ad_len, plaintext,
                       plaintext_len);
}

static int aead_open_with_counter(uint8_t *out, const uint8_t key[32],
                                  uint64_t counter, const uint8_t *ad,
                                  size_t ad_len,
                                  const uint8_t *ciphertext_and_tag,
                                  size_t total_len)
{
    uint8_t nonce[12];
    memset(nonce, 0, 4);
    store64_le(nonce + 4, counter);
    return wgint_aead_decrypt(out, key, nonce, ad, ad_len,
                              ciphertext_and_tag, total_len);
}

/* mac1 = keyed-BLAKE2s-128(key = Hash(label_mac1 || recipient_static),
 *                          message = datagram bytes before mac1) */
static void compute_mac1(uint8_t mac1_out[16],
                         const uint8_t recipient_static_public[32],
                         const uint8_t *message, size_t message_len)
{
    uint8_t mac_key[32];
    hash2(mac_key, (const uint8_t *)wg_label_mac1, 8,
          recipient_static_public, 32);
    wgint_blake2s_mac16(mac1_out, mac_key, message, message_len);
    secure_zero(mac_key, sizeof(mac_key));
}

static void session_clear(wg_session *s)
{
    secure_zero(s, sizeof(*s));
}

/* ---- replay window ------------------------------------------------- */

static int replay_check(const wg_session *s, uint64_t counter)
{
    uint64_t diff;
    if (!s->recv_seen)
        return 0;
    if (counter > s->recv_highest)
        return 0;
    diff = s->recv_highest - counter;
    if (diff >= WG_REPLAY_WINDOW_BITS)
        return -1; /* too old */
    if (s->replay_bitmap[diff / 8] & (uint8_t)(1u << (diff % 8)))
        return -1; /* duplicate */
    return 0;
}

static void replay_mark(wg_session *s, uint64_t counter)
{
    if (!s->recv_seen) {
        memset(s->replay_bitmap, 0, sizeof(s->replay_bitmap));
        s->replay_bitmap[0] = 1;
        s->recv_highest = counter;
        s->recv_seen = 1;
        return;
    }
    if (counter > s->recv_highest) {
        uint64_t shift = counter - s->recv_highest;
        if (shift >= WG_REPLAY_WINDOW_BITS) {
            memset(s->replay_bitmap, 0, sizeof(s->replay_bitmap));
        } else {
            size_t byte_shift = (size_t)(shift / 8);
            unsigned bit_shift = (unsigned)(shift % 8);
            size_t i;
            /* bit i (counter = highest - i) moves to bit i + shift */
            for (i = sizeof(s->replay_bitmap); i-- > 0; ) {
                uint8_t v = 0;
                if (i >= byte_shift) {
                    v = (uint8_t)(s->replay_bitmap[i - byte_shift]
                                  << bit_shift);
                    if (bit_shift != 0 && i - byte_shift > 0)
                        v |= (uint8_t)(s->replay_bitmap[i - byte_shift - 1]
                                       >> (8 - bit_shift));
                }
                s->replay_bitmap[i] = v;
            }
        }
        s->recv_highest = counter;
        s->replay_bitmap[0] |= 1;
    } else {
        uint64_t diff = s->recv_highest - counter;
        s->replay_bitmap[diff / 8] |= (uint8_t)(1u << (diff % 8));
    }
}

/* ---- public API ----------------------------------------------------- */

int wg_responder_init(wg_responder *r,
                      const uint8_t responder_private_key[WG_KEY_LEN],
                      const uint8_t expected_client_public_key[WG_KEY_LEN],
                      wg_rng_fn rng, void *rng_ctx)
{
    uint8_t any_private = 0, any_client = 0;
    int i;

    if (!r || !responder_private_key || !expected_client_public_key)
        return WG_ERR_ARGUMENT;
    for (i = 0; i < WG_KEY_LEN; i++) {
        any_private |= responder_private_key[i];
        any_client |= expected_client_public_key[i];
    }
    if (any_private == 0 || any_client == 0)
        return WG_ERR_ARGUMENT;

    secure_zero(r, sizeof(*r));
    memcpy(r->static_private, responder_private_key, WG_KEY_LEN);
    memcpy(r->expected_client_public, expected_client_public_key,
           WG_KEY_LEN);
    wg_public_key(r->static_private, r->static_public);
    r->rng = rng;
    r->rng_ctx = rng_ctx;
    return WG_OK;
}

void wg_responder_wipe(wg_responder *r)
{
    if (r)
        secure_zero(r, sizeof(*r));
}

const uint8_t *wg_responder_public_key(const wg_responder *r)
{
    return r ? r->static_public : NULL;
}

int wg_responder_has_session(const wg_responder *r)
{
    return r && (r->current.valid || r->next.valid);
}

/* ---- handshake initiation -> response ------------------------------- */

static int process_initiation(wg_responder *r, const uint8_t *input,
                              uint8_t *output, size_t output_cap,
                              size_t *output_len, wg_event *event_out)
{
    const uint8_t *sender_index = input + 4;
    const uint8_t *initiator_ephemeral = input + 8;
    const uint8_t *encrypted_static = input + 40;
    const uint8_t *encrypted_timestamp = input + 88;
    uint8_t chaining[32], hash[32], key[32], dh[32];
    uint8_t initiator_static[32], timestamp[12];
    uint8_t mac1[16];
    int result = WG_OK;

    *output_len = 0;
    *event_out = WG_EVENT_DROP;

    if (output_cap < WG_HANDSHAKE_RESP_LEN)
        return WG_ERR_BUFFER;
    if (load32_le(sender_index) == 0)
        return WG_OK; /* drop */

    /* mac1 first: cheap rejection of unauthenticated garbage */
    compute_mac1(mac1, r->static_public, input, 116);
    if (!ct_equal(mac1, input + 116, 16))
        return WG_OK; /* drop; mac2 (input + 132) is ignored */

    /* Noise IKpsk2, responder side.  C = chaining key, H = hash. */
    wgint_blake2s(chaining, NULL, 0, (const uint8_t *)wg_construction,
                  sizeof(wg_construction) - 1);
    hash2(hash, chaining, 32, (const uint8_t *)wg_identifier,
          sizeof(wg_identifier) - 1);
    hash2(hash, hash, 32, r->static_public, 32);       /* pre-message */

    kdf(1, chaining, initiator_ephemeral, 32, chaining, NULL, NULL);
    hash2(hash, hash, 32, initiator_ephemeral, 32);    /* e */

    if (wgint_x25519(dh, r->static_private, initiator_ephemeral) != 0)
        goto drop;
    kdf(2, chaining, dh, 32, chaining, key, NULL);     /* es */
    if (aead_open_with_counter(initiator_static, key, 0, hash, 32,
                               encrypted_static, 48) != 0)
        goto drop;
    hash2(hash, hash, 32, encrypted_static, 48);

    if (!ct_equal(initiator_static, r->expected_client_public, 32))
        goto drop;

    if (wgint_x25519(dh, r->static_private, initiator_static) != 0)
        goto drop;
    kdf(2, chaining, dh, 32, chaining, key, NULL);     /* ss */
    if (aead_open_with_counter(timestamp, key, 0, hash, 32,
                               encrypted_timestamp, 28) != 0)
        goto drop;
    hash2(hash, hash, 32, encrypted_timestamp, 28);

    /* TAI64N timestamps compare lexicographically; must strictly
     * increase across accepted initiations from this client. */
    if (r->have_timestamp && memcmp(timestamp, r->last_timestamp, 12) <= 0)
        goto drop;

    /* Initiation is authentic.  Build the response; only mutate
     * responder state once everything below has succeeded. */
    {
        uint8_t ephemeral_private[32], ephemeral_public[32];
        uint8_t random_bytes[36];
        uint8_t tau[32], encrypted_empty[16];
        uint8_t recv_key[32], send_key[32];
        static const uint8_t zero_psk[32] = { 0 };
        uint32_t local_index = 0;
        int attempt;

        if (!r->rng) {
            result = WG_ERR_RNG;
            goto out;
        }
        for (attempt = 0; attempt < 8; attempt++) {
            if (r->rng(r->rng_ctx, random_bytes, sizeof(random_bytes)) != 0) {
                secure_zero(random_bytes, sizeof(random_bytes));
                result = WG_ERR_RNG;
                goto out;
            }
            memcpy(ephemeral_private, random_bytes, 32);
            local_index = load32_le(random_bytes + 32);
            if (local_index != 0 &&
                local_index != r->previous.local_index &&
                local_index != r->current.local_index &&
                local_index != r->next.local_index)
                break;
            local_index = 0;
        }
        secure_zero(random_bytes, sizeof(random_bytes));
        if (local_index == 0) {
            secure_zero(ephemeral_private, sizeof(ephemeral_private));
            result = WG_ERR_RNG;
            goto out;
        }
        wg_public_key(ephemeral_private, ephemeral_public);

        kdf(1, chaining, ephemeral_public, 32, chaining, NULL, NULL);
        hash2(hash, hash, 32, ephemeral_public, 32);   /* e */

        if (wgint_x25519(dh, ephemeral_private, initiator_ephemeral) != 0)
            goto drop_ephemeral;
        kdf(1, chaining, dh, 32, chaining, NULL, NULL); /* ee */

        if (wgint_x25519(dh, ephemeral_private, initiator_static) != 0)
            goto drop_ephemeral;
        kdf(1, chaining, dh, 32, chaining, NULL, NULL); /* se */

        kdf(3, chaining, zero_psk, 32, chaining, tau, key); /* psk */
        hash2(hash, hash, 32, tau, 32);
        aead_with_counter(encrypted_empty, key, 0, hash, 32, NULL, 0);
        hash2(hash, hash, 32, encrypted_empty, 16);

        /* First output keys initiator->responder traffic. */
        kdf(2, chaining, NULL, 0, recv_key, send_key, NULL);

        memset(output, 0, WG_HANDSHAKE_RESP_LEN);
        store32_le(output, WG_MSG_RESPONSE);
        store32_le(output + 4, local_index);
        store32_le(output + 8, load32_le(sender_index));
        memcpy(output + 12, ephemeral_public, 32);
        memcpy(output + 44, encrypted_empty, 16);
        compute_mac1(output + 60, initiator_static, output, 60);
        /* mac2 stays zero: we never issue cookies. */

        /* Install as "next".  An unconfirmed earlier "next" is kept as
         * "previous" in case the client did receive that response. */
        if (r->next.valid) {
            session_clear(&r->previous);
            r->previous = r->next;
        }
        session_clear(&r->next);
        r->next.valid = 1;
        r->next.local_index = local_index;
        r->next.remote_index = load32_le(sender_index);
        memcpy(r->next.send_key, send_key, 32);
        memcpy(r->next.recv_key, recv_key, 32);

        memcpy(r->last_timestamp, timestamp, 12);
        r->have_timestamp = 1;

        *output_len = WG_HANDSHAKE_RESP_LEN;
        *event_out = WG_EVENT_HANDSHAKE;
        secure_zero(ephemeral_private, sizeof(ephemeral_private));
        secure_zero(tau, sizeof(tau));
        secure_zero(recv_key, sizeof(recv_key));
        secure_zero(send_key, sizeof(send_key));
        goto out;

    drop_ephemeral:
        secure_zero(ephemeral_private, sizeof(ephemeral_private));
        goto drop;
    }

drop:
    *output_len = 0;
    *event_out = WG_EVENT_DROP;
out:
    secure_zero(chaining, sizeof(chaining));
    secure_zero(hash, sizeof(hash));
    secure_zero(key, sizeof(key));
    secure_zero(dh, sizeof(dh));
    return result;
}


/* ---- our own handshake ------------------------------------------------
 * When transport data arrives under a session index we do not have, the
 * client still holds keys from a previous run of this app (it kept the
 * tunnel up while we relaunched).  Dropping those packets silently leaves
 * the client sending under dead keys until its rekey timer fires minutes
 * later, so every connection to 10.7.0.1 hangs meanwhile.  Instead start
 * a handshake ourselves, as SideInstaller's responder does: the client
 * answers, both sides derive fresh keys, and its queued packets flow. */

static int64_t monotonic_seconds(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (int64_t)ts.tv_sec;
}

static void tai64n_now(uint8_t stamp[12])
{
    struct timespec ts;
    uint64_t seconds = 0x400000000000000aULL;
    uint32_t nanos = 0;
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
        seconds += (uint64_t)ts.tv_sec;
        nanos = (uint32_t)ts.tv_nsec;
    }
    store64_be(stamp, seconds);
    store32_be(stamp + 8, nanos);
}

static int start_initiation(wg_responder *r, uint8_t *output,
                            size_t output_cap, size_t *output_len,
                            wg_event *event_out)
{
    uint8_t chaining[32], hash[32], key[32], dh[32];
    uint8_t ephemeral_private[32], ephemeral_public[32];
    uint8_t sealed_static[48], sealed_timestamp[28], timestamp[12];
    uint8_t random_bytes[36];
    uint32_t local_index = 0;
    int attempt;

    *output_len = 0;
    *event_out = WG_EVENT_DROP;
    if (output_cap < WG_HANDSHAKE_INIT_LEN)
        return WG_OK; /* cannot answer; drop like before */
    if (r->pending_valid &&
        monotonic_seconds() - r->pending_sent < 2)
        return WG_OK; /* one attempt every two seconds is plenty */
    if (!r->rng)
        return WG_ERR_RNG;
    for (attempt = 0; attempt < 8; attempt++) {
        if (r->rng(r->rng_ctx, random_bytes, sizeof(random_bytes)) != 0) {
            secure_zero(random_bytes, sizeof(random_bytes));
            return WG_ERR_RNG;
        }
        memcpy(ephemeral_private, random_bytes, 32);
        local_index = load32_le(random_bytes + 32);
        if (local_index != 0 &&
            local_index != r->previous.local_index &&
            local_index != r->current.local_index &&
            local_index != r->next.local_index &&
            local_index != r->pending_index)
            break;
        local_index = 0;
    }
    secure_zero(random_bytes, sizeof(random_bytes));
    if (local_index == 0) {
        secure_zero(ephemeral_private, sizeof(ephemeral_private));
        return WG_ERR_RNG;
    }
    wg_public_key(ephemeral_private, ephemeral_public);

    wgint_blake2s(chaining, NULL, 0, (const uint8_t *)wg_construction,
                  sizeof(wg_construction) - 1);
    hash2(hash, chaining, 32, (const uint8_t *)wg_identifier,
          sizeof(wg_identifier) - 1);
    hash2(hash, hash, 32, r->expected_client_public, 32); /* pre-message */

    kdf(1, chaining, ephemeral_public, 32, chaining, NULL, NULL);
    hash2(hash, hash, 32, ephemeral_public, 32);          /* e */

    if (wgint_x25519(dh, ephemeral_private, r->expected_client_public) != 0)
        goto drop;
    kdf(2, chaining, dh, 32, chaining, key, NULL);        /* es */
    aead_with_counter(sealed_static, key, 0, hash, 32,
                      r->static_public, 32);
    hash2(hash, hash, 32, sealed_static, 48);

    if (wgint_x25519(dh, r->static_private, r->expected_client_public) != 0)
        goto drop;
    kdf(2, chaining, dh, 32, chaining, key, NULL);        /* ss */
    tai64n_now(timestamp);
    aead_with_counter(sealed_timestamp, key, 0, hash, 32, timestamp, 12);
    hash2(hash, hash, 32, sealed_timestamp, 28);

    memset(output, 0, WG_HANDSHAKE_INIT_LEN);
    store32_le(output, WG_MSG_INITIATION);
    store32_le(output + 4, local_index);
    memcpy(output + 8, ephemeral_public, 32);
    memcpy(output + 40, sealed_static, 48);
    memcpy(output + 88, sealed_timestamp, 28);
    compute_mac1(output + 116, r->expected_client_public, output, 116);
    /* mac2 stays zero: we never issue cookies. */

    r->pending_valid = 1;
    r->pending_index = local_index;
    memcpy(r->pending_chaining, chaining, 32);
    memcpy(r->pending_hash, hash, 32);
    memcpy(r->pending_ephemeral_private, ephemeral_private, 32);
    r->pending_sent = monotonic_seconds();

    *output_len = WG_HANDSHAKE_INIT_LEN;
    *event_out = WG_EVENT_HANDSHAKE;
drop:
    secure_zero(chaining, sizeof(chaining));
    secure_zero(hash, sizeof(hash));
    secure_zero(key, sizeof(key));
    secure_zero(dh, sizeof(dh));
    secure_zero(ephemeral_private, sizeof(ephemeral_private));
    return WG_OK;
}

/* The client's answer to our initiation: derive the session and confirm
 * it with an empty keepalive, which the caller sends from output. */
static int process_response(wg_responder *r, const uint8_t *input,
                            uint8_t *output, size_t output_cap,
                            size_t *output_len, wg_event *event_out)
{
    const uint8_t *responder_ephemeral = input + 12;
    uint8_t chaining[32], hash[32], key[32], dh[32], tau[32];
    uint8_t empty[16], mac1[16], send_key[32], recv_key[32];
    static const uint8_t zero_psk[32] = { 0 };
    int result = WG_OK;

    *output_len = 0;
    *event_out = WG_EVENT_DROP;
    if (!r->pending_valid)
        return WG_OK;
    if (load32_le(input + 8) != r->pending_index)
        return WG_OK;
    compute_mac1(mac1, r->static_public, input, 60);
    if (!ct_equal(mac1, input + 60, 16))
        return WG_OK;

    memcpy(chaining, r->pending_chaining, 32);
    memcpy(hash, r->pending_hash, 32);

    kdf(1, chaining, responder_ephemeral, 32, chaining, NULL, NULL);
    hash2(hash, hash, 32, responder_ephemeral, 32);       /* e */

    if (wgint_x25519(dh, r->pending_ephemeral_private,
                     responder_ephemeral) != 0)
        goto drop;
    kdf(1, chaining, dh, 32, chaining, NULL, NULL);       /* ee */

    if (wgint_x25519(dh, r->static_private, responder_ephemeral) != 0)
        goto drop;
    kdf(1, chaining, dh, 32, chaining, NULL, NULL);       /* se */

    kdf(3, chaining, zero_psk, 32, chaining, tau, key);   /* psk */
    hash2(hash, hash, 32, tau, 32);
    if (aead_open_with_counter(empty, key, 0, hash, 32,
                               input + 44, 16) != 0)
        goto drop;

    /* First output keys initiator->responder traffic: that is us now. */
    kdf(2, chaining, NULL, 0, send_key, recv_key, NULL);

    session_clear(&r->previous);
    r->previous = r->current;
    session_clear(&r->current);
    r->current.valid = 1;
    r->current.local_index = r->pending_index;
    r->current.remote_index = load32_le(input + 4);
    memcpy(r->current.send_key, send_key, 32);
    memcpy(r->current.recv_key, recv_key, 32);
    r->pending_valid = 0;
    secure_zero(r->pending_ephemeral_private, 32);
    secure_zero(r->pending_chaining, 32);
    secure_zero(r->pending_hash, 32);

    /* Confirm the session so the client starts using it at once. */
    result = wg_responder_encrypt_packet(r, NULL, 0, output, output_cap,
                                         output_len);
    if (result == WG_OK && *output_len > 0)
        *event_out = WG_EVENT_HANDSHAKE;
drop:
    secure_zero(chaining, sizeof(chaining));
    secure_zero(hash, sizeof(hash));
    secure_zero(key, sizeof(key));
    secure_zero(dh, sizeof(dh));
    secure_zero(tau, sizeof(tau));
    secure_zero(send_key, sizeof(send_key));
    secure_zero(recv_key, sizeof(recv_key));
    return result;
}

/* ---- transport data -------------------------------------------------- */

static int process_transport(wg_responder *r, const uint8_t *input,
                             size_t input_len, uint8_t *output,
                             size_t output_cap, size_t *output_len,
                             uint8_t *plaintext,
                             size_t plaintext_cap, size_t *plaintext_len,
                             wg_event *event_out)
{
    uint32_t receiver_index = load32_le(input + 4);
    uint64_t counter = load64_le(input + 8);
    size_t payload_len = input_len - WG_TRANSPORT_HDR_LEN - WG_TAG_LEN;
    wg_session *session = NULL;
    int is_next = 0;

    *plaintext_len = 0;
    *event_out = WG_EVENT_DROP;

    if (counter >= WG_REJECT_AFTER_MESSAGES)
        return WG_OK;
    if (r->next.valid && receiver_index == r->next.local_index) {
        session = &r->next;
        is_next = 1;
    } else if (r->current.valid &&
               receiver_index == r->current.local_index) {
        session = &r->current;
    } else if (r->previous.valid &&
               receiver_index == r->previous.local_index) {
        session = &r->previous;
    }
    if (!session) {
        /* Keys from a previous run of this app: start a handshake of our
         * own instead of dropping packets until the client's rekey. */
        return start_initiation(r, output, output_cap, output_len,
                                event_out);
    }
    if (plaintext_cap < payload_len)
        return WG_ERR_BUFFER;
    if (payload_len > 0 && !plaintext)
        return WG_ERR_ARGUMENT;
    if (replay_check(session, counter) != 0)
        return WG_OK;
    if (aead_open_with_counter(plaintext, session->recv_key, counter,
                               NULL, 0, input + WG_TRANSPORT_HDR_LEN,
                               payload_len + WG_TAG_LEN) != 0)
        return WG_OK; /* unauthenticated: do not mark replay window */

    replay_mark(session, counter);
    if (is_next) {
        /* Client confirmed the new session: promote it. */
        session_clear(&r->previous);
        r->previous = r->current;
        r->current = r->next;
        session_clear(&r->next);
    }
    *plaintext_len = payload_len;
    *event_out = payload_len == 0 ? WG_EVENT_KEEPALIVE : WG_EVENT_DATA;
    return WG_OK;
}

int wg_responder_process_datagram(wg_responder *r,
                                  const uint8_t *input, size_t input_len,
                                  uint8_t *output, size_t output_cap,
                                  size_t *output_len,
                                  uint8_t *plaintext, size_t plaintext_cap,
                                  size_t *plaintext_len,
                                  wg_event *event_out)
{
    uint32_t type;

    if (!r || !input || !output_len || !plaintext_len || !event_out)
        return WG_ERR_ARGUMENT;
    *output_len = 0;
    *plaintext_len = 0;
    *event_out = WG_EVENT_DROP;
    if (input_len < 4)
        return WG_OK;

    type = load32_le(input);
    if (type == WG_MSG_INITIATION) {
        if (input_len != WG_HANDSHAKE_INIT_LEN)
            return WG_OK;
        if (!output)
            return WG_ERR_ARGUMENT;
        return process_initiation(r, input, output, output_cap,
                                  output_len, event_out);
    }
    if (type == WG_MSG_RESPONSE) {
        if (input_len != WG_HANDSHAKE_RESP_LEN || !output)
            return WG_OK;
        return process_response(r, input, output, output_cap, output_len,
                                event_out);
    }
    if (type == WG_MSG_TRANSPORT) {
        if (input_len < WG_TRANSPORT_HDR_LEN + WG_TAG_LEN)
            return WG_OK;
        return process_transport(r, input, input_len, output, output_cap,
                                 output_len, plaintext,
                                 plaintext_cap, plaintext_len, event_out);
    }
    return WG_OK; /* unknown type: drop */
}

int wg_responder_encrypt_packet(wg_responder *r,
                                const uint8_t *plaintext,
                                size_t plaintext_len,
                                uint8_t *output, size_t output_cap,
                                size_t *output_len)
{
    wg_session *session;
    /* Transport plaintext is padded to a multiple of 16 bytes. */
    size_t padded_len = (plaintext_len + 15) & ~(size_t)15;
    size_t total = WG_TRANSPORT_HDR_LEN + padded_len + WG_TAG_LEN;

    if (!r || !output || !output_len || (plaintext_len > 0 && !plaintext) ||
        plaintext_len > (size_t)-1 - WG_TRANSPORT_HDR_LEN - WG_TAG_LEN)
        return WG_ERR_ARGUMENT;
    *output_len = 0;
    session = r->current.valid ? &r->current
                               : (r->next.valid ? &r->next : NULL);
    if (!session)
        return WG_ERR_NO_SESSION;
    if (session->send_counter >= WG_REJECT_AFTER_MESSAGES)
        return WG_ERR_COUNTER;
    if (output_cap < total)
        return WG_ERR_BUFFER;

    store32_le(output, WG_MSG_TRANSPORT);
    store32_le(output + 4, session->remote_index);
    store64_le(output + 8, session->send_counter);
    if (padded_len == plaintext_len) {
        aead_with_counter(output + WG_TRANSPORT_HDR_LEN, session->send_key,
                          session->send_counter, NULL, 0, plaintext,
                          plaintext_len);
    } else {
        /* Encrypt in place over a zero-padded copy in the output buffer:
         * stage the plaintext, zero the pad, then seal over itself. */
        uint8_t *stage = output + WG_TRANSPORT_HDR_LEN;
        if (plaintext_len > 0)
            memcpy(stage, plaintext, plaintext_len);
        memset(stage + plaintext_len, 0, padded_len - plaintext_len);
        aead_with_counter(stage, session->send_key, session->send_counter,
                          NULL, 0, stage, padded_len);
    }
    session->send_counter++;
    *output_len = total;
    return WG_OK;
}
