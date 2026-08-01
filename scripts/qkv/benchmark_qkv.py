"""Reproducible software and FPGA benchmarks for K-ary QKV ROSA."""

from __future__ import annotations

import argparse
import csv
import json
import random
import socket
import statistics
import time
from pathlib import Path

from gen_gold_qkv_k import samx_qkv_k
from verify_260222_semantics import rosa_slow_ref

FPGA_IP = "192.168.0.2"
PC_IP = "192.168.0.3"
PORT = 0x8000


def percentile(values: list[float], fraction: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round((len(ordered) - 1) * fraction))]


def make_streams(rng: random.Random, kb: int, channels: int, tokens: int):
    alphabet = 1 << kb
    q = [[rng.randrange(alphabet) for _ in range(tokens)] for _ in range(channels)]
    k = [[rng.randrange(alphabet) for _ in range(tokens)] for _ in range(channels)]
    v = [[rng.randrange(alphabet) for _ in range(tokens)] for _ in range(channels)]
    return q, k, v


def pack_request(q, k, v, kb: int, channels: int, tokens: int) -> bytes:
    payload = bytearray()
    for token in range(tokens):
        payload.append(sum(q[ch][token] << (ch * kb) for ch in range(channels)))
        payload.append(sum(k[ch][token] << (ch * kb) for ch in range(channels)))
        payload.append(sum(v[ch][token] << (ch * kb) for ch in range(channels)))
    return bytes(payload)


def count_reply_errors(data: bytes, gold: list[list[int]], kb: int,
                       channels: int, tokens: int) -> int:
    """Count symbol/nomatch mismatches in one packed FPGA reply."""
    if len(data) != tokens:
        return tokens * channels
    mask = (1 << kb) - 1
    errors = 0
    for token, byte in enumerate(data):
        for channel in range(channels):
            shift = channel * (kb + 1)
            got_y = (byte >> shift) & mask
            got_nomatch = (byte >> (shift + kb)) & 1
            expected = gold[channel][token]
            if got_nomatch != int(expected < 0):
                errors += 1
            elif expected >= 0 and got_y != expected:
                errors += 1
    return errors


def software_benchmark(kb: int, channels: int, tokens: int, iterations: int,
                       seed: int, run_bruteforce: bool = True):
    rng = random.Random(seed)
    sam_times = []
    brute_times = []
    for _ in range(iterations):
        q, k, v = make_streams(rng, kb, channels, tokens)
        started = time.perf_counter()
        for ch in range(channels):
            samx_qkv_k(q[ch], k[ch], v[ch])
        sam_times.append(time.perf_counter() - started)
        if kb == 4 and run_bruteforce:
            started = time.perf_counter()
            for ch in range(channels):
                rosa_slow_ref(q[ch], k[ch], v[ch])
            brute_times.append(time.perf_counter() - started)
    return sam_times, brute_times


def fpga_benchmark(kb: int, channels: int, tokens: int, frames: int, seed: int,
                   timeout: float, host_ip: str, fpga_ip: str, port: int):
    rng = random.Random(seed)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((host_ip, port))
    sock.settimeout(timeout)
    latencies = []
    retries = 0
    failures = 0
    token_errors = 0
    for _ in range(frames):
        q, k, v = make_streams(rng, kb, channels, tokens)
        gold = [samx_qkv_k(q[ch], k[ch], v[ch]) for ch in range(channels)]
        payload = pack_request(q, k, v, kb, channels, tokens)
        started = time.perf_counter()
        try:
            sock.sendto(payload, (fpga_ip, port))
            data, _ = sock.recvfrom(4096)
        except socket.timeout:
            retries += 1
            failures += 1
            continue
        elapsed = time.perf_counter() - started
        errors = count_reply_errors(data, gold, kb, channels, tokens)
        if errors:
            failures += 1
            token_errors += errors
            continue
        latencies.append(elapsed)
    sock.close()
    return latencies, retries, failures, token_errors


def summarize(name: str, kb: int, channels: int, tokens: int, values: list[float],
              failures: int = 0, retries: int = 0, token_errors: int = 0):
    checks = tokens * channels
    total_checks = checks * len(values)
    total_time = sum(values)
    return {
        "name": name,
        "kb": kb,
        "channels": channels,
        "tokens_per_frame": tokens,
        "samples": len(values),
        "failures": failures,
        "retries": retries,
        "token_errors": token_errors,
        "mean_latency_ms": 1000 * statistics.mean(values),
        "median_latency_ms": 1000 * statistics.median(values),
        "p95_latency_ms": 1000 * percentile(values, 0.95),
        "min_latency_ms": 1000 * min(values),
        "max_latency_ms": 1000 * max(values),
        "throughput_channel_tokens_s": total_checks / total_time,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--C", type=int, required=True)
    parser.add_argument("--T", type=int, default=256)
    parser.add_argument("--software-iterations", type=int, default=30)
    parser.add_argument("--fpga-frames", type=int, default=1000)
    parser.add_argument("--seed", type=int, default=20260801)
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--host-ip", default=PC_IP)
    parser.add_argument("--fpga-ip", default=FPGA_IP)
    parser.add_argument("--port", type=lambda value: int(value, 0), default=PORT)
    parser.add_argument("--skip-fpga", action="store_true")
    parser.add_argument("--skip-bruteforce", action="store_true",
                        help="skip the O(T^3)-style 260222 reference for KB=4")
    parser.add_argument("--out-prefix", type=Path, required=True)
    args = parser.parse_args()

    rows = []
    sam_times, brute_times = software_benchmark(
        args.KB, args.C, args.T, args.software_iterations, args.seed,
        run_bruteforce=not args.skip_bruteforce)
    rows.append(summarize("python_sam", args.KB, args.C, args.T, sam_times))
    if brute_times:
        rows.append(summarize("python_260222_bruteforce", args.KB, args.C, args.T, brute_times))
    if not args.skip_fpga:
        fpga_times, retries, failures, token_errors = fpga_benchmark(
            args.KB, args.C, args.T, args.fpga_frames, args.seed, args.timeout,
            args.host_ip, args.fpga_ip, args.port)
        if fpga_times:
            rows.append(summarize("fpga_udp_e2e_verified", args.KB, args.C, args.T,
                                  fpga_times, failures, retries, token_errors))

    args.out_prefix.parent.mkdir(parents=True, exist_ok=True)
    json_path = args.out_prefix.with_suffix(".json")
    csv_path = args.out_prefix.with_suffix(".csv")
    json_path.write_text(json.dumps(rows, indent=2), encoding="utf-8")
    with csv_path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    for row in rows:
        print(json.dumps(row, ensure_ascii=False))
    print(f"json={json_path} csv={csv_path}")


if __name__ == "__main__":
    main()
