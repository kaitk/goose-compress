// The zstd decoder (RFC 8878): whole frames in, their content out, up to a
// limit the caller sets. It trusts nothing in its input: every length is
// checked against what holds it, and an offset against what's been decoded.
namespace compress;

import std;
import .checksum;
import .deflate;
import .zstd;
import .zstd_fse;
import .zstd_literals;

// Why zstd_decompress gave nothing, or None where it decoded its input whole.
enum DecodeError {
    None,
    // The input ends before its last frame does, or is empty.
    Truncated,
    // Not zstd, or it breaks the format, or its checksum or content size
    // doesn't match what it decodes to.
    Damaged,
    // The content is longer than the limit.
    TooLarge,
    // A frame needs a dictionary, which this decoder doesn't take.
    Dictionary,
    // A frame sets the header bit RFC 8878 reserves for later features.
    Unsupported,
}

let ZSTD_MAGIC = 0xFD2FB528;
// The first of the 16 magic numbers of skippable frames (§3.1.2).
let ZSTD_SKIP_MAGIC = 0x184D2A50;
// Copies write 16 bytes at a time, up to this many past what they need.
let ZSTD_SLACK = 32;
let ZSTD_HUFF_SIZE = 1 << ZSTD_HUFF_BITS;
// The longest descriptions hold 255 weights; the last symbol's is worked out.
let ZSTD_WEIGHTS = 255;
let ZSTD_WEIGHT_LOG = 6;

// One kind of sequence code's table (§4.1). An entry, by state, holds the
// code's baseline from bit 32, the next state's from bit 16, the count of the
// code's extra bits from bit 8, and how many bits the next state adds from bit
// 0.
struct SeqTable {
    log: i64 = 0,
    e:   u64[FSE_STATES],
}

// What a frame's blocks hand on, and a block's literals.
struct ZstdDecoder {
    check: Xxh64,
    // The repeat offsets (§3.1.1.5).
    rep0: i64 = 1,
    rep1: i64 = 4,
    rep2: i64 = 8,
    // The literals' Huffman code, by the next ZSTD_HUFF_BITS bits whatever the
    // code's own longest: a symbol from bit 8 and its length from bit 0. A
    // frame has none to repeat until a block gives one.
    has_huff: bool = false,
    huff:     u16[ZSTD_HUFF_SIZE],
    // The tables for literal lengths, offsets, and match lengths.
    has_seq: bool = false,
    seq:     SeqTable[3],
    lits:    u8[ZSTD_BLOCK_MAX + ZSTD_SLACK],
}

// Kept from the first call on, one for each program instance, as compress's.
var ZSTD_DECODER: ZstdDecoder[>..];

// Decodes the zstd frames in `data`, one after another, and appends their
// content to `out`: at most `limit` bytes, however much the frames claim or
// expand to. Skippable frames are skipped, and checksums checked. On an error,
// `out` is as it was.
fn zstd_decompress(data: const u8[:], out: u8[>..]&, limit: i64) -> DecodeError {
    assert(limit >= 0);
    if ZSTD_DECODER.len == 0 {
        ZSTD_DECODER.push(ZstdDecoder { check: Xxh64 { .. }, .. });
    }
    let start = out.len;
    let n, err = zstd_frames(ZSTD_DECODER[0], data, out, limit);
    out.resize(start + n);
    return err;
}

// The content's length, or 0 and what's wrong, which the functions below
// return from here. `out` may be left longer than the content.
fn zstd_frames(d: ZstdDecoder&, data: const u8[:], out: u8[>..]&,
               limit: i64) -> i64, DecodeError {
    let start = out.len;
    guard data.len > 0 else { return 0, DecodeError.Truncated; }
    var at = 0;
    var n = 0;
    while at < data.len {
        let magic = get_le(data, at, 4);
        if magic & ~15 == ZSTD_SKIP_MAGIC {
            at += 8 + get_le(data, at + 4, 4);
            guard at <= data.len else { return 0, DecodeError.Truncated; }
            continue;
        }
        guard magic == ZSTD_MAGIC else { return 0, DecodeError.Damaged; }
        let used, made = zstd_frame(d, data, at, out, start + n, limit - n);
        at = used;
        n += made;
    }
    return n, DecodeError.None;
}

fn zstd_damaged() {
    return 0, DecodeError.Damaged from zstd_frames;
}

