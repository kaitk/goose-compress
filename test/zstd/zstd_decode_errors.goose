// The error each kind of bad input gives, with nothing left in `out`, and that
// a frame that claims or expands to much stops at the limit.
import std;
import compress from "../../";
import check from "../";

fn show(label: const u8[:], f: const u8[:], limit: i64 = 1000) {
    var out: u8[>..] = [];
    let err = compress::zstd_decompress(f, out, limit);
    print(label, ": ", err);
    assert(err != compress::DecodeError.None && out.len == 0);
}

// A frame of these bytes after the magic number.
fn frame(rest: const i64[:]) -> u8[>..] {
    var f: u8[>..] = [];
    for b in [0x28, 0xB5, 0x2F, 0xFD] { f.push(b as! u8); }
    for b in rest { f.push(b as! u8); }
    return f;
}

fn main() {
    show("nothing", "");
    show("gzip", [0x1F as u8, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3]);
    show("a wrong checksum", frame([4, 0x38, 0x11, 0, 0, 0x61, 0x62, 0x61, 0x4A, 0xD0, 0x93]));
    show("too little content", frame([0x20, 3, 0x11, 0, 0, 0x61, 0x62]));
    show("more content than it says", frame([0x20, 1, 0x11, 0, 0, 0x61, 0x62]));
    show("a reserved block type", frame([0, 0x38, 0x17, 0, 0, 0x61, 0x62]));
    show("a block over its window", frame([0, 0, 0x0B, 0x20, 0, 0x61]), 10000);
    show("bytes after the frame", frame([0, 0x38, 0x01, 0, 0, 1, 2, 3, 4]));
    show("a dictionary", frame([1, 0x38, 7, 1, 0, 0]));
    show("the reserved bit", frame([8, 0x38, 1, 0, 0]));

    // 2^63 - 1 bytes, and more than an i64 holds.
    show("a huge size", frame([0xE0, 255, 255, 255, 255, 255, 255, 255, 127, 1, 0, 0]));
    show("a larger one", frame([0xE0, 255, 255, 255, 255, 255, 255, 255, 255, 1, 0, 0]));
    // 1,000 RLE blocks of 128 KB, 4 bytes each.
    var bomb = frame([0, 0x38]);
    for i in 1000 {
        for b in [if i == 999 { 3 } else { 2 }, 0, 0x10, 0x61] { bomb.push(b as! u8); }
    }
    show("a bomb", bomb, 1000000);

    // Every part of a frame with a compressed block, of its literals and its
    // sequences, and each change of one byte: the checksum finds what the
    // format lets by, and nothing reads or writes out of bounds.
    let words = check::five_byte_words();
    let f = check::zstd(words, 3);
    var out: u8[>..] = [];
    var cut = 0;
    for n in f.len {
        if compress::zstd_decompress(f[..n], out, 1000) == compress::DecodeError.Truncated { cut++; }
    }
    check::eq("parts that are truncated", cut, f.len);
    var caught = 0;
    for i in f.len {
        for x in 1..256 {
            var g: u8[>..] = [];
            g.append(f);
            g[i] = ((g[i] as i64) ^ x) as! u8;
            let err = compress::zstd_decompress(g, out, 1000);
            if err != compress::DecodeError.None { caught++; }
            else { assert(out == words); out.clear(); }
        }
    }
    assert(out.len == 0);
    print("changed bytes that give an error: ", caught, " of ", 255 * f.len);
}
