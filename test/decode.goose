// Decodes many zstd or gzip inputs for scripts/roundtrip.py, scripts/decode.py,
// and scripts/decode_gzip.py, which check the results against what the inputs
// hold and what libzstd and zlib say.
//
//   decode zstd|gzip IN OUT
//
// IN holds, for each input, its size and the limit as i64s, then its bytes. OUT
// gets, for each, a byte for the DecodeError, in the enum's order, the
// content's size as an i64, and the content.
import std;
import os;
import compress from "../";

fn main() {
    let a = args();
    guard a.len == 4 && (a[1] == "zstd" || a[1] == "gzip") else {
        write_stderr("usage: decode zstd|gzip IN OUT\n");
        exit(2);
    }
    let gzip = a[1] == "gzip";
    var data: u8[>..] = [];
    guard read_file(a[2], data) else { write_stderr("can't read input\n"); exit(1); }
    var out: u8[>..] = [];
    var at = 0;
    while at < data.len {
        let size = get64(data, at);
        let limit = get64(data, at + 8);
        at += 16;
        let head = out.len;
        for _ in 9 { out.push(0); }
        let err = if gzip { compress::gzip_decompress(data[at..at + size], out, limit) }
                  else { compress::zstd_decompress(data[at..at + size], out, limit) };
        out[head] = match err {
            None => 0,
            Truncated => 1,
            Damaged => 2,
            TooLarge => 3,
            Dictionary => 4,
            Unsupported => 5,
        };
        let n = out.len - head - 9;
        for k in 8 { out[head + 1 + k] = ((n >> (8 * k)) & 255) as! u8; }
        at += size;
    }
    guard write_file(a[3], out) else { write_stderr("can't write output\n"); exit(1); }
}

fn get64(b: const u8[:], at: i64) -> i64 {
    var v: i64 = 0;
    for x, i in b[at..at + 8] { v |= (x as i64) << (8 * i); }
    return v;
}
