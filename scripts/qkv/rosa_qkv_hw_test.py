"""Parameterized K-ary QKV ROSA UDP hardware regression."""

from __future__ import annotations

import argparse
import random
import socket
import time

from gen_gold_qkv_k import samx_qkv_k

FPGA_IP = "192.168.0.2"
PC_IP = "192.168.0.3"
PORT = 0x8000


def build_case(rng: random.Random, tokens: int, kb: int, channels: int):
    alphabet = 1 << kb
    q = [[rng.randrange(alphabet) for _ in range(tokens)] for _ in range(channels)]
    k = [[rng.randrange(alphabet) for _ in range(tokens)] for _ in range(channels)]
    v = [[rng.randrange(alphabet) for _ in range(tokens)] for _ in range(channels)]
    gold = [samx_qkv_k(q[ch], k[ch], v[ch]) for ch in range(channels)]
    payload = bytearray()
    for token in range(tokens):
        payload.append(sum(q[ch][token] << (ch * kb) for ch in range(channels)))
        payload.append(sum(k[ch][token] << (ch * kb) for ch in range(channels)))
        payload.append(sum(v[ch][token] << (ch * kb) for ch in range(channels)))
    return bytes(payload), gold


def count_errors(data: bytes, gold: list[list[int]], tokens: int,
                 kb: int, channels: int) -> int:
    errors = 0
    mask = (1 << kb) - 1
    for token in range(tokens):
        byte = data[token]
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


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--C", type=int, required=True)
    parser.add_argument("--frames", type=int, default=20)
    parser.add_argument("--T", type=int, default=256)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--host-ip", default=PC_IP)
    parser.add_argument("--fpga-ip", default=FPGA_IP)
    parser.add_argument("--port", type=lambda value: int(value, 0), default=PORT)
    parser.add_argument("--progress-every", type=int, default=1,
                        help="print one progress line every N frames (0 disables)")
    args = parser.parse_args()

    if args.C * args.KB > 8 or args.C * (args.KB + 1) > 8:
        raise ValueError("request or reply symbols do not fit one byte")

    rng = random.Random(args.seed)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((args.host_ip, args.port))
    sock.settimeout(args.timeout)

    channel_tokens = token_errors = failed_frames = retries = 0
    started = time.time()
    for frame in range(args.frames):
        payload, gold = build_case(rng, args.T, args.KB, args.C)
        data = None
        for _ in range(4):
            sock.sendto(payload, (args.fpga_ip, args.port))
            try:
                data, _ = sock.recvfrom(4096)
                break
            except socket.timeout:
                retries += 1
        if data is None or len(data) != args.T:
            failed_frames += 1
            print(f"[frame {frame}] FAILED reply={0 if data is None else len(data)}")
            continue

        errors = count_errors(data, gold, args.T, args.KB, args.C)
        channel_tokens += args.T * args.C
        token_errors += errors
        if errors or (args.progress_every and
                      (frame % args.progress_every == 0 or frame == args.frames - 1)):
            print(f"[frame {frame}] {args.T} tokens x {args.C}ch: "
                  f"{'OK' if errors == 0 else f'{errors} errors'}")

    elapsed = time.time() - started
    print("=" * 48)
    print(f"KB={args.KB} C={args.C} Frames: {args.frames} "
          f"({failed_frames} failed, {retries} retries), "
          f"channel-token checks: {channel_tokens}, errors: {token_errors}")
    if elapsed:
        print(f"Elapsed {elapsed:.2f}s ({channel_tokens / elapsed:,.0f} channel-token/s)")
    print("RESULT: ALL PASS" if token_errors == 0 and failed_frames == 0
          else "RESULT: FAILURES")


if __name__ == "__main__":
    main()
