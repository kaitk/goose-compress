#!/bin/sh
# Runs every test this repository has, and fails on the first step that fails:
# the typecheck of each root file under test/ and bench/, the tests under
# test/<area>/ (test/run_tests.py, which reports all of its failures), then
# test/encode.goose and test/decode.goose built with goose build, the encoder's
# output checked against gzip, zstd, and Python's zlib (scripts/roundtrip.py),
# and the decoders' against libzstd (scripts/decode.py) and zlib
# (scripts/decode_gzip.py).
#
# GOOSE or GOOSE_COMMIT names the compiler (default: the pinned release,
# scripts/goose.sh), and CC the C compiler for goose build (default: the one
# goose build finds).
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/goose.sh"
goose=$GOOSE
case $(uname -s) in
MINGW* | MSYS*) exe=.exe ;;
*) exe= ;;
esac

step() {
    echo
    echo "== $*"
}

step "goose format --check"
# Not $root itself: build/ holds the Goose release, with files that would fail.
"$goose" format --check "$root"/*.goose "$root/test" "$root/bench"

for f in "$root"/test/*.goose "$root"/bench/*.goose; do
    step "check ${f#"$root"/}"
    "$goose" check "$f"
done

step "test/run_tests.py"
python3 "$root/test/run_tests.py"

step "build test/encode.goose and test/decode.goose"
mkdir -p "$root/build"
"$goose" build ${CC:+--cc "$CC"} -o "$root/build/encode" "$root/test/encode.goose"
"$goose" build ${CC:+--cc "$CC"} -o "$root/build/decode" "$root/test/decode.goose"

step "roundtrip.py"
python3 "$root/scripts/roundtrip.py" "$root/build/encode$exe" --decode "$root/build/decode$exe"

step "decode.py"
python3 "$root/scripts/decode.py" "$root/build/decode$exe"

step "decode_gzip.py"
python3 "$root/scripts/decode_gzip.py" "$root/build/decode$exe"