// The n bytes at `at` as a little-endian number, for a part of the frame that
// the input may end short of.
fn get_le(data: const u8[:], at: i64, n: i64) -> i64 {
    guard at + n <= data.len else { return 0, DecodeError.Truncated from zstd_frames; }
    var v: u64 = 0;
    for b, i in data[at..at + n] { v |= (b as u64) << (8 * i); }
    return v as! i64;
}

// Decodes the frame at `at` to out[base..], and returns where it ends and its
// content's length, at most `limit`.
fn zstd_frame(d: ZstdDecoder&, data: const u8[:], at0: i64, out: u8[>..]&, base: i64,
              limit: i64) -> i64, i64 {
    let desc = get_le(data, at0 + 4, 1);
    guard desc & 8 == 0 else { return 0, DecodeError.Unsupported from zstd_frames; }
    let single = desc & 32 != 0;
    var at = at0 + 5;
    var window = 0;
    if !single {
        let b = get_le(data, at, 1);
        let least = 1 << (10 + (b >> 3));
        window = least + (least >> 3) * (b & 7);
        at++;
    }
    let ndict = [0, 1, 2, 4][desc & 3];
    guard get_le(data, at, ndict) == 0 else {
        return 0, DecodeError.Dictionary from zstd_frames;
    }
    at += ndict;
    // The content's size, where the frame gives it. A larger one than an i64
    // holds comes out negative.
    let nsize = if desc >> 6 > 0 { 1 << (desc >> 6) } else if single { 1 } else { 0 };
    let size = get_le(data, at, nsize) + (if nsize == 2 { 256 } else { 0 });
    at += nsize;
    guard size >= 0 && size <= limit else {
        return 0, DecodeError.TooLarge from zstd_frames;
    }
    if single { window = size; }
    let most = min(window, ZSTD_BLOCK_MAX);
    // The content may take `room` bytes, and it's this error to take more.
    let room = if nsize > 0 { size } else { limit };
    let over = if nsize > 0 { DecodeError.Damaged } else { DecodeError.TooLarge };

    let check = desc & 4 != 0;
    xxh64_reset(d.check);
    d.rep0 = 1;
    d.rep1 = 4;
    d.rep2 = 8;
    d.has_huff = false;
    d.has_seq = false;
    var n = 0;
    loop {
        let head = get_le(data, at, 3);
        at += 3;
        let kind = (head >> 1) & 3;
        let len = head >> 3;
        guard kind <= ZSTD_COMPRESSED && len <= most else { zstd_damaged(); }
        let end = at + (if kind == ZSTD_RLE { 1 } else { len });
        guard end <= data.len else { return 0, DecodeError.Truncated from zstd_frames; }
        var made = len;
        if kind == ZSTD_COMPRESSED {
            let cap = min(most, room - n);
            zstd_grow(out, base + n + cap + ZSTD_SLACK);
            made = zstd_block(d, data[..end], at, out[base..base + n + cap + ZSTD_SLACK], n,
                              most, if cap == most { DecodeError.Damaged } else { over });
        } else {
            guard len <= room - n else { return 0, over from zstd_frames; }
            zstd_grow(out, base + n + len);
            let to = out[base + n..base + n + len];
            if kind == ZSTD_RAW { to.move_from(data[at..end]); }
            else { for &x in to { x = data[at]; } }
        }
        if check { xxh64_update(d.check, out[base + n..base + n + made]); }
        n += made;
        at = end;
        if head & 1 == 1 { break; }
    }
    guard nsize == 0 || n == size else { zstd_damaged(); }
    if check {
        let want = get_le(data, at, 4);
        guard want == xxh64_digest(d.check) as! u32 else { zstd_damaged(); }
        at += 4;
    }
    return at, n;
}

fn zstd_grow(out: u8[>..]&, len: i64) {
    if out.len < len { out.resize(len, 0); }
}

