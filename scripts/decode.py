#!/usr/bin/env python3
"""Checks the zstd decoder against libzstd, which Python's compression.zstd is.

Runs build/decode (test/decode.goose) on frames libzstd writes, over its levels,
windows, and flags, sizes around the format's limits, and roundtrip.py's inputs,
and fails on content that isn't the input. The same frames under a limit one byte
short must be too large. Then damaged ones: every prefix of a few frames must be
truncated, a frame with any one bit changed must never give other content, and
frames that expand far past their size must stop at the limit.

    scripts/decode.py [DECODE] [--seed S]
"""

import argparse
import os
import random
import sys
import tempfile
from compression import zstd

from roundtrip import (ROOT, ZSTD_BLOCK_MAX, Failure, changing, decode_all, inputs,
                       json_doc, skewed, text)

P = zstd.CompressionParameter
LEVELS = [-100, -7, -1, *range(1, 23)]
SIZES = [0, 1, 2, 3, 31, 32, 33, 255, 256, 257, 1023, 1024, 1025, 65791, 65792,
         ZSTD_BLOCK_MAX - 1, ZSTD_BLOCK_MAX, ZSTD_BLOCK_MAX + 1, 3 * ZSTD_BLOCK_MAX]
MAGIC = b"\x28\xb5\x2f\xfd"


def frame(data, level=3, stream=0, **options):
    """A frame of data, with a checksum unless options turn it off; with
    `stream`, written that many bytes at a time, so it gives no size, and
    flushed after each."""
    c = zstd.ZstdCompressor(options={P.compression_level: level, P.checksum_flag: 1,
                                     **{P[k]: v for k, v in options.items()}})
    if not stream:
        return c.compress(data, c.FLUSH_FRAME)
    out = [c.compress(data[at:at + stream], c.FLUSH_BLOCK)
           for at in range(0, len(data), stream)]
    return b"".join(out) + c.flush()


def skippable(n, k=0):
    return (0x184D2A50 + k).to_bytes(4, "little") + n.to_bytes(4, "little") + bytes(n)


