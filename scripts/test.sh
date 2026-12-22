#!/bin/sh
# Runs every test this repository has, and fails on the first step that fails:
# the typecheck of each root file under test/ and bench/, the tests under
# test/<area>/ (test/run_tests.py, which reports all of its failures), then
# test/encode.goose built with goose build and its output checked against gzip
# and Python's zlib (scripts/roundtrip.py).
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

step "build test/encode.goose"
mkdir -p "$root/build"
"$goose" build ${CC:+--cc "$CC"} -o "$root/build/encode" "$root/test/encode.goose"

step "roundtrip.py"
python3 "$root/scripts/roundtrip.py" "$root/build/encode$exe"