// Decodes the compressed block (§3.1.1.3) in data[at..] to w[n..], which has
// ZSTD_SLACK bytes past what the block may fill, and returns its length. It
// has at most `most` literals, and `over` is the error for a longer one.
fn zstd_block(d: ZstdDecoder&, data: const u8[:], at: i64, w: u8[:], n: i64, most: i64,
              over: DecodeError) -> i64 {
    let nlit, at1 = zstd_literals(d, data, at, most);
    guard at1 < data.len else { zstd_damaged(); }
    var p = at1 + 1;
    var count = data[at1] as i64;
    if count >= 128 {
        let more = if count == 255 { 2 } else { 1 };
        guard p + more <= data.len else { zstd_damaged(); }
        count = if more == 2 { data[p] + ((data[p + 1] as i64) << 8) + 0x7F00 }
                else { ((count - 128) << 8) + data[p] };
        p += more;
    }
    if count == 0 {
        guard p == data.len else { zstd_damaged(); }
        guard n + nlit <= w.len - ZSTD_SLACK else { return 0, over from zstd_frames; }
        w[n..n + nlit].move_from(d.lits[..nlit]);
        return nlit;
    }
    guard p < data.len && data[p] & 3 == 0 else { zstd_damaged(); }
    let modes = data[p] as i64;
    p++;
    for k in 3 { p = seq_table(d, k, (modes >> (6 - 2 * k)) & 3, data, p); }
    d.has_seq = true;
    return zstd_execute(d, data, p, count, nlit, w, n, over);
}

// Reads the literals section (§3.1.1.3.1) at `at` into d.lits, and returns how
// many there are and where the section ends.
fn zstd_literals(d: ZstdDecoder&, data: const u8[:], at: i64, most: i64) -> i64, i64 {
    // The header is up to 5 bytes.
    var h: i64 = 0;
    for b, i in data[at..min(at + 5, data.len)] { h |= (b as i64) << (8 * i); }
    let kind = h & 3;
    let format = (h >> 2) & 3;
    if kind < ZSTD_COMPRESSED {
        let lh = if format & 1 == 0 { 1 } else if format == 1 { 2 } else { 3 };
        let n = (h & ((1 << (8 * lh)) - 1)) >> (if lh == 1 { 3 } else { 4 });
        let from = at + lh;
        let end = from + (if kind == ZSTD_RLE { 1 } else { n });
        guard n <= most && end <= data.len else { zstd_damaged(); }
        if kind == ZSTD_RAW { d.lits[..n].move_from(data[from..end]); }
        else { for &x in d.lits[..n] { x = data[from]; } }
        return n, end;
    }
    let lh = if format < 2 { 3 } else { format + 2 };
    let bits = if lh == 3 { 10 } else if lh == 4 { 14 } else { 18 };
    let n = (h >> 4) & ((1 << bits) - 1);
    let end = at + lh + ((h >> (4 + bits)) & ((1 << bits) - 1));
    guard n <= most && end <= data.len else { zstd_damaged(); }
    var p = at + lh;
    // 3 is a block that repeats the last one's code.
    if kind == ZSTD_COMPRESSED { p = huff_table(d, data[..end], p); }
    guard d.has_huff else { zstd_damaged(); }
    if format == 0 {
        huff_stream(d.huff, data[..end], p, d.lits[..n]);
        return n, end;
    }
    // Four streams, each of a quarter of the literals but the last, after the
    // sizes of the first three.
    guard n >= 6 && p + 6 <= end else { zstd_damaged(); }
    let s1 = p + 6;
    let s2 = s1 + data[p] + ((data[p + 1] as i64) << 8);
    let s3 = s2 + data[p + 2] + ((data[p + 3] as i64) << 8);
    let s4 = s3 + data[p + 4] + ((data[p + 5] as i64) << 8);
    guard s4 <= end else { zstd_damaged(); }
    huff_streams(d.huff, data[..end], s1, s2, s3, s4, d.lits[..n]);
    return n, end;
}

// A bitstream is read from its end (§4.1), at bit p of the input: the next bits
// are those below p. It ends at its last byte's highest 1 bit.
fn bits_open(data: const u8[:], from: i64, to: i64) -> i64 {
    guard from < to && data[to - 1] > 0 else { zstd_damaged(); }
    return 8 * (to - 1) + LOG2[data[to - 1]];
}

// The 56 to 63 bits below bit p, from the top of a u64. A load may
// reach before the stream into what the input holds there, a block's
// header at least, so p passes a stream's start only by the bits read since the
// last check of it.
inline fn bits_at(data: const u8[:], p: i64) -> u64 {
    return load64(data, (p >> 3) - 7) << (8 - (p & 7)) as! u64;
}

