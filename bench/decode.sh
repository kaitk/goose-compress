#!/bin/sh
# Decodes zstd frames that libzstd wrote with the package's decoder and with
# libzstd's, and prints a Markdown table: the frames' share of the content, and
# the median and best rate in MB/s of content over the runs. Both check each
# frame's checksum. bench/build.sh builds what it runs.
#
# RUNS (default 20): the runs of each. CHUNK (default 262144) splits the log
# lines, each chunk a frame of its own; the other files are one frame each.
set -eu
# awk prints decimal commas under some locales.
export LC_ALL=C

root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/build/bench
runs=${RUNS:-20}

echo "| Content | Level | Decoder | Ratio | MB/s, median | MB/s, best |"
echo "|---|---:|---|---:|---:|---:|"
row() { # file level chunk
    pack=$out/$1-$2.pack
    "$out/decode_ref" pack "$2" "$3" "$out/corpus/$1" "$pack"
    for lib in decode "decode_ref time"; do
        # shellcheck disable=SC2086
        "$out"/$lib "$pack" "$runs" | awk -v f="$1" -v l="$2" '{
            printf "| %s | %s | %s | %.3f | %s | %s |\n", f, l, $1, $3 / $2, $4, $5
        }'
    done
}
for level in 1 3 9 19; do row logs.json "$level" "${CHUNK:-262144}"; done
for f in dickens webster xml x-ray; do row $f 3 0; done
