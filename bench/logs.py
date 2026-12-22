#!/usr/bin/env python3
"""Writes made-up JSON log lines, the same bytes each run, for bench/decode.sh:

    bench/logs.py OUT BYTES
"""

import random
import sys
import time

ROUTES = ["/orders/{}", "/orders/{}/items", "/login", "/search?q={}", "/health", "/files/{}"]
MESSAGES = ["cache miss for key user:{}", "job {} finished", "retrying after {} ms",
            "session {} refreshed", "validation failed: expected a number, got {}"]


def main():
    path, size = sys.argv[1], int(sys.argv[2])
    r = random.Random(7)
    now = 1_790_000_000_000
    lines = []
    left = size
    while left > 0:
        now += r.randrange(200)
        at = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(now // 1000)) + f".{now % 1000:03}Z"
        if r.random() < 0.6:
            status = r.choices([200, 201, 304, 404, 500], [90, 4, 3, 2, 1])[0]
            line = (f'{{"time":"{at}","level":"{"error" if status == 500 else "info"}",'
                    f'"service":"{r.choice(["api", "web"])}","msg":"request completed",'
                    f'"method":"{r.choice(["GET", "GET", "GET", "POST"])}",'
                    f'"path":"{r.choice(ROUTES).format(r.randrange(200_000))}",'
                    f'"status":{status},"duration_ms":{r.lognormvariate(2.5, 1):.2f},'
                    f'"trace_id":"{r.getrandbits(128):032x}","span_id":"{r.getrandbits(64):016x}",'
                    f'"remote":"192.0.2.{r.randrange(255)}"}}\n')
        else:
            line = (f'{{"time":"{at}","level":"{r.choice(["debug", "info", "info", "warn"])}",'
                    f'"service":"worker","msg":"{r.choice(MESSAGES).format(r.randrange(50_000))}",'
                    f'"trace_id":"{r.getrandbits(128):032x}","pid":{r.randrange(4000, 4009)}}}\n')
        lines.append(line)
        left -= len(line)
    with open(path, "wb") as f:
        f.write("".join(lines).encode()[:size])


if __name__ == "__main__":
    main()
