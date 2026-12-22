// The zstd decoder as the C functions test/fuzz_zstd.c calls, which
// scripts/fuzz.sh builds together.
import std;
import compress from "../";

var OUT: u8[>..];

// Decodes `data` into OUT and returns its DecodeError's number.
export fn goose_decode(data: const u8[:], limit: i64) -> i64 {
    OUT.clear();
    let err = compress::zstd_decompress(data, OUT, limit);
    return match err {
        None => 0,
        Truncated => 1,
        Damaged => 2,
        TooLarge => 3,
        Dictionary => 4,
        Unsupported => 5,
    };
}

export fn goose_content() -> const u8[:] {
    return OUT[..];
}

fn main() {}