// The top n bits of w, n from 0 to 63.
inline fn bits_top(w: u64, n: i64) -> i64 {
    return ((w >> 1) >> (63 - n) as! u64) as! i64;
}

// Decodes data[from..] to the whole of `to` with one Huffman stream.
fn huff_stream(t: const u16[:], data: const u8[:], from: i64, to: u8[:]) {
    huff_rest(t, data, 8 * from, bits_open(data, from, data.len), to);
}

// Decodes `to` with the stream that starts at bit `lo` and stands at p, and
// must end there.
fn huff_rest(t: const u16[:], data: const u8[:], lo: i64, p0: i64, to: u8[:]) {
    assert(t.len == ZSTD_HUFF_SIZE);
    var p = p0;
    for &x in to {
        guard p > lo else { zstd_damaged(); }
        let e = t[((bits_at(data, p) >> (64 - ZSTD_HUFF_BITS)) as! i64) & (ZSTD_HUFF_SIZE - 1)];
        x = (e >> 8) as! u8;
        p -= e & 15;
    }
    guard p == lo else { zstd_damaged(); }
}

// Decodes `to` with four streams at once, which start at bytes s1 to s4.
fn huff_streams(t: const u16[:], data: const u8[:], s1: i64, s2: i64, s3: i64, s4: i64,
                to: u8[:]) {
    assert(t.len == ZSTD_HUFF_SIZE);
    var p1 = bits_open(data, s1, s2);
    var p2 = bits_open(data, s2, s3);
    var p3 = bits_open(data, s3, s4);
    var p4 = bits_open(data, s4, data.len);
    let part = (to.len + 3) / 4;
    let t1 = to[..part];
    let t2 = to[part..2 * part];
    let t3 = to[2 * part..3 * part];
    let t4 = to[3 * part..];
    var i = 0;
    // Five codes take at most 55 bits, so one load serves them.
    while i + 5 <= t4.len && p1 >= 8 * s1 && p2 >= 8 * s2 && p3 >= 8 * s3 && p4 >= 8 * s4 {
        p1 -= huff_five(t, bits_at(data, p1), t1[i..i + 5]);
        p2 -= huff_five(t, bits_at(data, p2), t2[i..i + 5]);
        p3 -= huff_five(t, bits_at(data, p3), t3[i..i + 5]);
        p4 -= huff_five(t, bits_at(data, p4), t4[i..i + 5]);
        i += 5;
    }
    huff_rest(t, data, 8 * s1, p1, t1[i..]);
    huff_rest(t, data, 8 * s2, p2, t2[i..]);
    huff_rest(t, data, 8 * s3, p3, t3[i..]);
    huff_rest(t, data, 8 * s4, p4, t4[i..]);
}

// Decodes 5 symbols from the top of w, and returns the bits they took: the
// entries' lengths are summed in the low byte of `sum`.
inline fn huff_five(t: const u16[:], w0: u64, to: u8[:]) -> i64 {
    var w = w0;
    var sum: u32 = 0;
    for &x in to {
        let e = t[((w >> (64 - ZSTD_HUFF_BITS)) as! i64) & (ZSTD_HUFF_SIZE - 1)];
        x = (e >> 8) as! u8;
        w <<= e & 63;
        sum += e;
    }
    return sum & 255;
}

