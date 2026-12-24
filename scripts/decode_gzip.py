#!/usr/bin/env python3
"""Checks the gzip decoder against zlib, which Python's zlib module is.

Runs build/decode (test/decode.goose) on members zlib and the gzip command write,
over zlib's levels, strategies, windows, and flushes, with every header field, and
several to an input, and fails on content that isn't the input. The same under a
limit one byte short must be too large. Then streams written here bit by bit:
random codes of up to 15 bits, which no encoder writes, and codes, lengths, and
distances that break the format, each of which must be taken or refused as zlib
does. Then damaged ones: every prefix of a few inputs must be truncated, each bit
of a small file is changed, and files that expand far past their size must stop at
the limit.

    scripts/decode_gzip.py [DECODE] [--seed S]
"""

import argparse
import functools
import os
import random
import struct
import subprocess
import sys
import tempfile
import zlib

from roundtrip import (CL_ORDER, ROOT, STORED_MAX, WSIZE, Failure, changing, decode_all,
                       inputs, json_doc, text)

STRATEGIES = {"default": zlib.Z_DEFAULT_STRATEGY, "filtered": zlib.Z_FILTERED,
              "Huffman only": zlib.Z_HUFFMAN_ONLY, "RLE": zlib.Z_RLE, "fixed": zlib.Z_FIXED}
SIZES = [0, 1, 2, 3, 257, 258, 259, 1024, WSIZE - 1, WSIZE, WSIZE + 1, STORED_MAX - 1,
         STORED_MAX, STORED_MAX + 1, STORED_MAX + 2, 200_000]
NAME, COMMENT, EXTRA, HCRC, TEXT = 8, 16, 4, 2, 1


def deflate(data, level=6, strategy="default", wbits=-15, mem=8, stream=0, flush=zlib.Z_SYNC_FLUSH):
    """A raw DEFLATE stream of data; with `stream`, flushed after each that many
    bytes."""
    c = zlib.compressobj(level, zlib.DEFLATED, wbits, mem, STRATEGIES[strategy])
    if not stream:
        return c.compress(data) + c.flush()
    out = [c.compress(data[at:at + stream]) + c.flush(flush)
           for at in range(0, len(data), stream)]
    return b"".join(out) + c.flush()


def member(raw, data, flags=0, extra=b"", name=b"name.txt", comment=b"a comment"):
    """A member around a DEFLATE stream whose content is data."""
    head = b"\x1f\x8b\x08" + bytes([flags]) + b"\x01\x02\x03\x04\x00\x03"
    if flags & EXTRA:
        head += struct.pack("<H", len(extra)) + extra
    if flags & NAME:
        head += name + b"\0"
    if flags & COMMENT:
        head += comment + b"\0"
    if flags & HCRC:
        head += struct.pack("<H", zlib.crc32(head) & 0xFFFF)
    return head + raw + struct.pack("<II", zlib.crc32(data), len(data) & 0xFFFFFFFF)


def command(data, *options):
    return subprocess.run(["gzip", "-c", *options], input=data, capture_output=True,
                          check=True).stdout


