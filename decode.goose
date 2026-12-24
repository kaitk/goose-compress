// What the decoders share: what they answer, and the copies into their output,
// which is also the window their matches reach back in.
namespace compress;

import std;

// Why a decoder gave nothing, or None where it decoded its input whole.
enum DecodeError {
    None,
    // The input ends before its last frame or member does, or is empty.
    Truncated,
    // Not the format, or it breaks it, or its checksum or content size doesn't
    // match what it decodes to.
    Damaged,
    // The content is longer than the limit.
    TooLarge,
    // A zstd frame needs a dictionary, which the decoder doesn't take.
    Dictionary,
    // A header uses what its RFC reserves for later: a zstd frame's bit, or a
    // gzip member's flags or a compression method other than DEFLATE.
    Unsupported,
}

// Copies write 16 bytes at a time, up to this many past what they need.
let COPY_SLACK = 32;

fn grow_to(out: u8[>..]&, len: i64) {
    if out.len < len { out.resize(len, 0); }
}

inline fn copy16(to: u8[:], at: i64, src: const u8[:], from: i64) {
    to[at..at + 16].move_from(src[from..from + 16]);
}

// Copies src[from..] to to[at..end] 32 bytes at a time, and up to 31 past end.
// src's part ends at `stop` or later, so the test of it, which holds whenever
// the first does, only shows the analysis the copy is in bounds.
inline fn copy_on(to: u8[:], at: i64, end: i64, src: const u8[:], from: i64, stop: i64) {
    var a = at;
    var b = from;
    while a < end && b < stop {
        copy16(to, a, src, b);
        copy16(to, a + 16, src, b + 16);
        a += 32;
        b += 32;
    }
}

// Copies the match from w[f..] to w[m..e] where they are fewer than 16 bytes
// apart, so it repeats what it writes: byte by byte for 16, which then repeat at
// a multiple of the distance that is 16 or more.
fn copy_near(w: u8[:], f: i64, m: i64, e: i64) {
    let off = m - f;
    let run = w[f..m + 16];
    for i in 16 { run[off + i] = run[i]; }
    copy_on(w, m + 16, e, w, m + 16 - OFF_REPEAT[off & 15], e);
}

let OFF_REPEAT = off_repeat();

// The least multiple of each offset below 16 that is 16 or more.
fn off_repeat() -> i64[16] {
    var t: i64[16] = [0; 16];
    for i in 1..16 { t[i] = (15 + i) / i * i; }
    return t;
}
