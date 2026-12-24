// The gzip decoder (RFC 1952) and the DEFLATE one inside it (RFC 1951): whole
// members in, their content out, up to a limit the caller sets. It trusts
// nothing in its input: every length is checked against what holds it, a
// distance against what the member has decoded, and a Huffman code against the
// lengths that define it.
namespace compress;

import std;
import .checksum;
import .decode;
import .deflate;
import .huffman;

// The next LIT_BITS or DIST_BITS bits index a code's table. Codes longer than
// that share an entry, which names a second table after the first, indexed by
// the rest of their bits. At these widths a complete code of 286 or 30 symbols
// takes at most 2,340 or 400 entries. The sizes are the next power of two, so a
// masked index is always in the table.
let LIT_BITS = 11;
let DIST_BITS = 8;
let LIT_SIZE = 4096;
let DIST_SIZE = 512;
// The code of the code lengths, whose own are at most 7 bits (§3.2.7).
let CL_BITS = 7;
let CL_CODES = 19;
let CODE_MAX = 15;

// A table's entry. From bit 16 it holds a literal, or a length or distance
// before its extra bits are added. Its low byte is how many bits the symbol
// takes, extra bits included, and bits 8 to 11 how many of them are its code's.
// DEC_LIT marks a literal, and DEC_OTHER what is no literal, length, or distance:
//
// - with DEC_SUB, a second table, whose start is from bit 16 and whose width
//   is in bits 8 to 11
// - with DEC_END, the end of the block
// - alone, bits that stand for nothing, which damage the stream
let DEC_LIT:   u32 = 1 << 15;
let DEC_OTHER: u32 = 1 << 14;
let DEC_SUB:   u32 = 1 << 13;
let DEC_END:   u32 = 1 << 12;

// Content is decoded this much at a time, so `out` grows, and the checksum
// follows, in steps that stay in the CPU's caches.
let GZIP_STEP = 1 << 16;
// What one round of inflate_codes writes at most, from where it starts: two
// literals and the longest match, whose copy runs on.
let ROUND_MAX = 2 + MAX_MATCH + COPY_SLACK;

// A block's codes for its literals and lengths, and for its distances.
struct Codes {
    lit:  u32[LIT_SIZE],
    dist: u32[DIST_SIZE],
}

struct GzipDecoder {
    // By the block's type less 1: the fixed codes (§3.2.6), which are built with
    // the decoder, and a dynamic block's.
    codes: Codes[2],
    cl:    u32[1 << CL_BITS],
    // The lengths of the codes being built.
    lens: u8[HUFF_MAX + 32],
}

// Kept from the first call on, one for each program instance, as compress's.
var GZIP_DECODER: GzipDecoder[>..];

// Decodes the gzip members in `data`, one after another, and appends their
// content to `out`: at most `limit` bytes, however much they expand to. Each
// one's CRC-32 and size are checked. On an error, `out` is as it was.
fn gzip_decompress(data: const u8[:], out: u8[>..]&, limit: i64) -> DecodeError {
    assert(limit >= 0);
    if GZIP_DECODER.len == 0 {
        GZIP_DECODER.push(GzipDecoder { codes: [Codes { .. }, Codes { .. }], .. });
        fixed_codes(GZIP_DECODER[0]);
    }
    let start = out.len;
    let n, err = gzip_members(GZIP_DECODER[0], data, out, limit);
    out.resize(start + n);
    return err;
}

// The content's length, or 0 and what's wrong, which the functions below
// return from here. `out` may be left longer than the content.
fn gzip_members(d: GzipDecoder&, data: const u8[:], out: u8[>..]&,
                limit: i64) -> i64, DecodeError {
    let start = out.len;
    guard data.len > 0 else { return 0, DecodeError.Truncated; }
    var at = 0;
    var n = 0;
    while at < data.len {
        let used, made = gzip_member(d, data, gzip_header(data, at), out, start + n, limit - n);
        at = used;
        n += made;
    }
    return n, DecodeError.None;
}

fn gzip_damaged() {
    return 0, DecodeError.Damaged from gzip_members;
}

fn gzip_truncated() {
    return 0, DecodeError.Truncated from gzip_members;
}

