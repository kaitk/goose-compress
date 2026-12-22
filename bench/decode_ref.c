// Packs a file as zstd chunks with libzstd, and times libzstd's decoder on
// them, as bench/decode.goose times the package's.
//
//   decode_ref pack LEVEL CHUNK IN OUT
//   decode_ref time PACK RUNS
//
// CHUNK bytes of the input at a time go to a frame of its own, with the content
// checksum, or the whole input to one where CHUNK is 0. A pack is each frame
// after two little-endian 32-bit sizes, the frame's and its content's. `time`
// prints the name libzstd, the content's and the frames' sizes, and the median
// and best rate in MB/s (10^6 bytes of content per second) over the runs.
#define _CRT_SECURE_NO_WARNINGS // fopen
#include <zstd.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#endif

static double now(void) {
#ifdef _WIN32
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return (double)t.QuadPart / f.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
#endif
}

static int by_value(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static void put32(unsigned char *p, size_t v) {
    for (int i = 0; i < 4; i++) p[i] = (unsigned char)(v >> (8 * i));
}

static size_t get32(const unsigned char *p) {
    return p[0] | p[1] << 8 | p[2] << 16 | (size_t)p[3] << 24;
}

static unsigned char *read_all(const char *path, size_t *n) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        exit(1);
    }
    fseek(f, 0, SEEK_END);
    *n = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *b = malloc(*n + 1);
    if (fread(b, 1, *n, f) != *n) {
        perror(path);
        exit(1);
    }
    fclose(f);
    return b;
}

static int pack(int level, size_t chunk, const char *from, const char *to) {
    size_t n;
    unsigned char *in = read_all(from, &n);
    if (chunk == 0) chunk = n;
    size_t cap = ZSTD_compressBound(chunk);
    unsigned char *out = malloc(8 + cap);
    ZSTD_CCtx *z = ZSTD_createCCtx();
    ZSTD_CCtx_setParameter(z, ZSTD_c_compressionLevel, level);
    ZSTD_CCtx_setParameter(z, ZSTD_c_checksumFlag, 1);
    FILE *f = fopen(to, "wb");
    if (!f) {
        perror(to);
        return 1;
    }
    for (size_t at = 0; at < n; at += chunk) {
        size_t len = n - at < chunk ? n - at : chunk;
        size_t size = ZSTD_compress2(z, out + 8, cap, in + at, len);
        if (ZSTD_isError(size)) {
            fprintf(stderr, "%s\n", ZSTD_getErrorName(size));
            return 1;
        }
        put32(out, size);
        put32(out + 4, len);
        fwrite(out, 1, 8 + size, f);
    }
    return fclose(f) != 0;
}

static int time_pack(const char *path, int runs) {
    size_t n;
    unsigned char *in = read_all(path, &n);
    size_t most = 0, total = 0, packed = 0;
    for (size_t at = 0; at < n; at += 8 + get32(in + at)) {
        size_t len = get32(in + at + 4);
        if (len > most) most = len;
        total += len;
        packed += get32(in + at);
    }
    unsigned char *out = malloc(most + 1);
    ZSTD_DCtx *z = ZSTD_createDCtx();
    double *rate = malloc(sizeof(double) * runs);
    for (int i = 0; i < runs; i++) {
        double t = now();
        for (size_t at = 0; at < n; at += 8 + get32(in + at)) {
            size_t len = get32(in + at + 4);
            if (ZSTD_decompressDCtx(z, out, len, in + at + 8, get32(in + at)) != len) {
                fprintf(stderr, "libzstd failed\n");
                return 1;
            }
        }
        rate[i] = total / (now() - t) / 1e6;
    }
    qsort(rate, runs, sizeof(double), by_value);
    printf("libzstd %zu %zu %.1f %.1f\n", total, packed, rate[runs / 2], rate[runs - 1]);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 6 && strcmp(argv[1], "pack") == 0) {
        return pack(atoi(argv[2]), (size_t)atol(argv[3]), argv[4], argv[5]);
    }
    if (argc == 4 && strcmp(argv[1], "time") == 0) return time_pack(argv[2], atoi(argv[3]));
    fprintf(stderr, "usage: decode_ref pack LEVEL CHUNK IN OUT\n"
                    "       decode_ref time PACK RUNS\n");
    return 2;
}
