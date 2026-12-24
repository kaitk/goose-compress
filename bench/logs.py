#!/usr/bin/env python3
"""Writes made-up log lines, the same bytes each run, for bench/decode.sh: as JSON,
or as the protobuf log records of an OTLP request, each line's fields its
attributes:

    bench/logs.py OUT BYTES [otlp]
"""

import json
import random
import sys
import time

ROUTES = ["/orders/{}", "/orders/{}/items", "/login", "/search?q={}", "/health", "/files/{}"]
MESSAGES = ["cache miss for key user:{}", "job {} finished", "retrying after {} ms",
            "session {} refreshed", "validation failed: expected a number, got {}"]


def field(n, body):
    """A protobuf field: a length and bytes, or a fixed64 for an int."""
    if isinstance(body, int):
        return bytes([n << 3 | 1]) + body.to_bytes(8, "little")
    head, size = bytes([n << 3 | 2]), len(body)
    while size > 127:
        head += bytes([size & 127 | 128])
        size >>= 7
    return head + bytes([size]) + body


def otlp(line, now):
    """The line as a LogRecord, field 2 of a ScopeLogs."""
    d = json.loads(line)
    record = field(1, now * 1_000_000) + field(3, d["level"].upper().encode())
    record += field(5, field(1, d["msg"].encode()))
    for k, v in d.items():
        if k not in ("time", "level", "msg", "trace_id", "span_id"):
            record += field(6, field(1, k.encode()) + field(2, field(1, str(v).encode())))
    record += field(9, bytes.fromhex(d["trace_id"]))
    if "span_id" in d:
        record += field(10, bytes.fromhex(d["span_id"]))
    return field(2, record + field(11, now * 1_000_000 + 250_000))


def main():
    path, size = sys.argv[1], int(sys.argv[2])
    r = random.Random(7)
    now = 1_790_000_000_000
    as_otlp = sys.argv[3:] == ["otlp"]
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
        line = otlp(line, now) if as_otlp else line.encode()
        lines.append(line)
        left -= len(line)
    with open(path, "wb") as f:
        f.write(b"".join(lines)[:size])


if __name__ == "__main__":
    main()