// Checks the member header at `from` (RFC 1952 §2.3), and returns where it ends.
fn gzip_header(data: const u8[:], from: i64) -> i64 {
    for id, i in [0x1F, 0x8B] {
        guard from + i < data.len else { gzip_truncated(); }
        guard data[from + i] == id else { gzip_damaged(); }
    }
    var at = from + 10;
    guard at <= data.len else { gzip_truncated(); }
    let flags = data[from + 3];
    guard data[from + 2] == 8 && flags & 0xE0 == 0 else {
        return 0, DecodeError.Unsupported from gzip_members;
    }
    // FEXTRA, then FNAME and FCOMMENT, which end at a zero byte.
    if flags & 4 != 0 {
        guard at + 2 <= data.len else { gzip_truncated(); }
        at += 2 + (data[at] as i64) + ((data[at + 1] as i64) << 8);
    }
    for flag in [8, 16] {
        guard flags & flag != 0 else { continue; }
        while at < data.len && data[at] != 0 { at++; }
        at++;
    }
    guard at <= data.len else { gzip_truncated(); }
    // FHCRC: the low half of the header's CRC-32.
    if flags & 2 != 0 {
        guard at + 2 <= data.len else { gzip_truncated(); }
        let want = data[at] | (data[at + 1] as u32) << 8;
        guard crc32(0, data[from..at]) & 0xFFFF == want else { gzip_damaged(); }
        at += 2;
    }
    return at;
}

// Decodes the DEFLATE stream at `from` to out[base..] and checks the trailer
// after it. Returns where that ends and the content's length, at most `limit`.
fn gzip_member(d: GzipDecoder&, data: const u8[:], from: i64, out: u8[>..]&, base: i64,
               limit: i64) -> i64, i64 {
    let step = min(GZIP_STEP, 8 * data.len);
    var crc: u32 = 0;
    var p = 8 * from;
    var n = 0;
    loop {
        let head = low_bits(data, p);
        let kind = (head >> 1) & 3;
        p += 3;
        if kind == 0 {
            let at = (p + 7) >> 3;
            guard at + 4 <= data.len else { gzip_truncated(); }
            let len = data[at] + ((data[at + 1] as i64) << 8);
            guard len ^ 0xFFFF == data[at + 2] + ((data[at + 3] as i64) << 8) else {
                gzip_damaged();
            }
            let end = at + 4 + len;
            guard end <= data.len else { gzip_truncated(); }
            guard len <= limit - n else { return 0, DecodeError.TooLarge from gzip_members; }
            grow_to(out, base + n + len);
            out[base + n..base + n + len].move_from(data[at + 4..end]);
            crc = crc32(crc, data[at + 4..end]);
            n += len;
            p = 8 * end;
        } else {
            guard kind < 3 else { gzip_damaged(); }
            if kind == 2 { p = dynamic_codes(d, data, p); }
            loop {
                let size = base + min(limit, n + step) + ROUND_MAX;
                grow_to(out, size);
                let w = out[base..size];
                let q, m, done = inflate_codes(d.codes[kind - 1], data, p, w, n);
                guard m <= limit else { return 0, DecodeError.TooLarge from gzip_members; }
                crc = crc32(crc, w[n..m]);
                p = q;
                n = m;
                if done { break; }
            }
        }
        if head & 1 == 1 { break; }
    }
    let at = (p + 7) >> 3;
    guard at + 8 <= data.len else { gzip_truncated(); }
    let want = load64(data, at);
    guard want & 0xFFFFFFFF == crc && (want >> 32) as! i64 == n & 0xFFFFFFFF else { gzip_damaged(); }
    return at + 8, n;
}

// The bits of data from bit p on, 57 of them or more. The trailer's 8 bytes
// follow every part of a stream, so where they aren't there the input ends
// early.
inline fn low_bits(data: const u8[:], p: i64) -> u64 {
    let at = p >> 3;
    guard at >= 0 && at <= data.len - 8 else { gzip_truncated(); }
    return load64_inline(data, at) >> (p & 7) as! u64;
}

