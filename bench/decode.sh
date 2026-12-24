#!/bin/sh
# Decodes zstd frames that libzstd wrote with the package's decoder and with
# libzstd's, or with FORMAT=gzip members that zlib-ng wrote with the package's,
# libdeflate's, and zlib-ng's, and prints a Markdown table: the frames' share of
# the content, and the median and best rate in MB/s of content over the runs. All
# check each checksum. bench/build.sh builds what it runs.
#
# RUNS (default 20): the runs of each. CHUNK (default 262144) splits the log
# lines and OTLP messages, each chunk a frame of its own; the other files are one
# frame each.
set -eu
# awk prints decimal commas under some locales.
export LC_ALL=C

root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/build/bench
runs=${RUNS:-20}
format=${FORMAT:-zstd}
libs=libzstd
[ "$format" = zstd ] || libs="libdeflate zlib-ng"

echo "| Content | Level | Decoder | Ratio | MB/s, median | MB/s, best |"
echo "|---|---:|---|---:|---:|---:|"
row() { # file level chunk
    pack=$out/$1-$2.$format
    "$out/decode_ref" pack "$format" "$2" "$3" "$out/corpus/$1" "$pack"
    for lib in goose $libs; do
        case $lib in
        goose) "$out/decode" "$format" "$pack" "$runs" ;;
        *) "$out/decode_ref" time "$lib" "$pack" "$runs" ;;
        esac | awk -v f="$1" -v l="$2" '{
            printf "| %s | %s | %s | %.3f | %s | %s |\n", f, l, $1, $3 / $2, $4, $5
        }'
    done
}
levels="1 3 9 19"
[ "$format" = zstd ] || levels="1 6 9"
for level in $levels; do row logs.json "$level" "${CHUNK:-262144}"; done
[ "$format" = zstd ] || for level in $levels; do row logs.otlp "$level" "${CHUNK:-262144}"; done
level=3
[ "$format" = zstd ] || level=6
for f in dickens webster xml x-ray; do row $f $level 0; done
