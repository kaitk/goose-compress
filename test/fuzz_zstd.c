/* Compares the package's zstd decoder with libzstd's on made-up frames, most of
   them damaged: both must accept and refuse the same ones, and give the same
   content. scripts/fuzz.sh builds and runs it.

     fuzz_zstd SEED SECONDS [OUTDIR]

   Every frame is copied to a heap block of its exact size, so that the address
   sanitizer sees a read past it. Differences are counted by what each decoder
   said, and the first of each kind are written to OUTDIR. It exits with 1
   where contents differ, or where the package gives more than the limit. */
#define ZSTD_STATIC_LINKING_ONLY
#include "fuzz_zstd.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <zstd.h>
#include <zstd_errors.h>

#define MOST (600 << 10)

static uint64_t seed;

static uint64_t rnd(void) {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed * 0x2545F4914F6CDD1DULL >> 11;
}

static size_t below(size_t n) { return n ? rnd() % n : 0; }

/* Content that uses the format's parts: noise, few symbols, repeats near and
   far, runs, and lines of text with fields that change. */
static size_t content(uint8_t *to, size_t n) {
    size_t at = 0;
    int kinds = 1 + (int)below(31);
    int syms = 1 + (int)below(below(3) ? 40 : 256);
    if (n) to[at++] = (uint8_t)rnd();
    while (at < n) {
        size_t len = 1 + below(below(4) ? 60 : 5000);
        if (len > n - at) len = n - at;
        switch (below(5)) {
        case 0:
            if (kinds & 1) for (size_t i = 0; i < len; i++) to[at++] = (uint8_t)rnd();
            break;
        case 1:
            if (kinds & 2) for (size_t i = 0; i < len; i++) to[at++] = (uint8_t)(32 + below(1 + below(syms)));
            break;
        case 2:
            if (kinds & 4 && at) {
                size_t off = 1 + below(below(2) ? at : at < 40 ? at : 40);
                for (size_t i = 0; i < len; i++, at++) to[at] = to[at - off];
            }
            break;
        case 3:
            if (kinds & 8) { memset(to + at, (int)rnd(), len); at += len; }
            break;
        default:
            if (kinds & 16) {
                char line[128];
                size_t k = (size_t)snprintf(line, sizeof line,
                    "{\"level\":\"%s\",\"id\":%u,\"took\":%u}\n", below(9) ? "info" : "error",
                    (unsigned)below(1000000), (unsigned)below(100));
                if (k > n - at) k = n - at;
                memcpy(to + at, line, k);
                at += k;
            }
        }
    }
    return n;
}

static void set(ZSTD_CCtx *c, ZSTD_cParameter p, int v) {
    if (ZSTD_isError(ZSTD_CCtx_setParameter(c, p, v))) abort();
}

static size_t frame(ZSTD_CCtx *c, uint8_t *to, size_t cap, const uint8_t *from, size_t n, int check) {
    static const int levels[] = {-50, -5, -1, 1, 1, 2, 3, 3, 4, 5, 6, 7, 9, 12, 13, 16, 19, 22};
    ZSTD_CCtx_reset(c, ZSTD_reset_session_and_parameters);
    set(c, ZSTD_c_compressionLevel, levels[below(n > 100000 ? 12 : 18)]);
    set(c, ZSTD_c_checksumFlag, check);
    set(c, ZSTD_c_contentSizeFlag, below(3) > 0);
    if (!below(3)) set(c, ZSTD_c_windowLog, 10 + (int)below(9));
    if (!below(4)) set(c, ZSTD_c_targetCBlockSize, 1340 + (int)below(9000));
    if (!below(5)) set(c, ZSTD_c_literalCompressionMode, 1 + (int)below(2));
    if (!below(5)) set(c, ZSTD_c_minMatch, 3);
    if (!below(4)) {
        /* As a stream, whose frame doesn't know its size, in uneven blocks. */
        ZSTD_outBuffer o = {to, cap, 0};
        size_t at = 0;
        while (at < n) {
            size_t len = 1 + below(n - at);
            ZSTD_inBuffer i = {from + at, len, 0};
            while (i.pos < i.size)
                if (ZSTD_isError(ZSTD_compressStream2(c, &o, &i, ZSTD_e_flush))) abort();
            at += len;
        }
        ZSTD_inBuffer none = {0, 0, 0};
        if (ZSTD_compressStream2(c, &o, &none, ZSTD_e_end)) abort();
        return o.pos;
    }
    size_t k = ZSTD_compress2(c, to, cap, from, n);
    if (ZSTD_isError(k)) abort();
    return k;
}

