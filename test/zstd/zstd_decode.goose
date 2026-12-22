// What zstd_decompress gives for whole frames, and what stays in `out`: the
// content after what was there, up to the limit exactly.
import std;
import compress from "../../";
import check from "../";

// Decodes f within the limit after a word already in `out`, and prints what it
// says and appends.
fn show(label: const u8[:], f: const u8[:], limit: i64) {
    var out: u8[>..] = [];
    out.append("kept ");
    let err = compress::zstd_decompress(f, out, limit);
    print(label, ": ", err, ", \"", out, "\"");
    assert(err == compress::DecodeError.None || out == "kept ");
}

fn back(label: const u8[:], data: const u8[:], level: i64) {
    let f = check::zstd(data, level);
    var out: u8[>..] = [];
    let err = compress::zstd_decompress(f, out, data.len);
    check::that(label, err == compress::DecodeError.None && out == data);
    if data.len > 0 {
        let short = compress::zstd_decompress(f, out, data.len - 1);
        check::that("  one byte short", short == compress::DecodeError.TooLarge && out == data);
    }
}

fn main() {
    let ab = check::zstd("ab");
    show("a raw block", ab, 100);
    show("an RLE block", check::zstd("aaaa"), 100);
    show("no content", check::zstd(""), 0);
    show("exactly the limit", ab, 2);
    show("over the limit", ab, 1);
    show("over a limit of 0", ab, 0);

    // One after another, with a skippable frame of 3 bytes between.
    var two: u8[>..] = [];
    two.append(ab);
    for b in [0x5F, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 1, 2, 3] { two.push(b as! u8); }
    two.append(check::zstd("cd"));
    show("two frames", two, 100);
    show("two frames, the limit for one", two, 2);

    // Compressed blocks, with sequences and with literals alone, by each of the
    // encoder's levels that differ.
    var text: u8[>..] = [];
    var r = rng { 7 };
    let words = ["info ", "request ", "id=", "took ", "ms\n"];
    while text.len < 300000 {
        text.append(words[r.rand_int(5)]);
        text.push((48 + r.rand_int(10)) as! u8);
    }
    var noise: u8[>..] = [];
    for _ in 200000 { noise.push((r.rand_int(16) * r.rand_int(16)) as! u8); }
    for level in [1, 3] {
        print("level ", level);
        back("words", check::five_byte_words(), level);
        back("300 KB of text", text, level);
        back("200 KB of literals", noise, level);
        back("repeats at 32768", check::far_repeats(), level);
    }
}
