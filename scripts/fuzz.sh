#!/bin/sh
# Compares the zstd decoder with libzstd's on made-up and damaged frames
# (test/fuzz_zstd.c), or with FORMAT=gzip the gzip decoder with zlib's on members
# (test/fuzz_gzip.c), in two builds into build/fuzz/: "checked" keeps every
# bounds check, adds Goose's debug checks and the C compiler's address and
# undefined behavior sanitizers, and "release" is what goose build makes. Prints
# the frames each build ran, and the kinds of frame that only one decoder takes,
# with the first of each kept in build/fuzz/<build>/found/.
#
#   scripts/fuzz.sh [SECONDS] [SEED]    (default: 60 for each build, and the time)
#
# zlib is the system's, which the C compiler links as -lz. libzstd is the source
# bench/build.sh fetched, or ZSTD_SRC names another's. The checked build turns off
# its Huffman decoders that don't check how a stream ends, so what's left are the
# differences docs/development.md lists.
#
# GOOSE or GOOSE_COMMIT names the compiler (default: the pinned release,
# scripts/goose.sh), and CC the C compiler (default: cc).
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/goose.sh"
seconds=${1:-60}
seed=${2:-$(date +%s)}
cc=${CC:-cc}
format=${FORMAT:-zstd}
src=${ZSTD_SRC:-$root/build/bench/src/zstd}/lib
[ "$format" = gzip ] || [ -f "$src/zstd.h" ] || {
    echo "no libzstd at $src: run bench/build.sh, or set ZSTD_SRC" >&2
    exit 1
}
out=$root/build/fuzz
mkdir -p "$out"

build() { # name goose-options cc-options libzstd-options
    mkdir -p "$out/$1/found"
    # shellcheck disable=SC2086
    "$GOOSE" --standalone $2 --header "$out/$1/fuzz_$format.h" -o "$out/$1/$format.c" \
        "$root/test/fuzz_$format.goose"
    if [ "$format" = gzip ]; then
        # shellcheck disable=SC2086
        "$cc" -g -O2 $3 -I"$out/$1" -o "$out/$1/fuzz_gzip" "$out/$1/gzip.c" \
            "$root/test/fuzz_gzip.c" "$root"/shim/*.c -lz -lm -pthread
        return
    fi
    if [ ! -f "$out/$1/libzstd.a" ]; then
        # shellcheck disable=SC2086
        (cd "$out/$1" && "$cc" -O2 $3 $4 -DZSTD_DISABLE_ASM -DZSTD_LEGACY_SUPPORT=0 -c \
            "$src"/common/*.c "$src"/compress/*.c "$src"/decompress/*.c && ar rcs libzstd.a ./*.o)
    fi
    # shellcheck disable=SC2086
    "$cc" -g -O2 $3 -I"$out/$1" -I"$src" -o "$out/$1/fuzz_zstd" "$out/$1/zstd.c" \
        "$root/test/fuzz_zstd.c" "$out/$1/libzstd.a" -lm -pthread
}

echo "seed $seed"
build checked "--no-bce --debug" \
    "-DGS_DEBUG=1 -fsanitize=address,undefined -fno-sanitize-recover=undefined" \
    "-DHUF_DISABLE_FAST_DECODE -DHUF_FORCE_DECOMPRESS_X1"
build release "" "" ""
for b in checked release; do
    echo "== $b"
    "$out/$b/fuzz_$format" "$seed" "$seconds" "$out/$b/found"
done