def good():
    """Yields a name, a frame or several, and their content."""
    r = random.Random(1)
    mixed = changing(random.Random(6))
    for name, data, _, _ in inputs():
        for level in (-7, 1, 3, 6, 12, 19):
            yield f"{name}, level {level}", frame(data, level), data
    for level in LEVELS:
        yield f"changing statistics, level {level}", frame(mixed, level), mixed
        yield f"skewed bytes, level {level}", frame(skewed(r, 5000), level), None
    for n in SIZES:
        for name, data in (("text", text(n)), ("random", r.randbytes(n)), ("zeros", bytes(n)),
                           ("JSON", (json_doc() * 5)[:n])):
            for level in (1, 3, 19):
                yield f"{n} bytes of {name}, level {level}", frame(data, level), data
            yield f"{n} bytes of {name}, streamed", frame(data, 3, stream=n // 3 + 1), data
    big = (mixed + r.randbytes(100_000) + text(300_000)) * 5
    for level in (1, 3, 9):
        yield f"{len(big)} bytes, level {level}", frame(big, level), big
    yield "a long window", frame(big, 3, window_log=27, enable_long_distance_matching=1), big
    for window in (10, 11, 15, 17, 20):
        yield f"window 2^{window}", frame(big[:400_000], 5, window_log=window), big[:400_000]
        yield (f"window 2^{window}, streamed",
               frame(mixed, 5, stream=70_000, window_log=window), mixed)
    yield "no checksum", frame(mixed, checksum_flag=0), mixed
    yield "no content size", frame(mixed, content_size_flag=0), mixed
    one, two = frame(b"one"), frame(mixed)
    yield "two frames", one + two, b"one" + mixed
    yield "an empty frame between two", one + frame(b"") + two, b"one" + mixed
    for k in range(16):
        yield (f"skippable frames {k}",
               skippable(k, k) + one + skippable(1000, k) + two + skippable(0, k),
               b"one" + mixed)
    yield "a skippable frame alone", skippable(5), b""


def raw_frame(blocks, size=None, window=0x58):
    """A frame without a checksum, from (type, size, bytes) blocks."""
    out = MAGIC + (bytes([0, window]) if size is None
                   else b"\xa0" + size.to_bytes(4, "little"))
    for i, (kind, n, body) in enumerate(blocks):
        last = i == len(blocks) - 1
        out += (n << 3 | kind << 1 | last).to_bytes(3, "little") + body
    return out


def bad():
    """Yields a name, an input, the limit, and the error it must give."""
    data = changing(random.Random(6))[:60_000]
    small = frame(b"a small frame, small frame, small")
    for name, f in (("small", small), ("two", small + skippable(3) + small),
                    ("streamed", frame(data[:3000], 19, stream=900))):
        whole = {0}
        if name == "two":
            whole |= {len(small), len(small) + 11}
        for n in range(len(f)):
            if n == 0 or n not in whole:
                yield f"{name} cut to {n}", f[:n], 1 << 20, "Truncated"
    bomb = [(1, ZSTD_BLOCK_MAX, b"x")] * 5000
    yield "an RLE bomb", raw_frame(bomb), 1_000_000, "TooLarge"
    yield "an RLE bomb that gives its size", raw_frame(bomb, 5000 * ZSTD_BLOCK_MAX), 1 << 20, "TooLarge"
    yield "an RLE bomb that lies", raw_frame(bomb, 1000), 1 << 20, "Damaged"
    yield "libzstd's bomb", frame(bytes(50_000_000), 19, content_size_flag=0), 1 << 20, "TooLarge"
    yield "a huge content size", MAGIC + b"\xe0" + b"\xff" * 8 + b"\1\0\0", 1 << 20, "TooLarge"
    yield "too little content", raw_frame([(0, 3, b"abc")], 4), 100, "Damaged"
    yield "a block over its maximum", raw_frame([(1, 1025, b"x")], window=0), 1 << 20, "Damaged"
    yield "a reserved block type", raw_frame([(3, 1, b"x")]), 100, "Damaged"
    yield "a reserved bit", MAGIC + b"\x08\x58\1\0\0", 100, "Unsupported"
    yield "a dictionary", MAGIC + b"\x01\x58\x07\1\0\0", 100, "Dictionary"
    yield "gzip", b"\x1f\x8b\x08\0\0\0\0\0\0\x03", 100, "Damaged"
    yield "bytes after a frame", small + b"abcd", 100, "Damaged"
    yield "a wrong checksum", small[:-1] + bytes([small[-1] ^ 1]), 100, "Damaged"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("decode", nargs="?", default=os.path.join(ROOT, "build", "decode"))
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()
    cases = 0

    def run(batch):
        """Checks (name, frame, limit, error, content) cases."""
        nonlocal cases
        results = decode_all(args.decode, "zstd",
                             [(f, limit) for _, f, limit, _, _ in batch], tmp)
        for (name, _, _, want, data), (err, got) in zip(batch, results):
            if err != want:
                raise Failure(f"{name}: {err}, not {want}")
            if got != data:
                raise Failure(f"{name}: {len(got)} bytes, not the {len(data)} in")
        cases += len(batch)

    with tempfile.TemporaryDirectory() as tmp:
        try:
            batch = []
            for name, f, data in good():
                data = zstd.decompress(f) if data is None else data
                batch.append((name, f, len(data), "None", data))
                if data:
                    batch.append((name + ", limit one short", f, len(data) - 1, "TooLarge", b""))
                if sum(len(b[4]) for b in batch) > 20_000_000:
                    run(batch)
                    batch = []
            run(batch)
            run([(name, f, limit, err, b"") for name, f, limit, err in bad()])

            # The checksum catches what the format doesn't, or the change is one
            # that means nothing, such as a window that's larger.
            r = random.Random(args.seed)
            flips = []
            for data in (text(300), json_doc()[:2000], changing(r)[39_000:44_000]):
                for level in (1, 19):
                    f = frame(data, level)
                    for bit in range(8 * len(f)) if len(f) < 500 else r.sample(range(8 * len(f)), 4000):
                        g = bytearray(f)
                        g[bit >> 3] ^= 1 << (bit & 7)
                        flips.append((bytes(g), 1 << 20, data))
            for (f, _, data), (err, got) in zip(
                    flips,
                    decode_all(args.decode, "zstd", [(f, n) for f, n, _ in flips], tmp)):
                # A changed magic number may be a skippable frame's, and then what
                # follows isn't one.
                if got != (data if err == "None" else b""):
                    raise Failure(f"a changed bit gives {len(got)} bytes and {err}: {f.hex()}")
            cases += len(flips)
        except Failure as e:
            sys.exit(f"FAIL {e}")
    print(f"decode: {cases} cases ok")


if __name__ == "__main__":
    main()