// Fills x, which holds the next `have` bits of a block, those before data[at],
// from its lowest bit up. e is the entry that x indexed before the call.
//
// While 8 bytes are left at `at`, x comes out with 64 valid bits, though `have`
// counts only whole bytes, 56 to 63: the rest are loaded again next time. A
// round takes at most 48, so its last look-up, of 11 more, is good before the
// next refill. Nearer the end, x gets the 57 bits or more that one load gives,
// too few for that, so e is looked up again.
inline fn refill(c: const Codes&, data: const u8[:], x: u64&, have: i64&, at: i64&, e: u32&) {
    if at >= 0 && at <= data.len - 8 {
        x |= load64_inline(data, at) << (have & 63) as! u64;
        at += (63 - have) >> 3;
        have |= 56;
    } else {
        have += 8 * (data.len - at);
        at = data.len;
        x = low_bits(data, 8 * at - have);
        e = c.lit[x & ((1 << LIT_BITS) - 1)];
    }
}

inline fn low(x: u64, n: u32) -> i64 {
    return (x & ((1 as u64 << n) - 1)) as! i64;
}

// Decodes a block's symbols, which stand at bit p0, to w[n..]. Returns the bit
// after the last one, how much w holds, and whether the block ended. It stops
// early once w holds more than all but its last ROUND_MAX bytes.
fn inflate_codes(c: const Codes&, data: const u8[:], p0: i64, w: u8[:],
                 n: i64) -> i64, i64, bool {
    assert(n >= 0);
    var o = n;
    var x = low_bits(data, p0);
    var have = 56 - (p0 & 7);
    var at = (p0 >> 3) + 7;
    var e = c.lit[x & ((1 << LIT_BITS) - 1)];
    refill(c, data, x, have, at, e);
    // Each round starts with 57 valid bits or more in x, and their entry in e.
    while o <= w.len - ROUND_MAX {
        // A round is up to two literals and what follows them: a match, whose
        // codes and extra bits take up to 48 bits, or another literal.
        if e & DEC_LIT != 0 {
            w[o] = (e >> 16) as! u8;
            o++;
            have -= e & 255;
            x >>= e & 63;
            e = c.lit[x & ((1 << LIT_BITS) - 1)];
            if e & DEC_LIT != 0 {
                w[o] = (e >> 16) as! u8;
                o++;
                have -= e & 255;
                x >>= e & 63;
                e = c.lit[x & ((1 << LIT_BITS) - 1)];
            }
            refill(c, data, x, have, at, e);
        }
        if e & (DEC_LIT | DEC_OTHER) != 0 {
            if e & DEC_SUB != 0 {
                have -= LIT_BITS;
                x >>= LIT_BITS;
                e = c.lit[((e >> 16) + low(x, (e >> 8) & 15)) & (LIT_SIZE - 1)];
            }
            if e & DEC_LIT != 0 {
                w[o] = (e >> 16) as! u8;
                o++;
                have -= e & 255;
                x >>= e & 63;
                e = c.lit[x & ((1 << LIT_BITS) - 1)];
                refill(c, data, x, have, at, e);
                continue;
            }
            if e & DEC_OTHER != 0 {
                guard e & DEC_END != 0 else { gzip_damaged(); }
                return 8 * at - have + (e & 255), o, true;
            }
        }
        let len = (e >> 16) + (low(x, e & 255) >> ((e >> 8) & 15));
        have -= e & 255;
        x >>= e & 63;
        e = c.dist[x & ((1 << DIST_BITS) - 1)];
        if e & DEC_OTHER != 0 {
            if e & DEC_SUB != 0 {
                have -= DIST_BITS;
                x >>= DIST_BITS;
                e = c.dist[((e >> 16) + low(x, (e >> 8) & 15)) & (DIST_SIZE - 1)];
            }
            guard e & DEC_OTHER == 0 else { gzip_damaged(); }
        }
        let off = (e >> 16) + (low(x, e & 255) >> ((e >> 8) & 15));
        have -= e & 255;
        x >>= e & 63;
        // Done before the copy, so the CPU can run them side by side.
        e = c.lit[x & ((1 << LIT_BITS) - 1)];
        refill(c, data, x, have, at, e);
        let f = o - off;
        guard f >= 0 && f < o else { gzip_damaged(); }
        let end = o + len;
        if off >= 16 {
            copy16(w, o, w, f);
            copy16(w, o + 16, w, f + 16);
            if len > 32 { copy_on(w, o + 32, end, w, f + 32, end); }
        } else {
            copy_near(w, f, o, end);
        }
        o = end;
    }
    return 8 * at - have, o, false;
}