def good(r):
    """Yields a name, an input, and its content."""
    mixed = changing(random.Random(6))
    for name, data, _, _ in inputs():
        for level in (0, 1, 6, 9):
            yield f"{name}, level {level}", member(deflate(data, level), data), data
        for strategy in STRATEGIES:
            yield f"{name}, {strategy}", member(deflate(data, 6, strategy), data), data
        yield f"{name}, gzip -6", command(data, "-6"), data
    for level in range(10):
        for wbits in range(9, 16):
            for mem in (1, 9):
                yield (f"window 2^{wbits}, level {level}, memory {mem}",
                       member(deflate(mixed[:90_000], level, wbits=-wbits, mem=mem), mixed[:90_000]),
                       mixed[:90_000])
        yield f"gzip -{max(level, 1)}", command(mixed, f"-{max(level, 1)}"), mixed
    for n in SIZES:
        for name, data in (("text", text(n)), ("random", r.randbytes(n)), ("zeros", bytes(n)),
                           ("JSON", (json_doc() * 5)[:n])):
            for level in (0, 1, 6):
                yield f"{n} bytes of {name}, level {level}", member(deflate(data, level), data), data
            for flush in (zlib.Z_PARTIAL_FLUSH, zlib.Z_SYNC_FLUSH, zlib.Z_FULL_FLUSH, zlib.Z_BLOCK):
                yield (f"{n} bytes of {name}, flushed by {flush}",
                       member(deflate(data, 6, stream=n // 7 + 1, flush=flush), data), data)
    big = (mixed + r.randbytes(100_000) + text(300_000)) * 5
    for level in (1, 6, 9):
        yield f"{len(big)} bytes, level {level}", member(deflate(big, level), big), big
    raw = deflate(mixed)
    for flags in range(32):
        for extra in (b"", b"ab\3\0\0\x1f\x8b", bytes(STORED_MAX)):
            yield f"flags {flags}, {len(extra)} extra", member(raw, mixed, flags, extra), mixed
    yield "empty names", member(raw, mixed, NAME | COMMENT, name=b"", comment=b""), mixed
    one, none = member(deflate(b"one"), b"one", NAME), member(deflate(b""), b"")
    two = member(raw, mixed, HCRC)
    yield "two members", one + two, b"one" + mixed
    yield "an empty member between two", one + none + two, b"one" + mixed
    yield "a thousand members", (one + none) * 500, b"one" * 500
    # A stored block ends a member at any bit of its last byte's.
    yield "stored blocks between", member(deflate(mixed, 6, stream=999), mixed) + one, mixed + b"one"


@functools.lru_cache(maxsize=16)
def reversed_codes(lens):
    """Each symbol's code in the canonical code with these lengths, from its
    highest bit, and its length."""
    out = [(0, 0)] * len(lens)
    code = 0
    for n in range(1, 16):
        code <<= 1
        for s, x in enumerate(lens):
            if x == n:
                out[s] = rev(code, n)
                code += 1
    return out


def rev(v, n):
    return int(format(v, f"0{n}b")[::-1], 2), n


class Bits:
    """A bit stream, written from each byte's lowest bit up."""

    def __init__(self):
        self.v = self.n = 0

    def put(self, v, n):
        self.v |= v << self.n
        self.n += n
        return self

    def code(self, lens, s):
        """The symbol s of the canonical code with these lengths."""
        return self.put(*reversed_codes(tuple(lens))[s])

    def bytes(self):
        return self.v.to_bytes((self.n + 7) // 8, "little")


# 13 codes of 4 bits and 6 of 5.
CL_LENS = [4] * 13 + [5] * 6
FIXED = [8] * 144 + [9] * 112 + [7] * 24 + [8] * 8


def dynamic(lit, dist, last=1, cl=CL_LENS, codes=None):
    """The head of a dynamic block with these code lengths, each written alone, or
    by `codes`, (symbol, extra bits' value, their count)."""
    b = Bits().put(last, 1).put(2, 2)
    b.put(len(lit) - 257, 5).put(len(dist) - 1, 5).put(15, 4)
    for s in CL_ORDER:
        b.put(cl[s], 3)
    for s, v, n in codes if codes is not None else [(x, 0, 0) for x in lit + dist]:
        b.code(cl, s).put(v, n)
    return b


def lengths(size, used):
    """`size` code lengths, 0 but for `used`'s, a dict."""
    return [used.get(s, 0) for s in range(size)]


LEN_EXTRA = [0] * 8 + [k // 4 - 1 for k in range(8, 28)] + [0]
DIST_EXTRA = [0, 0] + [k // 2 - 1 for k in range(2, 30)]


def complete_code(r, size, least, must=()):
    """Random lengths of a complete code for at least `least` of `size` symbols,
    often deep."""
    leaves = [0]
    want = r.randint(max(least, 2), size)
    deep = r.random()
    while len(leaves) < want:
        i = max(range(len(leaves)), key=lambda i: (leaves[i] < 15) * leaves[i]) \
            if r.random() < deep else r.randrange(len(leaves))
        if leaves[i] == 15:
            i = min(range(len(leaves)), key=lambda i: leaves[i])
            if leaves[i] == 15:
                break
        leaves[i] += 1
        leaves.append(leaves[i])
    symbols = set(must)
    rest = [s for s in range(size) if s not in symbols]
    r.shuffle(rest)
    symbols = [*symbols, *rest[:len(leaves) - len(symbols)]]
    r.shuffle(leaves)
    out = [0] * size
    for s, n in zip(symbols, leaves):
        out[s] = n
    return out


def random_codes(r):
    """A stream of blocks with random codes, and symbols drawn evenly from them, so
    long codes are as common as short ones."""
    b = Bits()
    made = 0
    blocks = r.randint(1, 3)
    for k in range(blocks):
        lit = complete_code(r, 286, 2, must=[256])
        dist = complete_code(r, 30, 2)
        head = dynamic(lit, dist, last=k == blocks - 1)
        b.put(head.v, head.n)
        lits = [s for s, n in enumerate(lit) if n and s < 256]
        lens = [s for s, n in enumerate(lit) if n and s > 256]
        for _ in range(r.randint(1, 300)):
            if lits and (not lens or r.random() < 0.5 or made == 0):
                b.code(lit, r.choice(lits))
                made += 1
            elif lens:
                # Mostly a distance that is in reach.
                dists = [s for s, n in enumerate(dist) if n]
                near = [s for s in dists if s < 4 or 3 << (s // 2 - 1) < made]
                if not near and r.random() < 0.99:
                    continue
                s = r.choice(lens)
                x = r.getrandbits(LEN_EXTRA[s - 257])
                b.code(lit, s).put(x, LEN_EXTRA[s - 257])
                d = r.choice(near or dists)
                b.code(dist, d).put(r.getrandbits(DIST_EXTRA[d]) if made > 40_000
                                    else 0, DIST_EXTRA[d])
                made += 3
        b.code(lit, 256)
    return b.bytes()


def handmade(r):
    """Yields a name, a raw stream, and whether it is one."""
    # "a" and the end of the block, with codes of 1 bit.
    ab = lengths(257, {97: 1, 256: 1})
    # "a", the end, and a match of 3, with codes of 1, 2, and 2 bits.
    match = lengths(258, {97: 1, 256: 2, 257: 2})

    def block(lit, dist, *symbols, **options):
        b = dynamic(lit, dist, **options)
        for code, s in symbols:
            b.code(code, s)
        return b.bytes()

    yield "one literal", block(ab, [0], (ab, 97), (ab, 256)), True
    yield "a lone end of block", block(lengths(257, {256: 1}), [0]), True
    yield "a lone end of block, the other bit", dynamic(lengths(257, {256: 1}), [0]).put(1, 1).bytes(), False
    yield "a lone end of block of 2 bits", block(lengths(257, {256: 2}), [0]), False
    yield "no end of block", block(lengths(257, {97: 1, 98: 1}), [0]), False
    yield "an incomplete literal code", block(lengths(257, {97: 2, 98: 2, 256: 2}), [0]), False
    yield "a full literal code and one more", block(lengths(257, {97: 1, 98: 1, 256: 1}), [0]), False
    yield ("a full literal code and one more, 15 bits",
           block(lengths(257, {97: 1, 98: 1, 256: 15}), [0]), False)
    yield "all lengths 15", block([15] * 257, [0]), False
    yield "all lengths 1", block([1] * 257, [0]), False
    yield "a lone distance", block(match, [1], (match, 97), (match, 257), ([1], 0), (match, 256)), True
    yield ("a lone distance, the other bit",
           dynamic(match, [1]).code(match, 97).code(match, 257).put(1, 1).code(match, 256).bytes(), False)
    yield "a lone distance of 2 bits", block(match, [2], (match, 97), (match, 256)), False
    yield "no distances, and none used", block(match, [0], (match, 97), (match, 256)), True
    yield ("no distances, and one used",
           dynamic(match, [0]).code(match, 97).code(match, 257).put(0, 1).code(match, 256).bytes(), False)
    yield "too many distances of 1 bit", block(match, [1, 1, 1], (match, 97), (match, 256)), False
    yield "an incomplete distance code", block(match, [2, 2, 2], (match, 97), (match, 256)), False
    yield "a distance before the start", block(match, [1, 1], (match, 97), (match, 257), ([1, 1], 1), (match, 256)), False
    yield "a match first", block(match, [1, 1], (match, 257), ([1, 1], 0), (match, 256)), False
    yield "287 literal codes", block(lengths(287, {97: 1, 256: 1}), [0], (ab, 256)), False
    yield "288 literal codes", block(lengths(288, {97: 1, 256: 1}), [0], (ab, 256)), False
    yield "31 distance codes", block(ab, [0] * 31, (ab, 256)), False
    yield "32 distance codes", block(ab, [0] * 32, (ab, 256)), False
    yield "30 distance codes", block(ab, [0] * 30, (ab, 256)), True

    # The code of the code lengths, and its repeats.
    over, under = [4] * 19, [5] * 19
    yield "too many code-length codes", block(ab, [0], (ab, 256), cl=over), False
    yield "an incomplete code-length code", block(ab, [0], (ab, 256), cl=under), False
    yield "no code-length code", block(ab, [0], cl=[0] * 19, codes=[]), False
    yield "a lone code-length code", block(ab, [0], cl=lengths(19, {0: 1}), codes=[]), False
    ends = [(18, 86, 7), (1, 0, 0), (18, 127, 7), (18, 9, 7), (1, 0, 0)]
    yield "repeats", block(ab, [0], (ab, 97), (ab, 256), codes=ends + [(0, 0, 0)]), True
    yield "a repeat of nothing", block(ab, [0], (ab, 256), codes=[(16, 0, 2)] + ends), False
    yield ("a repeat across the codes",
           block(lengths(257, {97: 1, 256: 1}), [1, 1], (ab, 97), (ab, 256),
                 codes=ends[:-1] + [(1, 0, 0), (1, 0, 0), (1, 0, 0)]), True)
    long = [0] * 253 + [2] * 4
    yield ("a repeat of the last length across the codes",
           block(long, [2] * 4, *[(long, 253 + k) for k in range(4)],
                 codes=[(18, 127, 7), (18, 104, 7), (2, 0, 0), (16, 3, 2), (2, 0, 0)]), True)
    yield "a repeat past the end", block(ab, [0], (ab, 256), codes=ends + [(17, 0, 3)]), False
    yield "a long repeat past the end", block(ab, [0], (ab, 256), codes=ends + [(18, 127, 7)]), False

    # Fixed codes, stored blocks, and the block's type.
    def fixed(*parts):
        b = Bits().put(1, 1).put(1, 2)
        for p in parts:
            b.put(*p) if isinstance(p, tuple) else b.code(FIXED, p)
        return b.bytes()

    yield "a run", fixed(97, 285, rev(0, 5), 256), True
    yield "258 by its other code", fixed(97, 284, (31, 5), rev(0, 5), 256), True
    for s in (286, 287):
        yield f"fixed literal {s}", fixed(97, s, 256), False
    for d in (30, 31):
        yield f"fixed distance {d}", fixed(97, 257, rev(d, 5), 256), False
    for d in range(1, 18):
        want = b"0123456789abcdefg"
        n, extra, base = next((k, DIST_EXTRA[k], b) for k, b in dist_bases() if b <= d < b + (1 << DIST_EXTRA[k]))
        for s in (257, 264, 271, 284, 285):
            yield (f"a match of code {s} at distance {d}",
                   fixed(*want, s, (0, LEN_EXTRA[s - 257]), rev(n, 5), (d - base, extra), 120, 256), d < 18)
    yield "a match one too far", fixed(*b"abcd", 257, rev(4, 5), (0, 1), 256), False
    body = random.Random(8).randbytes(WSIZE)
    for data, ok in ((body, True), (body[1:], False)):
        head = b"\0" + struct.pack("<HH", len(data), len(data) ^ 0xFFFF)
        yield (f"distance {WSIZE} with {len(data)} before",
               head + data + fixed(257, rev(29, 5), (8191, 13), 256), ok)
    yield "a stored block's length and check", b"\x01\1\0\xff\xffa", False
    yield "a reserved block type", b"\x07" + bytes(20), False
    yield "a block after the last", fixed(256) + fixed(97, 256), None
    yield "empty blocks", b"\0\0\0\xff\xff" * 1000 + fixed(256), True
    for k in range(400):
        yield f"random codes {k}", random_codes(r), None


def dist_bases():
    base = 1
    for k, extra in enumerate(DIST_EXTRA):
        yield k, base
        base += 1 << extra


def inflated(raw):
    """What zlib makes of a raw stream, or None where it refuses it or it doesn't
    end."""
    d = zlib.decompressobj(-15)
    try:
        out = d.decompress(raw)
    except zlib.error:
        return None
    return out if d.eof and not d.unused_data else None


def bad():
    """Yields a name, an input, the limit, and the error it must give."""
    data = changing(random.Random(6))[:60_000]
    line = b"a small file, small file, small"
    small = member(deflate(line), line, NAME | COMMENT | EXTRA | HCRC, b"abcd")
    stored = member(deflate(line, 0), line)
    for name, f in (("small", small), ("two", stored + small), ("stored", stored),
                    ("streamed", member(deflate(data[:3000], 9, stream=900), data[:3000]))):
        for n in range(len(f)):
            if name != "two" or n != len(stored):
                yield f"{name} cut to {n}", f[:n], 1 << 20, "Truncated"
    zeros = bytes(50_000_000)
    bomb = member(deflate(zeros, 9), zeros)
    yield "a bomb", bomb, 1 << 20, "TooLarge"
    yield "a bomb, no limit left", bomb, 0, "TooLarge"
    yield "a bomb one over", bomb, len(zeros) - 1, "TooLarge"
    yield "a bomb of members", member(deflate(zeros[:1000]), zeros[:1000]) * 5000, 1 << 20, "TooLarge"
    yield "a bomb that lies", bomb[:-4] + struct.pack("<I", 10), 1 << 20, "TooLarge"
    yield "a stored block over the limit", stored, len(line) - 1, "TooLarge"
    yield "zstd", b"\x28\xb5\x2f\xfd\0\0\0\0\0\0\0\0", 100, "Damaged"
    yield "zlib", zlib.compress(line), 100, "Damaged"
    yield "the wrong second byte", b"\x1f\x8c" + small[2:], 100, "Damaged"
    yield "another method", small[:2] + b"\x07" + small[3:], 100, "Unsupported"
    for bit in (5, 6, 7):
        yield f"flag {bit}", small[:3] + bytes([1 << bit]) + small[4:], 100, "Unsupported"
    yield "zeros after a member", stored + bytes(10), 100, "Damaged"
    yield "text after a member", stored + b"abcd", 100, "Damaged"
    for at, name in ((-1, "size"), (-4, "size"), (-5, "checksum"), (-8, "checksum")):
        f = bytearray(small)
        f[at] ^= 1
        yield f"a wrong {name}, {at}", bytes(f), 100, "Damaged"
    # The second member's match reaches into the first.
    into = Bits().put(1, 1).put(1, 2).code(FIXED, 257).put(0, 5).code(FIXED, 256).bytes()
    yield "a match into the last member", stored + member(into, line[-1:] * 3), 100, "Damaged"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("decode", nargs="?", default=os.path.join(ROOT, "build", "decode"))
    ap.add_argument("--seed", type=int, default=0)
    args = ap.parse_args()
    r = random.Random(args.seed)
    cases = 0

    def run(batch):
        """Checks (name, input, limit, error, content) cases."""
        nonlocal cases
        results = decode_all(args.decode, "gzip", [(f, limit) for _, f, limit, _, _ in batch], tmp)
        for (name, f, _, want, data), (err, got) in zip(batch, results):
            if err != want:
                raise Failure(f"{name}: {err}, not {want}: {f[:400].hex()}")
            if got != data:
                raise Failure(f"{name}: {len(got)} bytes, not the {len(data)} in")
        cases += len(batch)

    with tempfile.TemporaryDirectory() as tmp:
        try:
            batch = []
            for name, f, data in good(r):
                batch.append((name, f, len(data), "None", data))
                if data:
                    batch.append((name + ", limit one short", f, len(data) - 1, "TooLarge", b""))
                    batch.append((name + ", limit one over", f, len(data) + 1, "None", data))
                if sum(len(b[4]) for b in batch) > 20_000_000:
                    run(batch)
                    batch = []
            run(batch)

            batch = []
            taken = 0
            for name, raw, ok in handmade(r):
                data = inflated(raw)
                if ok is not None and ok != (data is not None):
                    raise Failure(f"{name}: zlib {'refuses' if ok else 'takes'} it")
                if name == "a block after the last":
                    data = None
                want = "Damaged" if data is None else "None"
                taken += data is not None
                batch.append((name, member(raw, data or b""), 1 << 24, want, data or b""))
            run(batch)
            if taken < 200:
                raise Failure(f"only {taken} handmade streams are good ones")
            run([(name, f, limit, err, b"") for name, f, limit, err in bad()])

            # Each changed bit is caught, or means nothing, such as one of the time's.
            flips = []
            for data in (text(300), json_doc()[:2000], changing(r)[39_000:44_000]):
                for raw in (deflate(data), deflate(data, strategy="fixed"), deflate(data, 0)):
                    f = member(raw, data, NAME | EXTRA, b"abcd")
                    for bit in range(8 * len(f)) if len(f) < 500 else r.sample(range(8 * len(f)), 4000):
                        g = bytearray(f)
                        g[bit >> 3] ^= 1 << (bit & 7)
                        flips.append((bytes(g), data))
            results = decode_all(args.decode, "gzip", [(f, 1 << 20) for f, _ in flips], tmp)
            for (f, data), (err, got) in zip(flips, results):
                d = zlib.decompressobj(31)
                try:
                    want = d.decompress(f)
                    ok = d.eof and not d.unused_data
                except zlib.error:
                    ok = False
                if ok != (err == "None") or got != (want if ok else b"") or (ok and got != data):
                    raise Failure(f"a changed bit gives {len(got)} bytes and {err}: {f.hex()}")
            cases += len(flips)
        except Failure as e:
            sys.exit(f"FAIL {e}")
    print(f"decode_gzip: {cases} cases ok")


if __name__ == "__main__":
    main()
