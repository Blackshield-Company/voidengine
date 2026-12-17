package voidengine

import "core:math"

// ============================================================================
// Serialize: the byte layer that save files, replays and netcode snapshots
// share. Little-endian primitives into a growable buffer, a bounds-checked
// reader that latches the first error (no panics on hostile or truncated
// input), fixed-range float quantisation, a checksummed container with a
// magic + version header, and a delta codec (XOR against a baseline, zero runs
// compressed) so a snapshot that barely changed costs a few bytes.
//
//   w: Ser_Writer
//   ser_write_u32(&w, hp); ser_write_quant(&w, x, -1000, 1000, 16)
//   blob := ser_container_pack(SAVE_MAGIC, 3, w.buf[:])
//   r := ser_reader(payload); hp := ser_read_u32(&r); if r.err { ... }
// ============================================================================

Ser_Writer :: struct {
    buf: [dynamic]u8,
}

Ser_Reader :: struct {
    data: []u8,
    pos:  int,
    err:  bool, // latched: a short read sets it and every later read returns 0
}

ser_writer_destroy :: proc(w: ^Ser_Writer) {
    delete(w.buf)
    w.buf = nil
}

ser_reader :: proc "contextless" (data: []u8) -> Ser_Reader {
    return {data = data}
}

ser_write_u8 :: proc(w: ^Ser_Writer, v: u8) { append(&w.buf, v) }

ser_write_u16 :: proc(w: ^Ser_Writer, v: u16) {
    append(&w.buf, u8(v), u8(v >> 8))
}