// Reads the Huffman code's description (§4.2.1) at `at` into d.huff, and
// returns where it ends. data ends with the literals section.
fn huff_table(d: ZstdDecoder&, data: const u8[:], at: i64) -> i64 {
    guard at < data.len else { zstd_damaged(); }
    var w: u8[256] = [0; 256];
    let head = data[at] as i64;
    let from = at + 1;
    // Weights 4 bits each, or FSE coded.
    let end = from + (if head >= 128 { (head - 126) / 2 } else { head });
    guard end <= data.len else { zstd_damaged(); }
    var n = head - 127;
    if head >= 128 {
        for i in n { w[i] = if i & 1 == 0 { data[from + i / 2] >> 4 } else { data[from + i / 2] & 15 }; }
    } else {
        n = huff_weights(data[..end], from, w);
    }
    // A weight of x gives its symbol 2^(x - 1) of the longest code's states, and
    // the last symbol the rest of a power of two.
    var count: i64[16] = [0; 16];
    var total = 0;
    for x in w[..n] {
        guard x <= ZSTD_HUFF_BITS else { zstd_damaged(); }
        count[x]++;
        total += (1 << x) >> 1;
    }
    guard total > 0 else { zstd_damaged(); }
    let log = log2_zstd(total) + 1;
    let rest = (1 << log) - total;
    guard log <= ZSTD_HUFF_BITS && rest & (rest - 1) == 0 else { zstd_damaged(); }
    let last = log2_zstd(rest) + 1;
    w[n] = last as! u8;
    count[last]++;
    // Only a code with symbols of the length its table is built for.
    guard count[1] >= 2 else { zstd_damaged(); }
    // Codes of one length are consecutive in symbol order, and longer codes come
    // first, from 0.
    var next: i64[16] = [0; 16];
    let wide = ZSTD_HUFF_BITS - log;
    for x in 1..log { next[x + 1] = next[x] + (count[x] << (x - 1 + wide)); }
    for x, s in w[..n + 1] {
        guard x > 0 else { continue; }
        let size = 1 << (x - 1 + wide);
        let e = ((s << 8) | (log + 1 - x)) as! u16;
        for &y in d.huff[next[x]..next[x] + size] { y = e; }
        next[x] += size;
    }
    d.has_huff = true;
    return end;
}

// The weights' values as an FSE table's baselines, with no extra bits.
let WEIGHT_BASE = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
let WEIGHT_BITS = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

// Decodes the FSE coded weights in data[at..] (§4.2.1.2) into w, and returns
// how many there are. Two states take turns, and the last weights are those the
// states hold once the stream has no bits for the next.
fn huff_weights(data: const u8[:], at: i64, w: u8[256]&) -> i64 {
    var t = SeqTable { .. };
    let from = fse_table_read(t, data, at, ZSTD_WEIGHT_LOG, WEIGHT_BASE, WEIGHT_BITS);
    let lo = 8 * from;
    var p = bits_open(data, from, data.len);
    guard p - 2 * t.log >= lo else { zstd_damaged(); }
    var a = bits_top(bits_at(data, p), t.log);
    p -= t.log;
    var b = bits_top(bits_at(data, p), t.log);
    p -= t.log;
    var n = 0;
    loop {
        guard n + 2 <= ZSTD_WEIGHTS else { zstd_damaged(); }
        let e = t.e[a & (FSE_STATES - 1)];
        w[n] = (e >> 32) as! u8;
        n++;
        let nb = (e & 255) as! i64;
        if p - nb < lo {
            w[n] = (t.e[b & (FSE_STATES - 1)] >> 32) as! u8;
            return n + 1;
        }
        a = b;
        b = ((e >> 16) & 0xFFFF) as! i64 + bits_top(bits_at(data, p), nb);
        p -= nb;
    }
}

let OF_BASE = of_base();
let OF_BITS = of_bits();

fn of_base() -> i64[32] {
    var t: i64[32] = [0; 32];
    for &x, s in t { x = 1 << s; }
    return t;
}

fn of_bits() -> i64[32] {
    var t: i64[32] = [0; 32];
    for &x, s in t { x = s; }
    return t;
}

let SEQ_PREDEF = [seq_predef(LL_NORM, 6, LL_BASE, LL_BITS), seq_predef(OF_NORM, 5, OF_BASE, OF_BITS),
                  seq_predef(ML_NORM, 6, ML_BASE, ML_BITS)];

fn seq_predef(norm: const i64[:], log: i64, base: const i64[:], bits: const i64[:]) -> SeqTable {
    var t = SeqTable { .. };
    fse_decoder(t, norm, log, base, bits);
    return t;
}

// Sets the table for codes of kind k, literal lengths, offsets, or match
// lengths, by the block's mode for them (§3.1.1.3.2.1), and returns where its
// description at `at` ends.
fn seq_table(d: ZstdDecoder&, k: i64, mode: i64, data: const u8[:], at: i64) -> i64 {
    let t .= d.seq[k];
    if mode == FSE_PREDEFINED {
        t = SEQ_PREDEF[k];
        return at;
    }
    if mode == FSE_REPEAT {
        guard d.has_seq else { zstd_damaged(); }
        return at;
    }
    let base: const i64[:] = if k == 0 { LL_BASE } else if k == 1 { OF_BASE } else { ML_BASE };
    let bits: const i64[:] = if k == 0 { LL_BITS } else if k == 1 { OF_BITS } else { ML_BITS };
    if mode == FSE_RLE {
        guard at < data.len && data[at] < base.len else { zstd_damaged(); }
        let s = data[at];
        t.log = 0;
        t.e[0] = (base[s] << 32 | bits[s] << 8) as! u64;
        return at + 1;
    }
    return fse_table_read(t, data, at, if k == 1 { 8 } else { 9 }, base, bits);
}

