/*
 * wg_loopback.h - minimal WireGuard responder crypto core for Amethyst iOS.
 *
 * Original implementation written for this project from the WireGuard
 * protocol description (Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s, zero PSK).
 * Plain C99, no external dependencies, no dynamic allocation.
 *
 * The responder is configured with its own static private key and the one
 * expected client (initiator) static public key.  It validates handshake
 * initiations (mac1, encrypted static key, TAI64N timestamp replay check),
 * produces handshake responses, and encrypts/decrypts transport data with
 * per-session counters and a 2048-packet replay window.
 *
 * Session handling:
 *   - "next"     : freshly handshaked session, not yet confirmed by an
 *                  authenticated transport packet from the client.
 *   - "current"  : session used for encrypt_packet() once confirmed.
 *   - "previous" : the session that was current before the last promotion;
 *                  still accepted for decryption (rekey grace), never used
 *                  for encryption.
 * encrypt_packet() uses "current" if present, otherwise "next" (so a
 * responder can send first right after the very first handshake).  A valid
 * transport packet (data or keepalive) arriving on "next" promotes it to
 * "current" and demotes the old "current" to "previous".
 *
 * There are no timers in this core: rekey-after-time / reject-after-time
 * policy, handshake rate limiting, and cookie (mac2) issuance under load
 * are the caller's responsibility.  mac2 in received initiations is ignored,
 * as a responder that never issues cookies may do.
 *
 * Not thread-safe: serialize calls per wg_responder (e.g. one UDP socket
 * queue in the app).
 */
#ifndef WG_LOOPBACK_H
#define WG_LOOPBACK_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WG_KEY_LEN            32
#define WG_HANDSHAKE_INIT_LEN 148
#define WG_HANDSHAKE_RESP_LEN 92
#define WG_TRANSPORT_HDR_LEN  16 /* type(4) + receiver index(4) + counter(8) */
#define WG_TAG_LEN            16
#define WG_REPLAY_WINDOW_BITS 2048

/* Randomness source: fill buf with len cryptographically random bytes.
 * Return 0 on success.  On iOS a one-line wrapper around arc4random_buf()
 * is sufficient.  Required for handshake responses (ephemeral key and
 * session index); may be NULL only if handshakes are never processed. */
typedef int (*wg_rng_fn)(void *ctx, uint8_t *buf, size_t len);

typedef enum {
    WG_EVENT_DROP = 0,        /* invalid / unauthenticated / replay: ignore */
    WG_EVENT_HANDSHAKE,       /* output holds a datagram to send: a 92-byte
                               response, a 148-byte initiation of our own
                               (unknown-session data), or a keepalive
                               confirming our initiation                 */
    WG_EVENT_DATA,            /* plaintext holds a decrypted packet          */
    WG_EVENT_KEEPALIVE        /* authenticated empty packet, plaintext len 0 */
} wg_event;

typedef enum {
    WG_OK = 0,
    WG_ERR_ARGUMENT = -1,     /* NULL pointer / bad length                   */
    WG_ERR_BUFFER = -2,       /* output or plaintext buffer too small        */
    WG_ERR_NO_SESSION = -3,   /* encrypt_packet before any handshake         */
    WG_ERR_RNG = -4,          /* randomness callback missing or failed       */
    WG_ERR_COUNTER = -5       /* send counter exhausted; rekey required      */
} wg_status;

/* ---- state (fields are private; allocate it however you like) ---------- */

typedef struct {
    int      valid;
    uint32_t local_index;     /* index the client puts in packets to us    */
    uint32_t remote_index;    /* index we put in packets to the client     */
    uint8_t  send_key[WG_KEY_LEN];
    uint8_t  recv_key[WG_KEY_LEN];
    uint64_t send_counter;
    uint64_t recv_highest;
    int      recv_seen;
    uint8_t  replay_bitmap[WG_REPLAY_WINDOW_BITS / 8];
} wg_session;

