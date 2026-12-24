# 010: A gzip decoder

Status: in-progress

HTTP clients send compressed request bodies: the OpenTelemetry Collector compresses with
gzip by default. A server needs them decoded within a limit, and a damaged or hostile body
to give an error and nothing worse. One-shot, buffer to buffer, as task 009's zstd decoder.
Streaming, zlib, and raw DEFLATE are out ([decisions](../docs/decisions.md#settled),
2026-12-24).

## Acceptance criteria

- [x] `compress::gzip_decompress` decodes stored, fixed, and dynamic blocks, every optional
      header field, and several members, checks CRC-32 and size, and appends at most the
      caller's limit
- [x] Each error is one a caller can tell apart, and leaves `out` as it was
- [x] Round trips of the package's encoder, and members from zlib and the `gzip` command,
      in `scripts/test.sh`
- [x] Compared with zlib on damaged members under the address sanitizer
      (`FORMAT=gzip scripts/fuzz.sh`), with no difference
- [x] Measured against libdeflate and zlib-ng on log lines, OTLP, and Silesia files, on
      the M1 Pro (`docs/results.md`)
- [ ] `scripts/test.sh`, `FORMAT=gzip scripts/fuzz.sh`, and `FORMAT=gzip bench/decode.sh` on
      x86-64, and `scripts/test.sh` on Linux and Windows
