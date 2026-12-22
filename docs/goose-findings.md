# Goose findings

Gaps, bugs, and surprises in the pinned Goose compiler and stdlib, found while building
this package. Each entry has a minimal program that shows it, the Goose commit it was
found on, the workaround used here, and whether it has been reported upstream.

The entries come in two parts: [bugs](#bugs), where Goose does something wrong or other
than its spec says, then [feature requests](#feature-requests), for what it lacks. Each
part runs from the least work a fix is expected to take to the most, so the cheap fixes
come first. The order is an estimate from reading the compiler. Place a new entry where
its expected work puts it, and delete an entry once the pin has its fix: git keeps it.

An entry stays only while its workaround costs this package something measured: speed,
an API constraint, or tooling to maintain (2026-10-14). A gap with a free workaround, or
whose fix measured no gain here, isn't asked for. A bounds check the analysis fails to
drop is a feature request, not a bug: spec §10.5 requires only that the analysis be
sound.

Format:

```markdown
### Short title

Found on `<goose commit>`, task NNN. Status: open | reported

What happens and what was expected.

    minimal program

Workaround: ...
```

## Bugs

### The unsafe-fast build the spec names doesn't exist

Found on `a6249a4`, task 005. Status: open; unchanged on `052dc6f` (`v2026.6`,
2026-12-11), whose `goose build` has `--no-bce` to keep every check and `--debug` to
add some, and whose `GS_IDX` is behind no define

Spec §9.3 says index checks "can be disabled wholesale in a designated unsafe-fast
build", but `goose build` has no such mode: `GS_IDX` and the slice checks are in the
generated C, not behind a define. Measuring what the checks cost takes editing that C.
In `bench`, removing all of them made level 1 1 to 14 percent faster on Silesia and
levels 6 and 9 up to 14 percent, on `x-ray`
([results](results-history.md#step-3-the-hand-fixed-c)); in zstd's two matchers, 1.9
to 6.1 percent
([results](results-history.md#task-005-zstds-window-reads-without-checks-not-kept)).
Expected: a define or flag that drops them, as `GS_DEBUG` adds overflow checks.

Workaround: `goose build -v --dry-run` prints the C file and the compile command; a
script removes the checks from a copy of the file, which that command compiles.

### An empty limited array's literal zeroes its whole capacity, then copies it

Found on `052dc6f` (`v2026.6`), task 005. Status: open

Spec §5.3 says constructing a limited array writes only its length and the elements
given, leaving the rest of the capacity uninitialized, so that a scratch array costs
only the slots used. The C for `var a: u32[..288] = [];` zeroes a temporary of the
whole capacity and copies it into the variable:

    import std;
    import os;

    fn fill(n: i64) -> i64 {
        var a: u32[..288] = [];
        for i in n { a.push(i as! u32); }
        var s = 0;
        for x in a { s += x; }
        return s;
    }

    fn main() {
        print(fill(args().len));
    }

compiles to

    t19 = (l288_u32){0};
    t19.len = 0;
    a_g = t19;

so it costs more than a fixed array's `[0; 288]`, which is one `memset`. A counting
sort for `huff_lengths` in limited arrays (`u32[..HUFF_MAX]` and `u64[..HUFF_MAX]`,
then `resize` to the slots used) took a 100-byte body at level 1 from 2.27 to 2.60 µs
a call; the same sort in fixed arrays took it to 2.49 to 2.51 (GCC 16, M1 Pro).
Expected: the length set and nothing else, as the spec says.

Workaround: fixed arrays, zeroed whole. `huff_lengths` zeroes one of 2,304 bytes a
code, three codes a dynamic block; dropping a second such array took 1 to 2 percent
off that body ([results](results-history.md#task-005-the-huffman-build-in-end_block)).

## Feature requests

### A struct literal copies each nested fixed array whole

Found on `5c83a5a`, task 001. Status: open; narrowed on `052dc6f` (`v2026.6`), and
the example below runs 15 percent slower there (2026-12-11). Recorded in
goose-http's findings ("A struct literal is built in whole temporaries and copied",
found on `e7792d7`)

A literal of a fixed-size struct is built through temporaries. On `v2026.3`, each
array field was zeroed in a temporary of its own and copied into a temporary of the
struct holding it, which was copied into its parent's temporary, and so on to the
variable: a struct of 196 KB nested one level deep was zeroed once and copied three
times, with each element zeroed in a loop of its own in the C. On `v2026.6`, a nested
struct is zeroed whole in one temporary and copied once into the variable. Expected:
the literal built in its destination, as §4.3 guarantees for values that aren't
fixed-size, so `S { .. }` costs one `memset`. `default<S>()` and a limited array field (`u8[..65536]`) don't
help: `default<S>()` adds a copy, and the limited array is still copied whole.

    import std;
    import os;

    struct Inner {
        n: i64,
        head: u32[32768],
        win: u8[65536],
    }

    struct Outer {
        level: i64,
        z: Inner,
    }

    fn make(level: i64) -> Outer {
        return Outer { level: level, .. };
    }

    fn main() {
        var total = 0;
        for i in 100000 {
            var o = make(args().len);
            o.z.win[i & 65535] = 1;
            o.z.head[i & 32767] = 1;
            total += o.z.win[3] + o.z.head[5];
        }
        print(total);
    }

On an M1 Pro this takes 1.2 s, 12 µs a `make`; with `win: u8[..65536]` and a `push`,
1.7 s. On `46356c2` it takes 6.0 s on a Ryzen 7 5800X3D under Windows, 60 µs a `make`:
the Windows C runtime's `memcpy` is slow on Zen 3 when source and destination sit at
nearly the same offset within a 4 KB page, as these temporaries do (task 003).

On `v2026.6`, the example is slower than on `v2026.3` on an M1 Pro, though it moves
fewer bytes: 1.40 to 1.41 s against 1.21 to 1.22 s, in five interleaved runs of each
`goose build` binary (Apple clang 21.0.0, load average 14 to 16, 2026-12-11). Apple
clang compiles `v2026.3`'s C to four `bzero` calls (384 KB) and two `memcpy` calls
(393 KB) a `make`; it folds each zeroed array's copy into a `bzero` of its
destination. `v2026.6`'s C is a `memset` of the temporary and a `memcpy` from it,
196 KB each, and clang can't fold that copy. The time is in reading the buffer just
written: in C on the same machine, 100,000 rounds of

    memset(tmp, 0, 0x30008);
    memcpy(dst + 8, tmp, 0x30008);

take 13.7 to 14.6 µs a round, against 1.8 µs for the `memset` alone, 3.2 µs for the
`memcpy` alone, and 10.7 to 11.1 µs for `v2026.3`'s six calls. A `memset` into the
destination itself, the expected code, takes 1.8 µs. Neither alignment (offsets 0, 8,
and 0x80 in either buffer) nor the fill value changes this: filling with 1 makes it
slower, 22 µs. The package isn't affected, since `reset` zeroes an encoder in place.

Building a `compress::Encoder`, 460,406 bytes, takes about 145 µs on that Ryzen, against
7.3 µs for `compress` of 100 bytes with an encoder reset in place (README). So the API
asks callers to keep encoders in slots and reset them, rather than build one a stream.

`var e: Encoder;` with only a type isn't a way around the literal: the compiler
rejects a read of `e` as "may be used before it is assigned".

Workaround: build an encoder once and `reset` it for each stream, which zeroes its
fields in place (task 003). `compress` does so with an encoder it keeps.

### Goose has no carryless multiply

Found on `5c83a5a`, task 001. Status: open; unchanged on `052dc6f` (`v2026.6`,
2026-12-11), whose spec and stdlib have no carryless multiply

CRC-32 runs at 2.7 to 2.9 GB/s on a Ryzen 7 5800X3D, slice-by-16 table lookups.
libdeflate and zlib-ng fold the CRC with a carryless multiply (`PCLMULQDQ` on x86-64,
`PMULL` on arm64), at 13 to 20 GB/s with the copy included
([results](results.md#levels-0-1-6-and-9-at-v011)). Goose has no such operation, and
no way to ask for one: `simd fn` builds wider versions on x86-64 only (spec §7.12), and
C compilers don't turn a CRC loop into carryless multiplies. Expected: a carryless
multiply, or a CRC-32 in the stdlib that uses one where the CPU has it.

    let T = table();   // the 256 reflected CRC-32 entries
    fn crc32(crc: u32, data: const u8[:]) -> u32 {
        var c = ~crc;
        for b in data { c = T[(c ^ b) & 0xFF] ^ (c >> 8); }
        return ~c;
    }

What it costs here: gzip level 0 is 4.9 to 7.0 times slower than both libraries, and
the CRC is about 0.36 ms of each MB at level 1, 5 to 14 percent of its time on Silesia
(from the same run's level 1 rates, 139 to 386 MB/s): as much as every bounds check.

Workaround: slice-by-16, 16 table lookups for 16 bytes from a 16 KB table (task 001
step 4). On an M1 Pro, level 0 on `dickens` and `x-ray` went from 346 MB/s to 2.8-2.9
GB/s, and slice-by-8 reached 1.8 GB/s (`build/bench/bench 0 FILE 5`, median of 5 runs,
best of 3 rounds, 2026-10-12). Then, from 64 bytes up on x86-64 with PCLMULQDQ and
arm64 with PMULL, `shim/crc32.c` folds the CRC in C, built through `compress.build`,
with the tables kept for other CPUs and `GOOSE_COMPRESS_PORTABLE=1`
([decisions](decisions.md), [results](results-history.md#crc-32-on-pmull),
2026-10-23). The shim stays until Goose has a carryless multiply.

### Bounds-check elimination misses an LZ matcher's facts

Found on `8511ae3` (`v2026.3`), task 005. Status: open; partly fixed on `052dc6f`
(`v2026.6`, 2026-12-11)

Level 1's loop compiles as a `checkfree fn` only once each fact the analysis needs is
written as a test of its own, and those tests cost about what the checks did. On
`v2026.3`, `p >= 0` didn't survive the back edge of a loop that advances `p` by a step
it computes; `v2026.6` keeps it, and that example passes `goose check`. The gap still
open, as `goose check` reports it on `v2026.6`: a loop condition `n + 8 <= x.len`
doesn't prove `x[n..n + 8]` in an inlined callee, for a `var n` the loop advances. In
level 1's loop, a guard `n < x.len - 7` did.

```goose
checkfree inline fn load8(s: const u8[:], i: i64) -> u64 {
    let c = s[i..i + 8];    // error: nothing shows the upper bound <= s.len
    return c[0] | (c[7] as u64) << 56;
}

checkfree fn scan(x: const u8[:], from: i64) -> u64 {
    guard from >= 0 else { return 0; }
    var n = from;
    var acc: u64 = 0;
    while n + 8 <= x.len {
        acc ^= load8(x, n);
        n += 8;
    }
    return acc;
}
```

The rest of the loop needed its candidate tests split into ranges the analysis takes:
four compares where the C has one unsigned compare. What it cost on `v2026.3`, not
measured since: the `checkfree` loop ran 270,050 instructions a call on `json40`
against the C shim's 234,627, and 15.35 µs against 14.04 (gcc 15.2
`-O3 -march=native`, a Ryzen 7 5800X3D under WSL2, `bench/json` with 41 batches of
500 calls, best of 3 rounds). The same Goose with every check stripped from its C ran
as fast as the shim. Expected: the analysis carries a loop condition into an inlined
callee's slice bounds, or `checkfree` code can state a loop invariant once.

Workaround: level 1's loop is C, `shim/deflate.c`
([decisions](decisions.md), 2026-10-23).

On `v2026.6`, the zstd decoder's sequence loop (`zstd_execute` in `zstd_decode.goose`)
meets the same gap. The checks on its bit loads and its 16-byte copies stay, though the
guards before them imply they hold. Naming the sums first, as in `let m = o + ll`, and
comparing the names lets more of them go, and with that the loop ran 3 to 6 percent
faster. The checks left cost 1.2 to 2.6 percent ([results](results.md#zstd-decoding),
2026-12-22), so that loop stays Goose.