typedef struct {
    uint8_t  static_private[WG_KEY_LEN];
    uint8_t  static_public[WG_KEY_LEN];
    uint8_t  expected_client_public[WG_KEY_LEN];
    uint8_t  last_timestamp[12];
    int      have_timestamp;
    wg_rng_fn rng;
    void     *rng_ctx;
    wg_session previous;
    wg_session current;
    wg_session next;
    /* Our own handshake, started when transport data arrives under a
     * session we do not have (the app relaunched while WireGuard kept
     * its session): without it the client keeps sending under keys we
     * dropped and only re-handshakes minutes later, so connections to
     * 10.7.0.1 hang.  SideInstaller's em_proxy-style responder does the
     * same.  pending_sent is CLOCK_MONOTONIC seconds, for rate limiting. */
    int      pending_valid;
    uint32_t pending_index;
    uint8_t  pending_chaining[WG_KEY_LEN];
    uint8_t  pending_hash[WG_KEY_LEN];
    uint8_t  pending_ephemeral_private[WG_KEY_LEN];
    int64_t  pending_sent;
} wg_responder;

/* ---- API ---------------------------------------------------------------- */

/* Derive the X25519 public key for a 32-byte private key.  Useful to
 * configure the client after generating a responder private key with the
 * platform CSPRNG.  The private key need not be pre-clamped. */
void wg_public_key(const uint8_t private_key[WG_KEY_LEN],
                   uint8_t public_key_out[WG_KEY_LEN]);

/* Initialise a responder.  Copies both keys.  Returns WG_OK or
 * WG_ERR_ARGUMENT. */
int wg_responder_init(wg_responder *r,
                      const uint8_t responder_private_key[WG_KEY_LEN],
                      const uint8_t expected_client_public_key[WG_KEY_LEN],
                      wg_rng_fn rng, void *rng_ctx);

/* Zeroize all key material and sessions in the state. */
void wg_responder_wipe(wg_responder *r);

/* The responder's static public key (what the client is configured with). */
const uint8_t *wg_responder_public_key(const wg_responder *r);

/* Non-zero once a session exists that encrypt_packet() can use. */
int wg_responder_has_session(const wg_responder *r);

/*
 * Process one received UDP datagram.
 *
 *   input/input_len     the datagram as received
 *   output/output_cap   for WG_EVENT_HANDSHAKE: the response datagram to
 *                       send back; *output_len is set (92).  For other
 *                       events *output_len is set to 0.
 *   plaintext/plain_cap for WG_EVENT_DATA: the decrypted packet;
 *                       *plaintext_len is its length (0 for keepalive).
 *                       Must have room for input_len bytes to be safe
 *                       (plaintext is input_len - 32 for transport data).
 *   event_out           what happened; WG_EVENT_DROP means ignore the
 *                       datagram silently (do not reply).
 *
 * Unauthenticated, malformed, replayed, or wrong-peer datagrams yield
 * WG_OK with WG_EVENT_DROP.  A negative return is a caller error
 * (bad arguments, undersized buffer, RNG failure); on WG_ERR_BUFFER for a
 * data packet nothing is consumed, so the caller may retry with a bigger
 * buffer.  Note the handshake case consumes the initiation (timestamp
 * recorded, session installed) only after the response has been built;
 * if output_cap < 92 the initiation is not consumed.
 */
int wg_responder_process_datagram(wg_responder *r,
                                  const uint8_t *input, size_t input_len,
                                  uint8_t *output, size_t output_cap,
                                  size_t *output_len,
                                  uint8_t *plaintext, size_t plaintext_cap,
                                  size_t *plaintext_len,
                                  wg_event *event_out);

/*
 * Encrypt one packet (e.g. an IP packet, or length 0 for a keepalive) into
 * a transport datagram of plaintext_len + 32 bytes in output.
 * Returns WG_ERR_NO_SESSION before the first handshake and
 * WG_ERR_COUNTER when the send counter is exhausted (client must rekey;
 * in practice unreachable on loopback).
 */
int wg_responder_encrypt_packet(wg_responder *r,
                                const uint8_t *plaintext, size_t plaintext_len,
                                uint8_t *output, size_t output_cap,
                                size_t *output_len);

#ifdef __cplusplus
}
#endif

#endif /* WG_LOOPBACK_H */
