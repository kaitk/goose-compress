/* Compares the package's gzip decoder with zlib's on made-up members, most of
   them damaged: both must accept and refuse the same ones, and give the same
   content. scripts/fuzz.sh builds and runs it.

     fuzz_gzip SEED SECONDS [OUTDIR]

   A damaged DEFLATE stream that zlib still takes gets a trailer with the checksum
   of what zlib makes of it, so that the package has to take it too, and not only
   find the checksum wrong. Every input is copied to a heap block of its exact
   size, so that the address sanitizer sees a read past it. The first inputs that
   break a rule are written to OUTDIR, and it then exits with 1. */
#include "fuzz_gzip.h"
#include "fuzz.h"
#include <stdlib.h>
#include <time.h>
#include <zlib.h>

#define MOST (600 << 10)
#define ROOM (4 * MOST)

static const char *names[] = {"accepted", "Truncated", "Damaged", "TooLarge", "Dictionary", "Unsupported"};

/* content as a raw DEFLATE stream, with random options and flushes. */
static size_t deflated(uint8_t *to, size_t cap, uint8_t *from, size_t n) {
    static const int strategies[] = {Z_DEFAULT_STRATEGY, Z_DEFAULT_STRATEGY, Z_FILTERED, Z_HUFFMAN_ONLY, Z_RLE, Z_FIXED};
    static const int flushes[] = {Z_NO_FLUSH, Z_PARTIAL_FLUSH, Z_SYNC_FLUSH, Z_FULL_FLUSH, Z_BLOCK};
    z_stream z = {0};
    if (deflateInit2(&z, (int)below(10), Z_DEFLATED, -9 - (int)below(7), 1 + (int)below(9), strategies[below(6)]) != Z_OK) abort();
    z.next_out = to;
    z.avail_out = (uInt)cap;
    size_t at = 0;
    if (!below(3)) {
        while (at < n) {
            size_t len = 1 + below(n - at);
            z.next_in = from + at;
            z.avail_in = (uInt)len;
            if (deflate(&z, flushes[below(5)]) != Z_OK || z.avail_in) abort();
            at += len;
        }
    }
    z.next_in = from + at;
    z.avail_in = (uInt)(n - at);
    if (deflate(&z, Z_FINISH) != Z_STREAM_END) abort();
    deflateEnd(&z);
    return z.total_out;
}

/* Decodes one stream with zlib, raw or a gzip member by `bits`. Returns the
   input it took, or 0 where it refuses it or it doesn't end. */
static size_t inflated(int bits, uint8_t *out, size_t *made, uint8_t *in, size_t n) {
    z_stream z = {0};
    if (inflateInit2(&z, bits) != Z_OK) abort();
    z.next_in = in;
    z.avail_in = (uInt)n;
    z.next_out = out + *made;
    z.avail_out = (uInt)(ROOM - *made);
    int r = inflate(&z, Z_FINISH);
    if (r == Z_BUF_ERROR && !z.avail_out) *made = ROOM + 1;
    inflateEnd(&z);
    if (r != Z_STREAM_END) return 0;
    *made += z.total_out;
    return z.total_in;
}

static void put32(uint8_t *to, uint32_t v) {
    for (int i = 0; i < 4; i++) to[i] = (uint8_t)(v >> (8 * i));
}

