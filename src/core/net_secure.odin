package voidengine

// ============================================================================
// Packet security for the UDP transport (genre Phase 7, docs/ONLINE.md):
// a session key handshake, connect tokens, and authenticated encryption of
// every packet after the handshake. Odin's core:crypto only: X25519,
// HKDF-SHA256, HMAC-SHA256, ChaCha20-Poly1305. No third-party code.
//
//   Server: a static X25519 key pair (its public half is what clients pin)
//           and a token secret it shares with whoever issues connect tokens
//           (the lobby, net_lobby.odin).
//   Client: the server's public key plus a connect token.
//
// Handshake (inside net_udp's Connect / Accept):
//   Connect: client ephemeral public key + connect token.
//   Accept:  server ephemeral public key + a confirmation tag.
//   keys = HKDF(salt = c_eph | s_eph, ikm = DH(c_eph, s_eph) | DH(c_eph, s_static))
//          -> 32 bytes client->server, 32 bytes server->client.
//   Only the holder of the static private key derives the same keys, so a
//   client that gets a valid confirmation knows it reached the real server;
//   the server knows the client holds a token it (or its lobby) issued.
//
// Data packets: magic, kind, conn token (the session id), a 64-bit counter,
// then the old packet body sealed with ChaCha20-Poly1305 (16-byte tag); the
// counter and the cleartext header are the associated data. Nonce =
// direction (4 bytes) | counter (8). The receiver drops a packet whose tag
// fails, whose counter it has seen (a 64-packet sliding window) or is older
// than the window, and any packet for a session it does not know.
// ============================================================================

import "core:crypto"
import "core:crypto/chacha20"
import "core:crypto/chacha20poly1305"
import "core:crypto/hash"
import "core:crypto/hkdf"
import "core:crypto/hmac"
import "core:crypto/x25519"
import "core:time"

NET_KEY_SIZE :: 32
NET_TAG_SIZE :: 16
NET_SECURE_OVERHEAD :: 8 + NET_TAG_SIZE // counter + tag per data packet
NET_TOKEN_SIZE :: 8 + 8 + 8 + 16 // match id, client id, expiry, MAC
NET_REPLAY_WINDOW :: 64

// What the server keeps. `token_secret` signs connect tokens; `match_id` (0 =
// any) is the match / lobby the tokens must name.
Net_Secure_Server :: struct {
    static_priv:  [NET_KEY_SIZE]u8,
    static_pub:   [NET_KEY_SIZE]u8,
    token_secret: [NET_KEY_SIZE]u8,
    match_id:     u64,
    fixed_now_ms: i64, // tests: the clock tokens are checked against (0 = wall clock)
}

// A connect token: who may join which match until when, signed with the
// server's token secret (HMAC-SHA256, truncated to 16 bytes).
Net_Connect_Token :: struct {
    match_id:   u64,
    client_id:  u64,
    expires_ms: i64, // unix ms; 0 = never
}

// Per-connection keys and replay state.
Net_Crypt :: struct {
    on:          bool,
    send_key:    [NET_KEY_SIZE]u8,
    recv_key:    [NET_KEY_SIZE]u8,
    send_dir:    u32, // 1 client->server, 2 server->client
    send_ctr:    u64, // next counter to send (starts at 1)
    recv_max:    u64, // highest counter accepted
    recv_bits:   u64, // bit i: recv_max - 1 - i accepted
}

Net_Secure_Rejects :: struct {
    bad_tag:         int, // authentication failed (tampered, wrong key, garbage)
    replay:          int, // counter already seen or older than the window
    unknown_session: int, // a session token nobody here holds
    bad_token:       int, // connect token forged, expired, for another match, or in use
    malformed:       int, // too short / wrong layout
    early:           int, // data for a connection still waiting for its Accept (reordered on the way; benign, not refused)
}

net_unix_ms :: proc() -> i64 { return time.to_unix_nanoseconds(time.now()) / 1_000_000 }

// A fresh server identity (random static key and token secret).
net_secure_server_make :: proc(match_id: u64 = 0) -> Net_Secure_Server {
    s: Net_Secure_Server
    crypto.rand_bytes(s.static_priv[:])
    crypto.rand_bytes(s.token_secret[:])
    x25519.scalarmult_basepoint(s.static_pub[:], s.static_priv[:])
    s.match_id = match_id
    return s
}

