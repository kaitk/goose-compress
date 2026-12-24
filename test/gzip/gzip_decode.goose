// What gzip_decompress gives for whole members, and what stays in `out`: the
// content after what was there, up to the limit exactly.
import std;
import compress from "../../";
import check from "../";

// Decodes f within the limit after a word already in `out`, and prints what it
// says and appends.
fn show(label: const u8[:], f: const u8[:], limit: i64) {
    var out: u8[>..] = [];
    out.append("kept ");
    let err = compress::gzip_decompress(f, out, limit);
    print(label, ": ", err, ", \"", out, "\"");
    assert(err == compress::DecodeError.None || out == "kept ");
}

fn back(label: const u8[:], data: const u8[:], level: i64) {
    let f = check::gzip(data, level);
    var out: u8[>..] = [];
    let err = compress::gzip_decompress(f, out, data.len);
    check::that(label, err == compress::DecodeError.None && out == data);
    let short = compress::gzip_decompress(f, out, data.len - 1);
    check::that("  one byte short", short == compress::DecodeError.TooLarge && out == data);
    let over = compress::gzip_decompress(f, out, data.len + 1);
    check::that("  one byte over", over == compress::DecodeError.None && out.len == 2 * data.len);
}

fn main() {
    let ab = check::gzip("ab", 6);
    show("a fixed block", ab, 100);
    show("a stored block", check::gzip("ab", 0), 100);
    show("no content", check::gzip("", 6), 0);
    show("exactly the limit", ab, 2);
    show("over the limit", ab, 1);
    show("over a limit of 0", ab, 0);

    // One after another, the second with every optional field: FTEXT, an extra
    // field of 300 bytes, a name, a comment, and the header's own checksum.
    var two: u8[>..] = [];
    two.append(ab);
    let head = two.len;
    for b in [0x1F, 0x8B, 8, 31, 1, 2, 3, 4, 0, 3, 44, 1] { two.push(b as! u8); }
    two.push_n(0, 300);
    two.append("name");
    two.push(0);
    two.append("comment");
    two.push(0);
    let crc = compress::crc32(0, two[head..]);
    two.push(crc as! u8);
    two.push((crc >> 8) as! u8);
    let cd = check::gzip("cd", 6);
    two.append(cd[10..]);
    show("two members", two, 100);
    show("two members, the limit for one", two, 2);

    var text: u8[>..] = [];
    var r = rng { 7 };
    let words = ["info ", "request ", "id=", "took ", "ms\n"];
    while text.len < 300000 {
        text.append(words[r.rand_int(5)]);
        text.push((48 + r.rand_int(10)) as! u8);
    }
    var noise: u8[>..] = [];
    for _ in 200000 { noise.push((r.rand_int(16) * r.rand_int(16)) as! u8); }
    for level in [0, 1, 6, 9] {
        print("level ", level);
        back("words", check::five_byte_words(), level);
        back("300 KB of text", text, level);
        back("200 KB of literals", noise, level);
        back("repeats at 32768", check::far_repeats(), level);
    }
}