// Reads the distribution (§4.1.1) at `at` and builds t from it, for a code of
// base.len symbols and at most 2^most states. Returns where it ends.
fn fse_table_read(t: SeqTable&, data: const u8[:], at: i64, most: i64, base: const i64[:],
                  bits: const i64[:]) -> i64 {
    var norm: i64[FSE_SYMS] = [0; FSE_SYMS];
    var bit = 8 * at;
    let log = bits_fwd(data, bit, 4) + 5;
    bit += 4;
    guard log <= most else { zstd_damaged(); }
    // put_fse_header's steps.
    var left = (1 << log) + 1;
    var threshold = 1 << log;
    var nbits = log + 1;
    var s = 0;
    while left > 1 {
        guard s < base.len else { zstd_damaged(); }
        let low = 2 * threshold - 1 - left;
        var v = bits_fwd(data, bit, nbits);
        if v & (threshold - 1) < low {
            v &= threshold - 1;
            bit--;
        } else if v >= threshold {
            v -= low;
        }
        bit += nbits;
        norm[s] = v - 1;
        s++;
        left -= abs(v - 1);
        guard left > 0 else { zstd_damaged(); }
        if v == 1 {
            loop {
                let zeros = bits_fwd(data, bit, 2);
                bit += 2;
                s += zeros;
                if zeros < 3 || s > base.len { break; }
            }
        }
        while left < threshold {
            nbits--;
            threshold >>= 1;
        }
    }
    let end = (bit + 7) >> 3;
    guard end <= data.len else { zstd_damaged(); }
    fse_decoder(t, norm[..s], log, base, bits);
    return end;
}

// The n bits from bit `bit` of data up, n at most 16, zeros past its end.
fn bits_fwd(data: const u8[:], bit: i64, n: i64) -> i64 {
    let at = min(bit >> 3, data.len);
    var v = 0;
    for b, i in data[at..min(at + 3, data.len)] { v |= (b as i64) << (8 * i); }
    return (v >> (bit & 7)) & ((1 << n) - 1);
}

// Builds t from a distribution of 2^log for codes with these baselines and
// extra bits.
fn fse_decoder(t: SeqTable&, norm: const i64[:], log: i64, base: const i64[:],
               bits: const i64[:]) {
    let size = 1 << log;
    var sym: u8[FSE_STATES] = [0; FSE_STATES];
    fse_spread(sym, norm, log);
    // A symbol's states, in order, are numbered from its probability up: with
    // number x, a state reads the bits that bring x to `size` and above.
    var next: i64[FSE_SYMS] = [0; FSE_SYMS];
    for p, s in norm { next[s] = abs(p); }
    t.log = log;
    for v in size {
        let s = sym[v];
        let x = next[s];
        next[s]++;
        let nb = log - log2(x);
        t.e[v] = (base[s] << 32 | ((x << nb) - size) << 16 | bits[s] << 8 | nb) as! u64;
    }
}

// The n bits that end after the top `to` of w, which is 1 or more where n is.
inline fn bits_mid(w: u64, to: i64, n: i64) -> i64 {
    return ((w >> ((64 - to) & 63) as! u64) & ((1 as u64 << n as! u64) - 1)) as! i64;
}