static void damage(uint8_t *f, size_t *n) {
    int times = below(3) ? 1 : 1 + (int)below(6);
    while (times--) {
        if (!*n) return;
        /* Most of the tables and headers are near the start. */
        size_t span = below(3) ? *n : *n < 200 ? *n : 200;
        size_t at = below(span);
        switch (below(9)) {
        case 0: *n = below(*n + 1); break;
        case 1: f[at] = (uint8_t)rnd(); break;
        case 2: f[at] = below(2) ? 0 : 255; break;
        case 3: f[at] += (uint8_t)(below(2) ? 1 : -1); break;
        case 4: { size_t len = 1 + below(8); if (len > *n - at) len = *n - at;
                  memmove(f + at, f + at + len, *n - at - len); *n -= len; break; }
        case 5: { size_t from = below(*n), len = 1 + below(16);
                  if (len > *n - at) len = *n - at;
                  if (len > *n - from) len = *n - from;
                  memmove(f + at, f + from, len); break; }
        default: f[at] ^= (uint8_t)(1 << below(8));
        }
    }
}

struct kind { int goose; int lib; long count; };
static struct kind kinds[400];
static int nkinds;

static const char *names[] = {"accepted", "Truncated", "Damaged", "TooLarge", "Dictionary", "Unsupported"};

static void differ(int goose, int lib, const uint8_t *f, size_t n, size_t limit, const char *dir) {
    int k = 0;
    while (k < nkinds && (kinds[k].goose != goose || kinds[k].lib != lib)) k++;
    if (k == nkinds) { kinds[nkinds].goose = goose; kinds[nkinds++].lib = lib; }
    if (kinds[k].count++ < 20 && dir) {
        char path[1000];
        snprintf(path, sizeof path, "%s/%s-%d-%ld-limit%zu.zst", dir, names[goose], lib, kinds[k].count, limit);
        FILE *o = fopen(path, "wb");
        if (o) { fwrite(f, 1, n, o); fclose(o); }
    }
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    seed = strtoull(argv[1], 0, 10) * 0x9E3779B97F4A7C15ULL + 1;
    long frames = 0, seconds = atol(argv[2]), accepted = 0, refused = 0, broken = 0, whole = 0;
    const char *dir = argc > 3 ? argv[3] : 0;
    goose_init(1, argv);
    ZSTD_CCtx *c = ZSTD_createCCtx();
    ZSTD_DCtx *d = ZSTD_createDCtx();
    size_t cap = 2 * ZSTD_compressBound(MOST) + 100000;
    uint8_t *plain = malloc(MOST), *f = malloc(cap), *out = malloc(3 * MOST);
    time_t end = time(0) + seconds;
    for (long i = 0; time(0) < end; i++) {
        size_t n = content(plain, below(8) ? below(3000) : below(MOST));
        int check = !below(4);
        size_t k = frame(c, f, cap / 2, plain, n, check);
        if (!below(12)) {
            /* A skippable frame, or a second frame, after it. */
            if (below(2)) k += ZSTD_writeSkippableFrame(f + k, cap - k, plain, below(n + 1), (unsigned)below(16));
            else k += frame(c, f + k, cap / 2, plain, below(n + 1), check);
        }
        int hurt = below(16) > 0;
        if (hurt) damage(f, &k);
        /* libzstd takes no input at all for no frames, and the package for a
           truncated one. */
        if (!k) continue;
        frames++;
        /* Room for it whole, for the frame's own first blocks, or for about it. */
        size_t limit = below(6) ? 3 * MOST : below(2) ? below(n + 1) : n + below(3) - (n > 0);
        uint8_t *exact = malloc(k ? k : 1);
        memcpy(exact, f, k);
        int64_t g = goose_decode((sl_u8){exact, (int64_t)k}, (int64_t)limit);
        int64_t glen;
        const uint8_t *got = goose_content(&glen);
        size_t r = ZSTD_decompressDCtx(d, out, limit, exact, k);
        int lib = ZSTD_isError(r) ? (int)ZSTD_getErrorCode(r) : 0;
        if ((g != 0 && glen != 0) || (size_t)glen > limit) { printf("frame %ld: %lld bytes after error %lld\n", i, (long long)glen, (long long)g); broken++; }
        if (g == 0 && lib == 0) {
            accepted++;
            if ((size_t)glen != r || memcmp(got, out, r)) { printf("frame %ld: contents differ\n", i); broken++; differ(0, 0, exact, k, limit, dir); }
        } else if (g != 0 && lib != 0) {
            refused++;
            /* Too long must not be taken for damaged, on frames that aren't. */
            if (!hurt && (g == 3) != (lib == ZSTD_error_dstSize_tooSmall)) { printf("frame %ld: %s for %s\n", i, names[g], ZSTD_getErrorString(lib)); broken++; }
        } else {
            differ((int)g, lib, exact, k, limit, dir);
        }
        if (!hurt && limit == 3 * MOST) {
            whole++;
            if (g) { printf("frame %ld: refused whole: %s\n", i, names[g]); broken++; differ((int)g, 999, exact, k, limit, dir); }
        }
        free(exact);
    }
    printf("%ld frames: %ld accepted by both, %ld refused by both, %ld whole\n", frames, accepted, refused, whole);
    for (int k = 0; k < nkinds; k++)
        printf("  %ld: the package %s, libzstd %s\n", kinds[k].count, names[kinds[k].goose],
               kinds[k].lib ? ZSTD_getErrorString((ZSTD_ErrorCode)kinds[k].lib) : "accepted");
    return broken != 0;
}
