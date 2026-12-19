// Huffman codes for DEFLATE's dynamic blocks: code lengths limited to a number
// of bits, built from symbol frequencies, and the canonical codes they define
// (RFC 1951 §3.2.2). zstd's literals take the lengths alone.
namespace compress;

import std;

// The largest alphabet DEFLATE codes: 286 literal/length symbols, with the two
// the fixed code also assigns.
let HUFF_MAX = 288;

// A Huffman code: each symbol's length, 0 for a symbol without a code, and its
// code bit-reversed, since DEFLATE packs Huffman codes from their most
// significant bit (RFC 1951 §3.1.1).
struct Huff {
    len:  u8[HUFF_MAX],
    code: u16[HUFF_MAX],
}

// Sets h to a code for the symbols of freq, with no length over `limit`, and
// no code for a symbol of frequency 0. At least two symbols get a code, so the
// code is complete, as zlib's inflate requires of every code but a lone 1-bit
// one.
//
// The lengths are optimal for the frequencies until one would pass the limit:
// Moffat and Katajainen's in-place algorithm over the frequencies in
// ascending order. Past the limit, each length over it is cut to it, and
// leaves are moved down one level at a time, as zlib does, until the code is
// complete again. The lengths then go out in order, longest to the least
// frequent symbol.
//
// a is scratch, whose entries come in and go out as anything: a caller that
// builds codes often keeps it, since a local's literal zeroes it at each call.
fn huff_build(freq: const u32[:], h: Huff&, limit: i64, a: i64[HUFF_MAX]&) {
    var count: i64[16] = [0; 16];
    lengths(freq, h, limit, count, a);
    codes(h, freq.len, count);
}

// Sets h.len as huff_build does, and leaves h.code alone.
fn huff_lengths(freq: const u32[:], h: Huff&, limit: i64) {
    var count: i64[16]       = [0; 16];
    var a:     i64[HUFF_MAX] = [0; HUFF_MAX];
    lengths(freq, h, limit, count, a);
}

// huff_lengths, adding to count[l] the number of codes of length l, with a as
// its scratch.
fn lengths(freq: const u32[:], h: Huff&, limit: i64, count: i64[16]&, a: i64[HUFF_MAX]&) {
    assert(freq.len <= HUFF_MAX && limit <= 15);
    for i in HUFF_MAX { h.len[i] = 0; }
    // Each used symbol as its frequency above bit 9 and the symbol below, so
    // the order is total and the code depends on nothing but freq.
    var n = 0;
    for f, s in freq {
        if f > 0 {
            a[n] = (f as i64) << 9 | s;
            n++;
        }
    }
    if n < 2 {
        let s = if n == 1 { a[0] & 511 } else { 0 };
        h.len[s] = 1;
        h.len[if s == 0 { 1 } else { 0 }] = 1;
        count[1] += 2;
        return;
    }
    sort(a[..n]);

    // Above bit 9, a[..n] then holds the frequencies, then each internal
    // node's parent, then each internal node's depth, as in libdeflate's
    // build_tree. The symbols stay below, in their order.
    a[0] += a[1] >> 9 << 9;
    var root = 0;
    var leaf = 2;
    for next in 1..n - 1 {
        if leaf >= n || a[root] >> 9 < a[leaf] >> 9 {
            a[next] = a[root] >> 9 << 9 | (a[next] & 511);
            a[root] = next << 9 | (a[root] & 511);
            root++;
        } else {
            a[next] = a[leaf] >> 9 << 9 | (a[next] & 511);
            leaf++;
        }
        if leaf >= n || (root < next && a[root] >> 9 < a[leaf] >> 9) {
            a[next] += a[root] >> 9 << 9;
            a[root] = next << 9 | (a[root] & 511);
            root++;
        } else {
            a[next] += a[leaf] >> 9 << 9;
            leaf++;
        }
    }
    a[n - 2] &= 511;
    var i = n - 3;
    while i >= 0 {
        a[i] = ((a[a[i] >> 9] >> 9) + 1) << 9 | (a[i] & 511);
        i--;
    }

    // The number of leaves at each depth, those past the limit counted at it.
    var avail = 1;
    var depth = 0;
    root = n - 2;
    while avail > 0 {
        var used = 0;
        while root >= 0 && a[root] >> 9 == depth {
            used++;
            root--;
        }
        count[min(depth, limit)] += avail - used;
        avail = 2 * used;
        depth++;
    }

    // The Kraft sum in units of 2^-limit is 2^limit for a complete code. Each
    // step takes the deepest leaf above the limit down a level, puts a leaf
    // from the limit beside it, and lowers the sum by one.
    var kraft = 0;
    for l in 1..limit + 1 { kraft += count[l] << (limit - l); }
    while kraft > 1 << limit {
        var l = limit - 1;
        while count[l] == 0 { l--; }
        count[l]--;
        count[l + 1] += 2;
        count[limit]--;
        kraft--;
    }

    var k = 0;
    var l = limit;
    while l > 0 {
        for j in count[l] {
            h.len[a[k] & 511] = l as! u8;
            k++;
        }
        l--;
    }
}

// Sets each symbol's code from the lengths: the canonical code, in which codes
// of one length are consecutive in symbol order and shorter codes come first.
// Symbols from nsym on have no code.
fn huff_codes(h: Huff&, nsym: i64 = HUFF_MAX) {
    // Two counts, taking turns, so a run of one length doesn't make each
    // increment wait for the one before.
    var c0: i64[16] = [0; 16];
    var c1: i64[16] = [0; 16];
    let lens = h.len[..nsym];
    var i = 0;
    while i + 2 <= lens.len {
        c0[lens[i] & 15]++;
        c1[lens[i + 1] & 15]++;
        i += 2;
    }
    if i < lens.len { c0[lens[i] & 15]++; }
    for b in 16 { c0[b] += c1[b]; }
    codes(h, nsym, c0);
}

// Sets the codes of h.len[..nsym], whose lengths count holds: count[l] is the
// number of codes of length l, from 1 on.
fn codes(h: Huff&, nsym: i64, count: const i64[16]&) {
    let lens = h.len[..nsym];
    var next: u32[16] = [0; 16];
    var code: u32     = 0;
    for b in 2..16 {
        code = (code + count[b - 1] as! u32) << 1;
        next[b] = code;
    }
    for n, s in lens {
        if n > 0 {
            h.code[s] = reverse_bits(next[n], n) as! u16;
            next[n]++;
        }
    }
}

// The low n bits of code, reversed, for n up to 16.
fn reverse_bits(code: u32, n: i64) -> u32 {
    let r = (REV8[code & 255] as u32) << 8 | REV8[(code >> 8) & 255];
    return r >> (16 - n);
}

// Each byte with its bits reversed.
let REV8 = rev8_tab();

fn rev8_tab() -> u8[256] {
    var t: u8[256] = [0; 256];
    for i in 256 {
        var r = 0;
        for k in 8 { r |= ((i >> k) & 1) << (7 - k); }
        t[i] = r as! u8;
    }
    return t;
}