// Deterministic identity from seed bytes (tests, reproducible measurements).
net_secure_server_from_seed :: proc(seed: u64, match_id: u64 = 0) -> Net_Secure_Server {
    s: Net_Secure_Server
    r := rng_make(seed ~ 0x5EC0_5EC0)
    for &b in s.static_priv { b = u8(rng_next(&r)) }
    for &b in s.token_secret { b = u8(rng_next(&r)) }
    x25519.scalarmult_basepoint(s.static_pub[:], s.static_priv[:])
    s.match_id = match_id
    return s
}

@(private="file")
le_put :: proc "contextless" (b: []u8, v: u64, n: int) { for i in 0 ..< n { b[i] = u8(v >> uint(8 * i)) } }
@(private="file")
le_get :: proc "contextless" (b: []u8, n: int) -> u64 {
    v: u64
    for i in 0 ..< n { v |= u64(b[i]) << uint(8 * i) }
    return v
}

// Signs a token with the secret; out is NET_TOKEN_SIZE bytes.
net_token_issue :: proc(secret: []u8, t: Net_Connect_Token) -> (out: [NET_TOKEN_SIZE]u8) {
    le_put(out[0:], t.match_id, 8)
    le_put(out[8:], t.client_id, 8)
    le_put(out[16:], transmute(u64)t.expires_ms, 8)
    mac: [32]u8
    hmac.sum(.SHA256, mac[:], out[:24], secret)
    copy(out[24:], mac[:16])
    return
}

// Checks the MAC (constant time), the match and the expiry.
net_token_verify :: proc(s: ^Net_Secure_Server, b: []u8) -> (t: Net_Connect_Token, ok: bool) {
    if len(b) != NET_TOKEN_SIZE { return }
    mac: [32]u8
    hmac.sum(.SHA256, mac[:], b[:24], s.token_secret[:])
    if crypto.compare_constant_time(mac[:16], b[24:40]) != 1 { return }
    t.match_id = le_get(b[0:], 8)
    t.client_id = le_get(b[8:], 8)
    t.expires_ms = transmute(i64)le_get(b[16:], 8)
    if s.match_id != 0 && t.match_id != s.match_id { return t, false }
    now := s.fixed_now_ms != 0 ? s.fixed_now_ms : net_unix_ms()
    if t.expires_ms != 0 && now > t.expires_ms { return t, false }
    return t, true
}

net_keypair :: proc() -> (priv, pub: [NET_KEY_SIZE]u8) {
    crypto.rand_bytes(priv[:])
    x25519.scalarmult_basepoint(pub[:], priv[:])
    return
}

// Both sides derive (client->server, server->client) keys. Client: a = its
// ephemeral private, b1 = server ephemeral public, b2 = server static public.
// Server: a = ephemeral private with b1 = client ephemeral public, and
// a2 = static private with b2 = client ephemeral public.
net_derive_keys :: proc(dh1_, dh2_: [NET_KEY_SIZE]u8, c_eph_pub_, s_eph_pub_: [NET_KEY_SIZE]u8) -> (c2s, s2c: [NET_KEY_SIZE]u8) {
    dh1, dh2, c_eph_pub, s_eph_pub := dh1_, dh2_, c_eph_pub_, s_eph_pub_
    ikm: [64]u8
    copy(ikm[:32], dh1[:])
    copy(ikm[32:], dh2[:])
    salt: [64]u8
    copy(salt[:32], c_eph_pub[:])
    copy(salt[32:], s_eph_pub[:])
    okm: [64]u8
    hkdf.extract_and_expand(.SHA256, salt[:], ikm[:], transmute([]u8)string("void engine net v1"), okm[:])
    copy(c2s[:], okm[:32])
    copy(s2c[:], okm[32:])
    crypto.zero_explicit(&ikm, size_of(ikm))
    crypto.zero_explicit(&okm, size_of(okm))
    return
}

net_dh :: proc(priv, pub: [NET_KEY_SIZE]u8) -> (out: [NET_KEY_SIZE]u8) {
    p, q := priv, pub
    x25519.scalarmult(out[:], p[:], q[:])
    return
}

@(private="file")
nonce_of :: proc "contextless" (dir: u32, ctr: u64) -> (iv: [12]u8) {
    le_put(iv[0:], u64(dir), 4)
    le_put(iv[4:], ctr, 8)
    return
}

