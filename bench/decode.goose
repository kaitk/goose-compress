// Times the package's zstd or gzip decoder on the frames or members of a pack,
// which bench/decode_ref.c writes and describes: RUNS runs over all of them,
// each decoded into the same array.
//
//   decode zstd|gzip PACK RUNS
//
// Prints the name goose, the content's and the pack's sizes, and the median
// and best rate in MB/s (10^6 bytes of content per second).
import std;
import os;
import compress from "../";

fn get32(b: const u8[:], at: i64) -> i64 {
    return b[at] | (b[at + 1] as i64) << 8 | (b[at + 2] as i64) << 16 | (b[at + 3] as i64) << 24;
}

fn main() {
    let a = args();
    guard a.len == 4 && (a[1] == "zstd" || a[1] == "gzip") else {
        write_stderr("usage: decode zstd|gzip PACK RUNS\n");
        exit(2);
    }
    let gzip = a[1] == "gzip";
    let runs, rok = parse_int(a[3]);
    guard rok && runs > 0 else { write_stderr("bad arguments\n"); exit(2); }
    var data: u8[>..] = [];
    guard read_file(a[2], data) else { write_stderr("can't read input\n"); exit(1); }
    var out:   u8[>..]  = [];
    var rates: f64[>..] = [];
    var total = 0;
    var packed = 0;
    for i in runs {
        total = 0;
        packed = 0;
        let t = clock_ns();
        var at = 0;
        while at < data.len {
            let size = get32(data, at);
            let len = get32(data, at + 4);
            out.clear();
            let from = data[at + 8..at + 8 + size];
            let err = if gzip { compress::gzip_decompress(from, out, len) }
                      else { compress::zstd_decompress(from, out, len) };
            guard err == compress::DecodeError.None && out.len == len else {
                print("frame at ", at, ": ", err);
                exit(1);
            }
            total += len;
            packed += size;
            at += 8 + size;
        }
        rates.push(total / ((clock_ns() - t) * 1e-9) / 1e6);
    }
    sort(rates);
    var line: u8[>..] = [];
    format(line, "goose ", total, " ", packed, " ");
    format_flt(line, rates[runs / 2], 1);
    line.push(' ');
    format_flt(line, rates[runs - 1], 1);
    print(line);
}
