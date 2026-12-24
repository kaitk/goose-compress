/* What test/fuzz_zstd.c and test/fuzz_gzip.c share: random numbers, content,
   and damage. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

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
