// The error each kind of bad input gives, with nothing left in `out`, and that
// a member that expands to much stops at the limit.
import std;
import compress from "../../";
import check from "../";

fn show(label: const u8[:], f: const u8[:], limit: i64 = 1000) {
    var out: u8[>..] = [];
    let err = compress::gzip_decompress(f, out, limit);
    print(label, ": ", err);
    assert(err != compress::DecodeError.None && out.len == 0);
}

// A member of these bytes after a plain header, then 8 more for a trailer.
fn member(raw: const i64[:]) -> u8[>..] {
    var f: u8[>..] = [];
    for b in [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255] { f.push(b as! u8); }
    for b in raw { f.push(b as! u8); }
    f.push_n(0, 8);
    return f;
}

fn main() {
    show("nothing", "");
    show("zstd", check::zstd("ab"));
    var f = check::gzip("ab", 6);
    f[2] = 7;
    show("another method", f);
    f[2] = 8;
    f[3] = 32;
    show("a reserved flag", f);
    f[3] = 0;
    f[f.len - 8] ^= 1;
    show("a wrong checksum", f);
    f[f.len - 8] ^= 1;
    f[f.len - 1] ^= 1;
    show("a wrong size", f);
    f[f.len - 1] ^= 1;
    f.push(0);
    show("a byte after the member", f);

    show("a reserved block type", member([7, 0]));
    show("a stored block's wrong length", member([1, 1, 0, 0, 0, 97]));
    // Fixed blocks: a match of 3 at distance 1 with nothing before it, literal
    // 286, and distance 30 after a literal.
    show("a distance before the start", member([0x03, 0x02, 0x00]));
    show("a length that stands for nothing", member([0x1B, 0x03, 0x00]));
    show("a distance that stands for nothing", member([0x4B, 0x04, 0x3E, 0x00]));
    // Dynamic blocks: 287 literal codes, 31 distance codes, and code lengths'
    // codes that are too many and too few.
    show("too many literal codes", member([0xF5, 0, 0, 0]));
    show("too many distance codes", member([0x05, 0x1E, 0, 0]));
    show("an over-subscribed code", member([0x05, 0x20, 0x49, 0x92, 0, 0]));
    show("an incomplete code", member([0x05, 0, 0x02, 0, 0, 0]));

    // 10 MB of zeros, in 10 KB.
    var zeros: u8[>..] = [];
    zeros.push_n(0, 10000000);
    show("a bomb", check::gzip(zeros, 6), 1000000);

    // Every part of a member with a dynamic block, and each change of one byte:
    // the checksum finds what the format lets by, and nothing reads or writes
    // out of bounds.
    let words = check::two_words();
    let g = check::gzip(words, 6);
    check::eq("the block's type", (g[10] >> 1) & 3, 2);
    var out: u8[>..] = [];
    var cut = 0;
    for n in g.len {
        if compress::gzip_decompress(g[..n], out, 1000) == compress::DecodeError.Truncated { cut++; }
    }
    check::eq("parts that are truncated", cut, g.len);
    var caught = 0;
    for i in g.len {
        for x in 1..256 {
            var h: u8[>..] = [];
            h.append(g);
            h[i] = ((h[i] as i64) ^ x) as! u8;
            let err = compress::gzip_decompress(h, out, 1000);
            if err != compress::DecodeError.None { caught++; }
            else { assert(out == words); out.clear(); }
        }
    }
    assert(out.len == 0);
    print("changed bytes that give an error: ", caught, " of ", 255 * g.len);
}
