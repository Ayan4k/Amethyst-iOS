/*
 * wg_loopback_internal.h - primitive declarations exposed only so the
 * local test program can check them against published test vectors.
 * Application code should include wg_loopback.h only.
 */
#ifndef WG_LOOPBACK_INTERNAL_H
#define WG_LOOPBACK_INTERNAL_H

#include <stddef.h>
#include <stdint.h>

/* BLAKE2s with 32-byte output; key may be NULL when key_len is 0. */
void wgint_blake2s(uint8_t out[32], const uint8_t *key, size_t key_len,
                   const uint8_t *data, size_t data_len);
/* Keyed BLAKE2s MAC with 16-byte output (WireGuard mac1/mac2). */
void wgint_blake2s_mac16(uint8_t out[16], const uint8_t key[32],
                         const uint8_t *data, size_t data_len);
/* HMAC-BLAKE2s, 32-byte output, two-part message (second part may be NULL). */
void wgint_hmac_blake2s(uint8_t out[32], const uint8_t *key, size_t key_len,
                        const uint8_t *data1, size_t len1,
                        const uint8_t *data2, size_t len2);

/* X25519.  Returns 0 on success, -1 if the result is the all-zero value
 * (small-order peer public key), which callers must reject. */
int wgint_x25519(uint8_t out[32], const uint8_t scalar[32],
                 const uint8_t u_coordinate[32]);

/* ChaCha20-Poly1305 AEAD (IETF, 12-byte nonce).  Ciphertext output is
 * plaintext_len bytes followed by the 16-byte tag.  Buffers may overlap
 * exactly (in-place operation). */
void wgint_aead_encrypt(uint8_t *out, const uint8_t key[32],
                        const uint8_t nonce[12],
                        const uint8_t *ad, size_t ad_len,
                        const uint8_t *plaintext, size_t plaintext_len);
/* Returns 0 on success; on tag mismatch returns -1 and writes nothing. */
int wgint_aead_decrypt(uint8_t *out, const uint8_t key[32],
                       const uint8_t nonce[12],
                       const uint8_t *ad, size_t ad_len,
                       const uint8_t *ciphertext_and_tag, size_t total_len);

#endif /* WG_LOOPBACK_INTERNAL_H */