static size_t header(uint8_t *to) {
    static const uint8_t plain[] = {0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3};
    memcpy(to, plain, 10);
    if (below(3)) return 10;
    size_t at = 10;
    int flags = to[3] = (uint8_t)below(32);
    if (flags & 4) {
        size_t len = below(300);
        to[at++] = (uint8_t)len;
        to[at++] = (uint8_t)(len >> 8);
        while (len--) to[at++] = (uint8_t)rnd();
    }
    for (int flag = 8; flag <= 16; flag *= 2) {
        if (!(flags & flag)) continue;
        for (size_t len = below(20); len; len--) to[at++] = (uint8_t)(1 + below(255));
        to[at++] = 0;
    }
    if (flags & 2) {
        uint32_t crc = (uint32_t)crc32(0, to, (uInt)at);
        to[at++] = (uint8_t)crc;
        to[at++] = (uint8_t)(crc >> 8);
    }
    return at;
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    seed = strtoull(argv[1], 0, 10) * 0x9E3779B97F4A7C15ULL + 1;
    long inputs = 0, accepted = 0, refused = 0, over = 0, damaged_taken = 0, broken = 0;
    long said[6] = {0};
    goose_init(1, argv);
    size_t cap = 4 * MOST + 100000;
    uint8_t *plain = malloc(MOST), *f = malloc(cap), *out = malloc(ROOM + 1);
    time_t end = time(0) + atol(argv[2]);
    while (time(0) < end) {
        size_t k = 0, want = 0;
        int hurt = 0, cut = 0;
        for (int members = below(12) ? 1 : 2 + (int)below(3); members; members--) {
            size_t n = content(plain, below(8) ? below(3000) : below(MOST / 4));
            k += header(f + k);
            size_t raw = deflated(f + k, MOST, plain, n);
            /* Damage to the stream alone, which its trailer then allows for. */
            if (below(3)) {
                hurt = 1;
                damage(f + k, &raw);
                size_t made = 0;
                size_t took = inflated(-15, out, &made, f + k, raw);
                if (took) {
                    raw = took;
                    damaged_taken++;
                    put32(f + k + raw, (uint32_t)crc32(0, out, (uInt)made));
                    put32(f + k + raw + 4, (uint32_t)made);
                    k += raw + 8;
                    continue;
                }
            }
            k += raw;
            put32(f + k, (uint32_t)crc32(0, plain, (uInt)n));
            put32(f + k + 4, (uint32_t)n);
            k += 8;
        }
        if (!below(4)) {
            hurt = 1;
            damage(f, &k);
        } else if (!hurt && !below(8)) {
            /* Cut, where no member ends. */
            k -= 1 + below(7);
            cut = 1;
        }
        uint8_t *exact = malloc(k ? k : 1);
        memcpy(exact, f, k);
        int good = k > 0;
        for (size_t at = 0; good && at < k;) {
            size_t took = inflated(31, out, &want, exact + at, k - at);
            at += took;
            good = took > 0;
        }
        inputs++;
        /* Room for it all, less than it, or about it. */
        size_t limit = below(4) ? ROOM : below(2) ? below(want + 1) : want + below(3) - (want > 0);
        int64_t g = goose_decode((sl_u8){exact, (int64_t)k}, (int64_t)limit);
        int64_t len;
        const uint8_t *got = goose_content(&len);
        said[g]++;
        const char *wrong = 0;
        if (want > ROOM) wrong = g == 0 ? "accepted what zlib finds too long" : 0;
        else if (g && len) wrong = "content after an error";
        else if (!good && g == 0) wrong = "accepted what zlib refuses";
        else if (good && want > limit && g != 3) wrong = "not too large";
        else if (good && want <= limit && g) wrong = "refused what zlib accepts";
        else if (g == 0 && ((size_t)len != want || memcmp(got, out, want))) wrong = "contents differ";
        else if (cut && limit == ROOM && g != 1) wrong = "cut, and not truncated";
        else if (!hurt && !cut && !good) wrong = "zlib refuses a whole input";
        if (good && want > limit) over++;
        else if (g == 0) accepted++;
        else refused++;
        if (wrong) {
            printf("input %ld: %s: the package %s, limit %zu, zlib %s, %zu bytes\n", inputs, wrong,
                   names[g], limit, good ? "accepted" : "refused", want);
            if (broken++ < 20 && argc > 3) {
                char path[1000];
                snprintf(path, sizeof path, "%s/%ld-limit%zu.gz", argv[3], broken, limit);
                FILE *o = fopen(path, "wb");
                if (o) { fwrite(exact, 1, k, o); fclose(o); }
            }
        }
        free(exact);
    }
    printf("%ld inputs: %ld accepted by both, %ld refused by both, %ld over the limit, %ld wrong\n",
           inputs, accepted, refused, over, broken);
    printf("  damaged streams that zlib takes: %ld\n", damaged_taken);
    for (int i = 1; i < 6; i++) if (said[i]) printf("  %s: %ld\n", names[i], said[i]);
    return broken != 0;
}
