# 009: A zstd decoder

Status: in-progress

A program that stores data as zstd chunks, such as log lines in chunks of 256 KB, needs
them back: fast, checked, and with a limit, so a damaged or hostile chunk gives an error
and nothing worse. One-shot, buffer to buffer. Streaming, dictionaries, and DEFLATE
are out ([decisions](../docs/decisions.md#settled), 2026-12-22).

## Acceptance criteria

- [x] `compress::zstd_decompress` decodes every frame RFC 8878 describes without a
      dictionary, checks the checksum, and appends at most the caller's limit
- [x] Too large, truncated, damaged, and unsupported are errors a caller can tell apart,
      and leave `out` as it was
- [x] Round trips of the package's encoder and of libzstd's levels, windows, and flags,
      in `scripts/test.sh`
- [x] Compared with libzstd on damaged frames under the address sanitizer
      (`scripts/fuzz.sh`), each difference explained in `docs/development.md`
- [x] Measured against libzstd on JSON log lines in 256 KB chunks and on Silesia files,
      on the M1 Pro (`docs/results.md`)
- [ ] `scripts/test.sh`, `scripts/fuzz.sh`, and `bench/decode.sh` on x86-64, and
      `scripts/test.sh` on Linux and Windows