// Seals plaintext into dst (len(plaintext) bytes) and tag.
// The pinned compiler's -debug builds get the 256-bit SIMD ChaCha20 stream
// wrong past the first 48 bytes (seal and open disagree, the tag still
// passes: test_net_seal_lengths); debug builds use the 128-bit path.
NET_CHACHA_IMPL :: chacha20.Implementation.Simd128 when ODIN_DEBUG else chacha20.DEFAULT_IMPLEMENTATION

net_seal :: proc(key: [NET_KEY_SIZE]u8, dir: u32, ctr: u64, aad, plaintext, dst, tag: []u8) {
    ctx: chacha20poly1305.Context
    k := key
    chacha20poly1305.init(&ctx, k[:], NET_CHACHA_IMPL)
    iv := nonce_of(dir, ctr)
    chacha20poly1305.seal(&ctx, dst, tag, iv[:], aad, plaintext)
    chacha20poly1305.reset(&ctx)
}

net_open :: proc(key: [NET_KEY_SIZE]u8, dir: u32, ctr: u64, aad, ciphertext, tag, dst: []u8) -> bool {
    ctx: chacha20poly1305.Context
    k := key
    chacha20poly1305.init(&ctx, k[:], NET_CHACHA_IMPL)
    iv := nonce_of(dir, ctr)
    ok := chacha20poly1305.open(&ctx, dst, iv[:], aad, ciphertext, tag)
    chacha20poly1305.reset(&ctx)
    return ok
}

// Replay window: true if `ctr` is new (call net_crypt_mark after the tag checks).
net_crypt_fresh :: proc "contextless" (c: ^Net_Crypt, ctr: u64) -> bool {
    if ctr == 0 { return false }
    if ctr > c.recv_max { return true }
    d := c.recv_max - ctr
    if d == 0 || d > NET_REPLAY_WINDOW { return false }
    return c.recv_bits & (u64(1) << (d - 1)) == 0
}

net_crypt_mark :: proc "contextless" (c: ^Net_Crypt, ctr: u64) {
    if ctr > c.recv_max {
        shift := ctr - c.recv_max
        c.recv_bits = shift >= 64 ? 0 : c.recv_bits << shift
        if c.recv_max > 0 && shift <= 64 { c.recv_bits |= u64(1) << (shift - 1) }
        c.recv_max = ctr
    } else {
        d := c.recv_max - ctr
        if d >= 1 && d <= 64 { c.recv_bits |= u64(1) << (d - 1) }
    }
}

// Seals a packet whose first `head` bytes stay in clear (magic, kind,
// token): out = head | counter | ciphertext(body) | tag.
net_crypt_seal_packet :: proc(c: ^Net_Crypt, head, body: []u8, out: ^[dynamic]u8) {
    ctr := c.send_ctr
    c.send_ctr += 1
    append(out, ..head)
    cb: [8]u8
    le_put(cb[:], ctr, 8)
    append(out, ..cb[:])
    aad_len := len(out)
    start := len(out)
    resize(out, start + len(body) + NET_TAG_SIZE)
    net_seal(c.send_key, c.send_dir, ctr, out[:aad_len], body, out[start:][:len(body)], out[start + len(body):][:NET_TAG_SIZE])
}

// Opens a sealed packet into dst (the body). Counts the reason it is refused.
net_crypt_open_packet :: proc(c: ^Net_Crypt, pkt: []u8, head: int, dst: ^[dynamic]u8, rej: ^Net_Secure_Rejects) -> bool {
    if len(pkt) < head + 8 + NET_TAG_SIZE { rej.malformed += 1; return false }
    ctr := le_get(pkt[head:], 8)
    if !net_crypt_fresh(c, ctr) { rej.replay += 1; return false }
    body := pkt[head + 8 : len(pkt) - NET_TAG_SIZE]
    tag := pkt[len(pkt) - NET_TAG_SIZE:]
    resize(dst, len(body))
    recv_dir: u32 = c.send_dir == 1 ? 2 : 1
    if !net_open(c.recv_key, recv_dir, ctr, pkt[:head + 8], body, tag, dst[:]) { rej.bad_tag += 1; return false }
    net_crypt_mark(c, ctr)
    return true
}
