# Changelog

What each tag adds. Earlier tags are described by their commits and
[results history](docs/results-history.md).

## v0.1.8 (2026-12-24)

One-shot gzip and zstd decoders, with a limit on their output, for data that may be
damaged or hostile.

- `compress::gzip_decompress(data, out, limit)` decodes gzip members, for bodies that
  clients send compressed. It appends at most `limit` bytes, checks each member's CRC-32
  and size, and answers with a `compress::DecodeError`, as `zstd_decompress` does. On an
  M1 Pro, log lines as JSON and as OTLP run at 1.2 to 1.3 GB/s, 0.89 to 0.95 of
  libdeflate's rate, and four Silesia files at 0.4 to 2.0 GB/s, 0.85 to 0.98 of it
  ([results](docs/results.md#gzip-decoding)).
- `compress::zstd_decompress(data, out, limit)` decodes zstd frames: any that RFC 8878
  describes but those that need a dictionary, with the checksum checked. It appends at
  most `limit` bytes, and says what was wrong as a `compress::DecodeError`, with `out`
  as it was. On an M1 Pro, JSON log lines in 256 KB frames run at 1.6 to 2.1 GB/s, 0.83
  to 0.90 of libzstd's rate, and four Silesia files at 0.8 to 2.1 GB/s, 0.88 to 0.97 of
  it ([results](docs/results.md#zstd-decoding)).

The encoders give v0.1.7's output byte for byte.

## v0.1.7 (2026-12-17)

Level 1, the level HTTP servers use for responses, is faster and smaller on small JSON
bodies. On a Ryzen 7 5800X3D under WSL2 (kernel 6.18), GCC 15.2 at `-O3
-march=native`, against v0.1.6, in µs a call on the bodies in `bench/json/`:

| Level | `json25` | `json40` | `json50` |
|---|---:|---:|---:|
| 1, µs | 8.46 → 7.83 | 10.91 → 10.23 | 13.04 → 11.77 |
| 1, bytes | 1,018 → 993 | 1,424 → 1,370 | 1,693 → 1,628 |

([results](docs/results-history.md#level-1-lazy-at-depth-1))

- Level 1 is lazy at depth 1 and nice length 16, and hashes no position inside a match,
  where it was greedy along the chains at depth 8. It compares only the newest
  candidate, at a position and the one after it. On Silesia it runs 11 to 42 percent
  faster on every file, with 3.3 percent more output in total (`xml` 11.4 percent).
- Level 1's and level 2's matchers are one C loop in `shim/deflate.c`, specialized
  for each.

Levels 0 and 2 to 9, and zstd, give v0.1.6's output byte for byte. The API is
v0.1.6's.

## v0.1.6 (2026-12-11)

Faster DEFLATE for small HTTP responses, such as 4 to 8 KB JSON bodies. On an M1 Pro
with GCC 16 and Apple clang 21 at `-O3 -mcpu=native`, against v0.1.5, in µs a call on
the bodies in `bench/json/`:

| Level | `json25` | `json40` | `json50` | Bytes then | Bytes now |
|---|---:|---:|---:|---:|---:|
| 1, GCC | 9.69 → 7.65 | 13.16 → 10.07 | 15.83 → 11.96 | 1,008, 1,420, 1,703 | 1,018, 1,424, 1,693 |
| 1, clang | 9.21 → 7.37 | 12.58 → 9.75 | 15.08 → 11.62 | | |
| 2, GCC | 14.12 → 7.95 | 20.31 → 10.44 | 24.85 → 12.23 | 1,001, 1,406, 1,689 | 966, 1,326, 1,574 |
| 2, clang | 12.78 → 7.47 | 18.21 → 9.93 | 21.90 → 11.60 | | |
| 6, GCC | 20.07 → 19.33 | 31.03 → 30.73 | 39.44 → 38.98 | the same | |
| 6, clang | 18.41 → 17.42 | 27.81 → 26.90 | 35.13 → 34.35 | the same | |

Level 1 takes 20 to 24 percent less time, level 2 42 to 51 percent with 3 to 7 percent
fewer bytes, and level 6 1 to 5 percent; the 100-byte body 22 to 30 percent less at
levels 1, 2, and 6 (load 4.1 to 5.7, the best of 5 alternating rounds;
[results](docs/results-history.md#task-005-v016-against-v015)).

- Level 1 is zlib's level 2: greedy along the hash chains at depth 8 and nice length
  16, hashing inside matches of up to 5 bytes, in place of libdeflate's 2-entry hash
  buckets. Its output on the bodies stays within 1 percent of v0.1.5's. On larger
  input it trades: on Silesia with GCC it runs 11 to 32 percent slower on six files of
  twelve and 6 to 15 percent faster on `nci`, `osdb`, and `xml`, with 0.9 percent
  more output in total, and input that repeats in long runs comes out up to 3.9 times
  larger ([decisions](docs/decisions.md#settled)).
- Level 2 is mojo-http's: lazy at depth 4 and nice length 16, hashing inside matches
  of up to 6 bytes, in place of libdeflate's greedy level 2. On Silesia with GCC it
  runs 7 to 60 percent faster on every file, with 1.1 percent more output in total.
- Both matchers are C in `shim/deflate.c`, with the search forced inline and
  `match_len`'s loops kept scalar under GCC 14 and up, which vectorized them.
- Blocks cost less to end: the Huffman length pass counts the lengths as it makes
  them; its scratch, the codes, the header, and the symbol coder's buffer live in the
  encoder rather than in locals zeroed at each block; and the symbol coder stores up
  to 3 literals at once. An encoder grows by 10,296 bytes, to 470,702.
- The window fills and slides with `move_from`, a `memmove`, where GCC copied a byte at
  a time.
- Programs built with `goose build --debug` no longer abort at start in zstd's cost
  table, and the shim reads its `u32` slices at any alignment, so UBSan passes
  (issue #1). Every test's `-O0` run has Goose's debug checks.
- GitHub Actions runs the tests on Linux, macOS, and Windows.

Levels 0 and 3 to 9, and zstd, give v0.1.5's output byte for byte. The API is
v0.1.5's.

## v0.1.5 (2026-12-10)

- Builds with Goose `v2026.6` without warnings: `copy_from` for `copy_into`, and each
  `extern fn` names its C symbol after the signature.
- Licensed under MIT or Apache-2.0.

The API and the output are v0.1.4's.

## v0.1.4 (2026-10-23)

- DEFLATE level 1's matcher and the symbol coder every level writes blocks with are C,
  `shim/deflate.c`, built through `compress.build`, with the Goose code's algorithm step
  for step. With gcc 15.2 `-O3 -march=native` on a Ryzen 7 5800X3D under WSL2, level 1
  takes 12 to 15 percent off the 4 to 8 KB JSON bodies and runs 9 to 22 percent faster
  on Silesia; levels 6 and 9 are unchanged within noise
  ([results](docs/results-history.md#level-1-and-the-symbol-coder-in-c)).
- The package's encoders stay its own, with C where C measures faster, and no proxy to
  libdeflate or zlib-ng ([decisions](docs/decisions.md#settled)).
- `test/run_tests.py` compiles the shims `compress.build` lists, into a directory of
  their own: under MSVC, `checksums/crc32`'s object had replaced `shim/crc32.c`'s.

The output is v0.1.3's, byte for byte, on every input and level measured.

## v0.1.3 (2026-10-23)

- CRC-32 folds 64 bytes and up with the CPU's carryless multiply, PCLMULQDQ on x86-64
  and PMULL on arm64, in `shim/crc32.c`, built through `compress.build`; other CPUs,
  and `GOOSE_COMPRESS_PORTABLE=1`, keep the Goose tables
  ([decisions](docs/decisions.md#settled)). With gcc on a Ryzen 7 5800X3D, level 0 runs
  2.8 times as fast on `dickens` and 35 to 38 percent faster on the 4 to 8 KB JSON
  bodies, and level 1 is 4 to 6 percent faster on the bodies. With Apple clang on an M1
  Pro, level 0 runs 4.0 times as fast on `dickens`, and level 1 takes 8 to 10 percent
  less time on the bodies ([results](docs/results-history.md#crc-32-on-pmull)).
- `load32` is an `inline fn`. With gcc on the Ryzen, it takes 21 to 29 percent off the
  JSON bodies at levels 1 and 6 and gives 12 to 20 percent more MB/s on Silesia. With
  Apple clang on the M1 Pro it costs 3 to 15 percent at levels 6 and 9; task 008 looks
  for a form that wins under both
  ([results](docs/results-history.md#level-1s-load32-and-next-bucket-with-gcc)).
- Together, in Plod's HttpArena entry on the Ryzen under WSL2, the two take json-comp
  from 77.5K to 93.0K requests a second at 4,096 connections (+20%), and CPU per
  request from 34.4 to 28.7 µs, against Aegon's 113.4K and 23.8 µs.
- `bench/compare.sh` times builds of the package against each other on the small JSON
  bodies in `bench/json/` and on Silesia, and checks their output is the same;
  `bench/run.sh` times the bodies too, and `test/deflate/json_bodies.goose` checks their
  gzip sizes.

The output is v0.1.2's, byte for byte, on every input and level measured.
