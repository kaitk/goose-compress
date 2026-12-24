# Architecture

How goose-compress works and why, for its users. The decisions behind it, each with its
reason and what was weighed against it, are in [decisions](decisions.md); measurements
are in [results](results.md).

## A package of its own, in Goose

goose-compress is imported as `compress` and knows nothing of HTTP, so any Goose
program can use it. goose-http reaches it only from a module of its own, which a
program imports when it compresses responses.

The encoders are Goose, not bindings to zlib-ng, libdeflate, or libzstd. Compression is
hashing, bit-packing, and Huffman tables, the byte work Goose is meant to do well, and
those C libraries, with klauspost/compress in Go, are what the encoders are benchmarked
against, in `bench/`.

It decodes zstd, for data a program stored compressed, and gzip, for request bodies that
clients send compressed.

## Formats and the API

Four formats: gzip, zlib, and raw DEFLATE, which share one DEFLATE encoder, and zstd,
which has an encoder of its own. Brotli is left out: HTTP servers serve it as
precompressed files, which goose-http already does.

Bytes go in and bytes come out, appended to a `u8[>..]` the caller owns:

- `compress::compress(data, out, format, level)` compresses `data` whole, reusing one
  encoder that each program instance builds at its first call.
- `compress::encoder(format, level)` gives a gzip, zlib, or DEFLATE stream, an
  `Encoder`, with `write`, `flush`, and `finish`; `compress::zstd_encoder(level)` gives
  a zstd one, a `ZstdEncoder`, with the same calls. A flush ends the
  output so that a reader decodes everything so far, for each chunk of a streamed
  response or event.

An encoder is a fixed-size value, with no resizable part, so a program can keep one per
connection in an array of slots and reset it in place between streams. Its size doesn't
depend on its level:

| Encoder | Bytes | What it holds |
|---|---:|---|
| `Encoder` (gzip, zlib, DEFLATE) | 470,702 | a 64 KB window, a 256 KB hash table, 64 KB of hash chains, a block of symbols, its codes, and a 4 KB output buffer |
| `ZstdEncoder` | 1,010,955 | a 128 KB window and a block, hash tables, a block's sequences and literals, FSE tables |

A stream's bytes don't depend on how its input was split across writes: an encoder that
isn't flushed gives the same output for one write or many, and `compress` gives the
same bytes as a stream that isn't flushed.

## DEFLATE

The encoder follows libdeflate's design:

- **Matching.** Level 0 stores. Levels 1 to 9 walk hash chains, comparing more
  candidates the higher the level from 3; levels 1, 2, and 5 to 9 match lazily, trying
  one position on, and 8 and 9 two positions on, before they take a match. Levels 1
  and 2 are tuned for small responses: shallow searches, level 1 comparing one
  candidate and hashing no position inside a match, and level 2 up to 4 candidates,
  hashing inside matches of up to 6 bytes. Level 2 gives 3 percent fewer bytes than
  level 1 for 12 to 14 percent more time. The default is 6. Level 1's
  and level 2's loops are C, `shim/deflate.c`: the Goose `match_chains`'s steps, but
  for the search one position on, at half the depth rounded up, so at level 1's
  depth of 1 it still compares one candidate.
- **The window** holds 32 KB of history and 32 KB of input, and slides when it fills.
  The hash table holds stream offsets rather than window positions, so a slide rewrites
  nothing, and every candidate is compared, so a stale entry costs a probe, never a
  wrong match.
- **Blocks.** A block is held as symbols until 16,384 of them, a slide, a flush, or the
  end, then coded whole in the shortest of three forms, counted exactly: a Huffman code
  built from its symbol counts, the fixed code, or stored. Incompressible input grows
  by about 5 bytes every 16 KB. Goose builds the codes; `shim/deflate.c` writes the
  symbols with them.
- **Checksums.** CRC-32 for gzip, by the CPU's carryless multiply where it has one
  (`shim/crc32.c`) and slice-by-16 elsewhere, and Adler-32 for zlib, both also
  available on their own (`compress::crc32`, `compress::adler32`).

## zstd

The zstd encoder writes frames with the content checksum and a 128 KB window, smaller
than libzstd's at level 1, since most responses are smaller than that and an encoder may
be held per connection:

- **Levels 1 to 22, with two matchers.** Level 1 follows libzstd's fast matcher, and
  levels 2 to 22 its double-fast matcher, which level 3, the stream's default, uses.
- **Blocks.** A block is matched once it's whole, 128 KB of input or what a flush or
  the end holds, and written compressed only when that's smaller than raw, or as RLE
  for one repeated byte.
- **Coding.** Literals are Huffman coded per block where that's shortest. Each kind of
  sequence code takes whichever table codes the block in the fewest bits: one built
  from the block, the predefined one, an RLE table, or the last block's, repeated.

## Decoding

`compress::gzip_decompress(data, out, limit)` and `compress::zstd_decompress(data, out,
limit)` decode whole members or frames from one buffer into another, so the output they
have written is also the window that matches copy from. They read their input as hostile:

- **The limit bounds the output, whatever the input claims.** A zstd frame whose header
  gives a size over the limit is refused before anything is written. `out` grows a step
  at a time, by at most 128 KB for zstd and 64 KB for gzip, as content arrives, so a false
  size allocates nothing, and input that gives none stops at the limit. A gzip member's
  size comes after its content, and is only checked against it.
- **Every length is checked against what holds it**: blocks against the input and the
  block maximum, literals against the block, a match's offset against what the frame or
  member has decoded, and each bitstream against its end. Goose's bounds checks stay on
  behind these, so a mistake in them would end the program rather than read or write
  out of bounds.
- **Any error leaves `out` as it was**, so a caller can't take part of a damaged frame
  for its content. What's wrong is one of five `DecodeError` values.

### gzip

DEFLATE is read forwards through a buffer of 64 bits, refilled with loads of 8 bytes. The
member's trailer is 8 bytes and follows every part of its stream, so near the end of the
input a load that starts at the next bit always fits, or the input is truncated: there's
no separate loop for the last symbols.

Literal and length codes are looked up in a table of 2^11 entries, and distances in one of
2^8, with second tables for longer codes. An entry holds the symbol's base value and how
many bits it takes with its extra bits, so a symbol is one look-up. Output is checked once
a round, of up to two literals and a match, against room that ends 292 bytes before the
array's: content over the limit is found within a round, and cut off.

The decoder refuses the codes zlib does: one whose lengths take more codes than there are,
and one that leaves bits without a meaning, but for a single code of 1 bit, or no
distance code at all.

An input can make the decoder work without giving content. Each dynamic block builds its
tables, and the smallest takes 12 bytes, so 1 MB of them takes about 55 ms on an M1 Pro,
as it does in zlib ([results](results.md#gzip-decoding)). The limit doesn't bound that
time; the size of the input does.

### zstd

Bitstreams are read backwards by a position counted in bits: a load of 8 bytes ending at
it gives the next 56 bits or more, with no buffer to refill. A frame's headers always
come before a stream, so the load never starts before the input. Huffman codes are
looked up in one table of 2^11 entries, and four streams are decoded side by side, five
symbols for each load. Sequences are carried out as they're decoded, with copies of 16
bytes that may write past their end, into 32 bytes of slack that is cut off after.
