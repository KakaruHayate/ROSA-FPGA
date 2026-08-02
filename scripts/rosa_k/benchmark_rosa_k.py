"""CPU and optional FPGA benchmark for single-stream K-ary ROSA."""

from __future__ import annotations

import argparse
import json
import random
import socket
import statistics
import time
from pathlib import Path

from gen_gold_k import rosa


FPGA_IP = "192.168.0.2"
HOST_IP = "192.168.0.3"
PORT = 0x8000


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round((len(ordered) - 1) * fraction))]


def summarize(name: str, values: list[float], tokens: int, channels: int,
              failures: int = 0, retries: int = 0, errors: int = 0) -> dict:
    total = tokens * channels * len(values)
    elapsed = sum(values)
    return {
        "name": name,
        "samples": len(values),
        "mean_latency_ms": statistics.mean(values) * 1000,
        "median_latency_ms": statistics.median(values) * 1000,
        "p95_latency_ms": percentile(values, 0.95) * 1000,
        "throughput_channel_tokens_s": total / elapsed,
        "failures": failures,
        "retries": retries,
        "token_errors": errors,
    }


def make_case(rng: random.Random, kb: int, channels: int, tokens: int):
    alphabet = 1 << kb
    streams = [[rng.randrange(alphabet) for _ in range(tokens)]
               for _ in range(channels)]
    gold = [rosa(stream) for stream in streams]
    payload = bytes(sum(streams[ch][token] << (ch * kb)
                        for ch in range(channels))
                    for token in range(tokens))
    return payload, gold


def count_errors(data: bytes, gold: list[list[int]], kb: int,
                 channels: int, tokens: int) -> int:
    if len(data) != 2 * tokens:
        return tokens * channels
    mask = (1 << kb) - 1
    errors = 0
    for token in range(tokens):
        word = (data[2 * token] << 8) | data[2 * token + 1]
        for channel in range(channels):
            field = (word >> (channel * (kb + 1))) & ((1 << (kb + 1)) - 1)
            got_nomatch = (field >> kb) & 1
            got_y = field & mask
            expected = gold[channel][token]
            if got_nomatch != int(expected < 0):
                errors += 1
            elif expected >= 0 and got_y != expected:
                errors += 1
    return errors


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--C", type=int, required=True)
    parser.add_argument("--T", type=int, default=256)
    parser.add_argument("--cpu-samples", type=int, default=1000)
    parser.add_argument("--fpga-frames", type=int, default=1000)
    parser.add_argument("--seed", type=int, default=20260802)
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--host-ip", default=HOST_IP)
    parser.add_argument("--fpga-ip", default=FPGA_IP)
    parser.add_argument("--port", type=lambda value: int(value, 0), default=PORT)
    parser.add_argument("--skip-fpga", action="store_true")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    if args.C * args.KB > 8 or args.C * (args.KB + 1) > 16:
        raise ValueError("configuration does not fit the byte/word protocol")

    rng = random.Random(args.seed)
    cpu_times = []
    alphabet = 1 << args.KB
    for _ in range(args.cpu_samples):
        inputs = [[rng.randrange(alphabet) for _ in range(args.T)]
                  for _ in range(args.C)]
        started = time.perf_counter()
        for stream in inputs:
            rosa(stream)
        cpu_times.append(time.perf_counter() - started)

    rows = [summarize("python_rosa", cpu_times, args.T, args.C)]

    if not args.skip_fpga:
        rng = random.Random(args.seed)
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((args.host_ip, args.port))
        sock.settimeout(args.timeout)
        fpga_times = []
        failures = retries = errors = 0
        for _ in range(args.fpga_frames):
            payload, gold = make_case(rng, args.KB, args.C, args.T)
            started = time.perf_counter()
            try:
                sock.sendto(payload, (args.fpga_ip, args.port))
                data, _ = sock.recvfrom(4096)
            except socket.timeout:
                failures += 1
                retries += 1
                continue
            elapsed = time.perf_counter() - started
            frame_errors = count_errors(data, gold, args.KB, args.C, args.T)
            if frame_errors:
                failures += 1
                errors += frame_errors
            else:
                fpga_times.append(elapsed)
        sock.close()
        if fpga_times:
            rows.append(summarize("fpga_udp_e2e_verified", fpga_times,
                                  args.T, args.C, failures, retries, errors))

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(rows, indent=2), encoding="utf-8")
    for row in rows:
        print(json.dumps(row))
    print(f"json={args.out}")


if __name__ == "__main__":
    main()
