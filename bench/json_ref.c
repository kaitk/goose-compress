// Times one-shot gzip of a small body with libdeflate or zlib-ng, as
// bench/json.goose times the package's: BATCHES batches of PER calls, after one
// call that sets the compressor up. A server keeps one compressor a thread, so
// libdeflate reuses one compressor across calls, and zlib-ng one stream, reset
// with zng_deflateReset before each call.
//
//   json_ref libdeflate|zlib-ng LEVEL FILE BATCHES PER
//
// Prints the library, level, input and output sizes, and the median and best
// batch's ns per call, as bench/json.goose does.
#define _CRT_SECURE_NO_WARNINGS // fopen
#include <libdeflate.h>
#include <zlib-ng.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#endif

static double now_ns(void) {
#ifdef _WIN32
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return (double)t.QuadPart * 1e9 / f.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e9 + ts.tv_nsec;
#endif
}

static int by_value(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static struct libdeflate_compressor *ld;
static zng_stream zs;

static size_t once(const unsigned char *in, size_t n, unsigned char *out, size_t cap) {
    if (ld) {
        return libdeflate_gzip_compress(ld, in, n, out, cap);
    }
    if (zng_deflateReset(&zs) != Z_OK) {
        return 0;
    }
    zs.next_in = in;
    zs.avail_in = (uint32_t)n;
    zs.next_out = out;
    zs.avail_out = (uint32_t)cap;
    return zng_deflate(&zs, Z_FINISH) == Z_STREAM_END ? zs.total_out : 0;
}

int main(int argc, char **argv) {
    if (argc != 6) {
        fprintf(stderr, "usage: json_ref libdeflate|zlib-ng LEVEL FILE BATCHES PER\n");
        return 2;
    }
    const char *lib = argv[1];
    int level = atoi(argv[2]);
    int batches = atoi(argv[4]);
    int per = atoi(argv[5]);
    if (batches <= 0 || per <= 0) {
        fprintf(stderr, "bad arguments\n");
        return 2;
    }
    if (strcmp(lib, "libdeflate") == 0) {
        ld = libdeflate_alloc_compressor(level);
        if (!ld) {
            fprintf(stderr, "libdeflate has no level %d\n", level);
            return 2;
        }
    } else if (strcmp(lib, "zlib-ng") == 0) {
        if (zng_deflateInit2(&zs, level, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
            fprintf(stderr, "zlib-ng has no level %d\n", level);
            return 2;
        }
    } else {
        fprintf(stderr, "unknown library %s\n", lib);
        return 2;
    }
    FILE *f = fopen(argv[3], "rb");
    if (!f) {
        perror(argv[3]);
        return 1;
    }
    fseek(f, 0, SEEK_END);
    size_t n = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *in = malloc(n ? n : 1);
    if (fread(in, 1, n, f) != n) {
        perror(argv[3]);
        return 1;
    }
    fclose(f);
    size_t cap = n + n / 8 + 1024;
    unsigned char *out = malloc(cap);
    size_t size = once(in, n, out, cap);
    if (size == 0) {
        fprintf(stderr, "%s failed at level %d\n", lib, level);
        return 1;
    }
    double *ns = malloc(sizeof(double) * batches);
    for (int b = 0; b < batches; b++) {
        double t = now_ns();
        for (int i = 0; i < per; i++) {
            size |= once(in, n, out, cap) == 0 ? (size_t)1 << 62 : 0;
        }
        ns[b] = (now_ns() - t) / per;
    }
    if (size >> 62) {
        fprintf(stderr, "%s failed at level %d\n", lib, level);
        return 1;
    }
    qsort(ns, batches, sizeof(double), by_value);
    printf("%s %d %zu %zu %.0f %.0f\n", lib, level, n, size, ns[batches / 2], ns[0]);
    return 0;
}