// Decodes `count` sequences (§3.1.1.3.2) from data[from..] and carries them
// out on d.lits, appending to w[..n]. Returns how many bytes they and the
// literals left after them make.
//
// The loop's guards are written as the bounds-check analysis takes them: each
// position is compared with what bounds it by itself, never as a sum.
fn zstd_execute(d: ZstdDecoder&, data: const u8[:], from: i64, count: i64, nlit: i64,
                w: u8[:], n: i64, over: DecodeError) -> i64 {
    let lits = d.lits[..nlit + ZSTD_SLACK];
    let tl .= d.seq[0].e;
    let to .= d.seq[1].e;
    let tm .= d.seq[2].e;
    let lo = 8 * from;
    assert(lo >= 56 && n >= 0);
    var p = bits_open(data, from, data.len);
    var x = bits_at(data, p);
    var sl = bits_top(x, d.seq[0].log);
    x <<= d.seq[0].log as! u64;
    var so = bits_top(x, d.seq[1].log);
    x <<= d.seq[1].log as! u64;
    var sm = bits_top(x, d.seq[2].log);
    p -= d.seq[0].log + d.seq[1].log + d.seq[2].log;
    var rep0 = d.rep0;
    var rep1 = d.rep1;
    var rep2 = d.rep2;
    // The literals and the output so far.
    var l = 0;
    var o = n;
    for i in count {
        guard p >= lo && p >> 3 < data.len else { zstd_damaged(); }
        x = bits_at(data, p);
        let el = tl[sl & (FSE_STATES - 1)];
        let eo = to[so & (FSE_STATES - 1)];
        let em = tm[sm & (FSE_STATES - 1)];
        let nl = ((el >> 8) & 255) as! i64;
        let no = ((eo >> 8) & 255) as! i64;
        let nm = ((em >> 8) & 255) as! i64;
        let ml = (em >> 32) as! u32 + bits_top(x << no as! u64, nm) as! u32;
        var off = (eo >> 32) as! i64 + bits_top(x, no) - 3;
        // The same as off > 0, but known before the load is, so a wrong guess of
        // it costs less.
        if no > 1 {
            rep2 = rep1;
            rep1 = rep0;
            rep0 = off;
        } else {
            // The offset values 1 to 3 are the last offsets, one on where the
            // sequence has no literals, and then 3 is the last one less 1. The
            // first case is a select, since a sequence has none at random.
            let none = el >> 32 == 0;
            if no == 0 {
                off = if none { rep1 } else { rep0 };
                rep1 = if none { rep0 } else { rep1 };
            } else {
                let r = off + (if none { 3 } else { 2 });
                off = if r == 1 { rep1 } else if r == 2 { rep2 } else { rep0 - 1 };
                if r > 1 { rep2 = rep1; }
                rep1 = rep0;
            }
            rep0 = off;
        }
        // An offset's and a match length's bits take up to 47 of the load's 56,
        // and the rest, up to 42, may need another.
        p -= no + nm;
        if no + nm + nl > 30 {
            guard p >= lo && p >> 3 < data.len else { zstd_damaged(); }
            x = bits_at(data, p);
        } else {
            x <<= (no + nm) as! u64;
        }
        let ll = (el >> 32) as! u32 + bits_top(x, nl) as! u32;
        p -= nl;
        if i + 1 < count {
            // The three states' bits are found side by side, not one after another.
            let bl = (el & 255) as! i64;
            let bm = (em & 255) as! i64;
            let bo = (eo & 255) as! i64;
            sl = ((el >> 16) & 0xFFFF) as! i64 + bits_mid(x, nl + bl, bl);
            sm = ((em >> 16) & 0xFFFF) as! i64 + bits_mid(x, nl + bl + bm, bm);
            so = ((eo >> 16) & 0xFFFF) as! i64 + bits_mid(x, nl + bl + bm + bo, bo);
            p -= bl + bm + bo;
        }

        // The literals go to w[o..m], and the match from w[f..] to w[m..e].
        let k = l + ll;
        let m = o + ll;
        let e = m + ml;
        let f = m - off;
        guard k <= lits.len - ZSTD_SLACK && f >= 0 && f < m else { zstd_damaged(); }
        guard e <= w.len - ZSTD_SLACK else { return 0, over from zstd_frames; }
        copy16(w, o, lits, l);
        if ll > 16 { copy_on(w, o + 16, m, lits, l + 16, k); }
        if off >= 16 {
            copy16(w, m, w, f);
            if ml > 16 { copy_on(w, m + 16, e, w, f + 16, e); }
        } else {
            copy_near(w, f, m, e);
        }
        l = k;
        o = e;
    }
    guard p == lo else { zstd_damaged(); }
    d.rep0 = rep0;
    d.rep1 = rep1;
    d.rep2 = rep2;
    let left = nlit - l;
    guard left <= w.len - ZSTD_SLACK - o else { return 0, over from zstd_frames; }
    w[o..o + left].move_from(lits[l..nlit]);
    return o + left - n;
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