ser_write_u32 :: proc(w: ^Ser_Writer, v: u32) {
    append(&w.buf, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

ser_write_u64 :: proc(w: ^Ser_Writer, v: u64) {
    ser_write_u32(w, u32(v))
    ser_write_u32(w, u32(v >> 32))
}

ser_write_i32 :: proc(w: ^Ser_Writer, v: i32) { ser_write_u32(w, transmute(u32)v) }
ser_write_f32 :: proc(w: ^Ser_Writer, v: f32) { ser_write_u32(w, transmute(u32)v) }
ser_write_f64 :: proc(w: ^Ser_Writer, v: f64) { ser_write_u64(w, transmute(u64)v) }
ser_write_bool :: proc(w: ^Ser_Writer, v: bool) { ser_write_u8(w, v ? 1 : 0) }

// Unsigned LEB128: small counts and ids in one byte.
ser_write_uvar :: proc(w: ^Ser_Writer, v: u64) {
    v := v
    for {
        b := u8(v & 0x7f)
        v >>= 7
        if v == 0 { append(&w.buf, b); return }
        append(&w.buf, b | 0x80)
    }
}

ser_write_bytes :: proc(w: ^Ser_Writer, b: []u8) {
    ser_write_uvar(w, u64(len(b)))
    append(&w.buf, ..b)
}

ser_write_string :: proc(w: ^Ser_Writer, s: string) { ser_write_bytes(w, transmute([]u8)s) }

@(private="file")
ser_take :: proc "contextless" (r: ^Ser_Reader, n: int) -> []u8 {
    if r.err || n < 0 || r.pos + n > len(r.data) { r.err = true; return nil }
    b := r.data[r.pos:r.pos + n]
    r.pos += n
    return b
}

ser_read_u8 :: proc "contextless" (r: ^Ser_Reader) -> u8 {
    b := ser_take(r, 1)
    return b == nil ? 0 : b[0]
}

ser_read_u16 :: proc "contextless" (r: ^Ser_Reader) -> u16 {
    b := ser_take(r, 2)
    return b == nil ? 0 : u16(b[0]) | u16(b[1]) << 8
}

ser_read_u32 :: proc "contextless" (r: ^Ser_Reader) -> u32 {
    b := ser_take(r, 4)
    return b == nil ? 0 : u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

ser_read_u64 :: proc "contextless" (r: ^Ser_Reader) -> u64 {
    lo := ser_read_u32(r)
    hi := ser_read_u32(r)
    return u64(lo) | u64(hi) << 32
}

ser_read_i32 :: proc "contextless" (r: ^Ser_Reader) -> i32 { return transmute(i32)ser_read_u32(r) }
ser_read_f32 :: proc "contextless" (r: ^Ser_Reader) -> f32 { return transmute(f32)ser_read_u32(r) }
ser_read_f64 :: proc "contextless" (r: ^Ser_Reader) -> f64 { return transmute(f64)ser_read_u64(r) }
ser_read_bool :: proc "contextless" (r: ^Ser_Reader) -> bool { return ser_read_u8(r) != 0 }

ser_read_uvar :: proc "contextless" (r: ^Ser_Reader) -> u64 {
    v: u64
    for shift: uint = 0; shift < 64; shift += 7 {
        b := ser_read_u8(r)
        if r.err { return 0 }
        if shift == 63 && b > 1 { r.err = true; return 0 } // only bit 0 fits in the tenth byte
        v |= u64(b & 0x7f) << shift
        if b & 0x80 == 0 { return v }
    }
    r.err = true // more than 10 bytes: corrupt
    return 0
}

// Borrowed slice into the reader's data (copy it to keep it).
ser_read_bytes :: proc "contextless" (r: ^Ser_Reader) -> []u8 {
    n := ser_read_uvar(r)
    if r.err || n > u64(len(r.data) - r.pos) { r.err = true; return nil }
    return ser_take(r, int(n))
}

ser_read_string :: proc "contextless" (r: ^Ser_Reader) -> string { return string(ser_read_bytes(r)) }

// Fixed-range quantisation: v clamped to [lo, hi] in `bits` (1..32) bits.
// Round trip error <= (hi - lo) / (2^bits - 1) / 2.
ser_quantize :: proc "contextless" (v, lo, hi: f32, bits: uint) -> u32 {
    maxq := bits >= 32 ? f64(max(u32)) : f64((u64(1) << bits) - 1)
    t := min(max((f64(v) - f64(lo)) / max(f64(hi) - f64(lo), 1e-30), 0), 1)
    return u32(math.round(t * maxq))
}

ser_dequantize :: proc "contextless" (q: u32, lo, hi: f32, bits: uint) -> f32 {
    maxq := bits >= 32 ? f64(max(u32)) : f64((u64(1) << bits) - 1)
    return f32(f64(lo) + (f64(hi) - f64(lo)) * f64(q) / maxq)
}

ser_write_quant :: proc(w: ^Ser_Writer, v, lo, hi: f32, bits: uint) {
    q := ser_quantize(v, lo, hi, bits)
    switch {
    case bits <= 8:  ser_write_u8(w, u8(q))
    case bits <= 16: ser_write_u16(w, u16(q))
    case:            ser_write_u32(w, q)
    }
}

ser_read_quant :: proc "contextless" (r: ^Ser_Reader, lo, hi: f32, bits: uint) -> f32 {
    q: u32
    switch {
    case bits <= 8:  q = u32(ser_read_u8(r))
    case bits <= 16: q = u32(ser_read_u16(r))
    case:            q = ser_read_u32(r)
    }
    return ser_dequantize(q, lo, hi, bits)
}

// FNV-1a 64: checksums and determinism hashes (not cryptographic).
ser_hash :: proc "contextless" (data: []u8, seed: u64 = 0xcbf29ce484222325) -> u64 {
    h := seed
    for b in data {
        h ~= u64(b)
        h *= 0x100000001b3
    }
    return h
}

// Container: magic u32, version u32, payload length u32, FNV-1a 64 of the
// payload, payload. Readers check all four before touching the payload.
SER_CONTAINER_HEADER :: 20

Ser_Container_Error :: enum u8 {
    None,
    Truncated,
    Bad_Magic,
    Bad_Checksum,
}

ser_container_pack :: proc(magic, version: u32, payload: []u8, allocator := context.allocator) -> []u8 {
    w := Ser_Writer{buf = make([dynamic]u8, 0, SER_CONTAINER_HEADER + len(payload), allocator)}
    ser_write_u32(&w, magic)
    ser_write_u32(&w, version)
    ser_write_u32(&w, u32(len(payload)))
    ser_write_u64(&w, ser_hash(payload))
    append(&w.buf, ..payload)
    return w.buf[:]
}

// payload borrows from blob. A newer or older version is reported, not
// rejected: the caller migrates.
ser_container_open :: proc "contextless" (blob: []u8, magic: u32) -> (payload: []u8, version: u32, err: Ser_Container_Error) {
    r := ser_reader(blob)
    m := ser_read_u32(&r)
    version = ser_read_u32(&r)
    n := ser_read_u32(&r)
    h := ser_read_u64(&r)
    if r.err { return nil, 0, .Truncated }
    if m != magic { return nil, version, .Bad_Magic }
    if u64(n) > u64(len(blob) - SER_CONTAINER_HEADER) { return nil, version, .Truncated }
    payload = blob[SER_CONTAINER_HEADER:][:n]
    if ser_hash(payload) != h { return nil, version, .Bad_Checksum }
    return payload, version, .None
}

// Delta codec for snapshots: XOR against `base` (missing base bytes = 0),
// then runs: uvar zero-run length, uvar literal length, literal bytes.
// The decoded length is stored first so snapshots may grow or shrink.
ser_delta_encode :: proc(base, cur: []u8, allocator := context.allocator) -> []u8 {
    w := Ser_Writer{buf = make([dynamic]u8, 0, 16, allocator)}
    ser_write_uvar(&w, u64(len(cur)))
    x :: proc "contextless" (base, cur: []u8, i: int) -> u8 { return cur[i] ~ (i < len(base) ? base[i] : 0) }
    i := 0
    for i < len(cur) {
        z := i
        for z < len(cur) && x(base, cur, z) == 0 { z += 1 }
        l := z
        // a literal run ends at 3+ zero bytes in a row (cheaper as a zero run)
        for l < len(cur) {
            if x(base, cur, l) == 0 && l + 2 < len(cur) && x(base, cur, l + 1) == 0 && x(base, cur, l + 2) == 0 { break }
            if x(base, cur, l) == 0 && l + 2 >= len(cur) {
                // trailing zeros: stop the literal if the rest are all zero
                all := true
                for k in l ..< len(cur) { if x(base, cur, k) != 0 { all = false; break } }
                if all { break }
            }
            l += 1
        }
        ser_write_uvar(&w, u64(z - i))
        ser_write_uvar(&w, u64(l - z))
        for k in z ..< l { append(&w.buf, x(base, cur, k)) }
        i = l
    }
    return w.buf[:]
}

ser_delta_decode :: proc(base, delta: []u8, allocator := context.allocator) -> (out: []u8, ok: bool) {
    r := ser_reader(delta)
    n := ser_read_uvar(&r)
    if r.err || n > 1 << 30 { return nil, false }
    out = make([]u8, int(n), allocator)
    i := 0
    for i < int(n) {
        zeros := ser_read_uvar(&r)
        lits := ser_read_uvar(&r)
        remaining := n - u64(i)
        if r.err || (zeros == 0 && lits == 0) || zeros > remaining || lits > remaining - zeros { delete(out, allocator); return nil, false }
        for _ in 0 ..< zeros { out[i] = i < len(base) ? base[i] : 0; i += 1 }
        for _ in 0 ..< lits {
            b := ser_read_u8(&r)
            out[i] = b ~ (i < len(base) ? base[i] : 0)
            i += 1
        }
        if r.err { delete(out, allocator); return nil, false }
    }
    return out, true
}