// What each symbol's entry holds but its code's length: the literals, the end
// of the block, and the lengths, then the distances (§3.2.5). The symbols the
// fixed codes give no meaning stand for nothing.
let LIT_ENTRY = lit_entries();
let DIST_ENTRY = dist_entries();
let CL_ENTRY = cl_entries();

fn lit_entries() -> u32[HUFF_MAX] {
    var t: u32[HUFF_MAX] = [DEC_OTHER; HUFF_MAX];
    for i in 256 { t[i] = DEC_LIT | (i as! u32) << 16; }
    t[END_BLOCK] |= DEC_END;
    // Four lengths' codes to each count of extra bits, but for the first 8,
    // which have none, and the last, which is MAX_MATCH alone.
    var base: u32 = MIN_MATCH;
    for k in 28 {
        let extra = (max(k / 4, 1) - 1) as! u32;
        t[257 + k] = base << 16 | extra;
        base += 1 as u32 << extra;
    }
    t[285] = MAX_MATCH << 16;
    return t;
}

fn dist_entries() -> u32[32] {
    var t:    u32[32] = [DEC_OTHER; 32];
    var base: u32     = 1;
    for k in DIST_CODES {
        let extra = (max(k / 2, 1) - 1) as! u32;
        t[k] = base << 16 | extra;
        base += 1 as u32 << extra;
    }
    return t;
}

fn cl_entries() -> u32[CL_CODES] {
    var t: u32[CL_CODES] = [0; CL_CODES];
    for &x, s in t { x = (s as! u32) << 16; }
    return t;
}

fn fixed_codes(d: GzipDecoder&) {
    for &n, s in d.lens[..HUFF_MAX] {
        n = if s < 144 { 8 } else if s < 256 { 9 } else if s < 280 { 7 } else { 8 };
    }
    code_table(d.codes[0].lit, d.lens[..HUFF_MAX], LIT_ENTRY, LIT_BITS);
    for &n in d.lens[..32] { n = 5; }
    code_table(d.codes[0].dist, d.lens[..32], DIST_ENTRY, DIST_BITS);
}

// Reads the codes a dynamic block starts with (§3.2.7), at bit p0, into
// d.codes[1], and returns the bit after them.
fn dynamic_codes(d: GzipDecoder&, data: const u8[:], p0: i64) -> i64 {
    var x = low_bits(data, p0);
    let nlit = 257 + low(x, 5);
    let ndist = 1 + low(x >> 5, 5);
    let ncl = 4 + low(x >> 10, 4);
    guard nlit <= LIT_CODES && ndist <= DIST_CODES else { gzip_damaged(); }
    var p = p0 + 14;
    x = low_bits(data, p);
    for &n in d.lens[..CL_CODES] { n = 0; }
    for k in ncl { d.lens[CL_ORDER[k]] = low(x >> (3 * k) as! u64, 3) as! u8; }
    p += 3 * ncl;
    guard code_table(d.cl, d.lens[..CL_CODES], CL_ENTRY, CL_BITS) == CodeKind.Complete else {
        gzip_damaged();
    }

    let total = nlit + ndist;
    var i = 0;
    while i < total {
        x = low_bits(data, p);
        let e = d.cl[x & ((1 << CL_BITS) - 1)];
        x >>= e & 63;
        p += e & 255;
        let s = e >> 16;
        if s < 16 {
            d.lens[i] = s as! u8;
            i++;
            continue;
        }
        // 16 repeats the last length, and 17 and 18 zeros.
        guard s > 16 || i > 0 else { gzip_damaged(); }
        let extra = CL_EXTRA[s - 16];
        let times = (if s == 18 { 11 } else { 3 }) + low(x, extra as! u32);
        p += extra;
        guard times <= total - i else { gzip_damaged(); }
        let v: u8 = if s == 16 { d.lens[i - 1] } else { 0 };
        for &n in d.lens[i..i + times] { n = v; }
        i += times;
    }
    // A block that can't end, and codes that zlib refuses too: a lone code may
    // be 1 bit long, and there may be no distance code, but no other code may
    // leave bits that mean nothing.
    guard d.lens[END_BLOCK] > 0 else { gzip_damaged(); }
    let lit = code_table(d.codes[1].lit, d.lens[..nlit], LIT_ENTRY, LIT_BITS);
    let dist = code_table(d.codes[1].dist, d.lens[nlit..total], DIST_ENTRY, DIST_BITS);
    guard lit != CodeKind.Wrong && dist != CodeKind.Wrong else { gzip_damaged(); }
    return p;
}

// What a code's lengths make: a code that gives all bits a meaning, one symbol of
// 1 bit or no symbol at all, or anything else, incomplete or impossible.
enum CodeKind { Complete, Lone, Wrong }

// Builds t, whose first 2^bits entries the next `bits` bits index, for the code
// whose symbols have these lengths (§3.2.2) and entries. In a Lone one, the bits
// that aren't the symbol's stand for nothing. A Wrong one isn't built.
fn code_table(t: u32[:], lens: const u8[:], entries: const u32[:], bits: i64) -> CodeKind {
    // Two counts, taking turns, as huff_codes keeps them.
    var count: i64[16] = [0; 16];
    var odd:   i64[16] = [0; 16];
    for i in lens.len / 2 {
        count[lens[2 * i] & 15]++;
        odd[lens[2 * i + 1] & 15]++;
    }
    if lens.len & 1 == 1 { count[lens[lens.len - 1] & 15]++; }
    for x, n in odd { count[n] += x; }
    // `left` is how many codes of n bits neither a symbol nor a shorter code
    // takes, and next[n] where the symbols of n bits start among all.
    var left = 1;
    var most = 0;
    var next: i64[16] = [0; 16];
    var at = 0;
    for n in 1..CODE_MAX + 1 {
        left = 2 * left - count[n];
        guard left >= 0 else { return CodeKind.Wrong; }
        if count[n] > 0 { most = n; }
        next[n] = at;
        at += count[n];
    }
    let size = 1 << bits;
    if left > 0 {
        guard at == 0 || (at == 1 && most == 1) else { return CodeKind.Wrong; }
        t[0] = DEC_OTHER;
        for n, s in lens {
            if n > 0 { t[0] = entries[s] + 0x101; }
        }
        t[1] = DEC_OTHER;
        for n in 1..bits { t[1 << n..2 << n].move_from(t[..1 << n]); }
        return CodeKind.Lone;
    }
    // The symbols by length, then in order, which is their codes' order.
    var syms: u16[HUFF_MAX] = [0; HUFF_MAX];
    for n, s in lens {
        guard n > 0 else { continue; }
        syms[next[n]] = s as! u16;
        next[n]++;
    }

    // Once it has the codes of up to n bits, t[..1 << n] is the table for n bits,
    // and two copies of it start the one for n + 1.
    var code: u32 = 0;
    var k = 0;
    for n in 1..min(most, bits) + 1 {
        let half = 1 << (n - 1);
        code <<= 1;
        if n > 1 { t[half..2 * half].move_from(t[..half]); }
        for _ in count[n] {
            t[reverse_bits(code, n)] = entries[syms[k]] + (0x101 * n) as! u32;
            code++;
            k++;
        }
    }
    if most <= bits {
        for n in most..bits { t[1 << n..2 << n].move_from(t[..1 << n]); }
        return CodeKind.Complete;
    }
    // Longer codes: those that share their first `bits` bits share a table, as
    // wide as the longest of them needs.
    var free = size;
    var sub = 0;
    var width = 0;
    var prefix = -1;
    for n in bits + 1..most + 1 {
        code <<= 1;
        for j in count[n] {
            let r = reverse_bits(code, n) as i64;
            if r & (size - 1) != prefix {
                prefix = r & (size - 1);
                width = n - bits;
                var room = (1 << width) - (count[n] - j);
                while room > 0 {
                    width++;
                    room = 2 * room - count[bits + width];
                }
                sub = free;
                free += 1 << width;
                t[prefix] = DEC_OTHER | DEC_SUB | (sub << 16 | width << 8) as! u32;
            }
            let e = entries[syms[k]] + (0x101 * (n - bits)) as! u32;
            var i = r >> bits;
            while i < 1 << width {
                t[sub + i] = e;
                i += 1 << (n - bits);
            }
            code++;
            k++;
        }
    }
    return CodeKind.Complete;
}
