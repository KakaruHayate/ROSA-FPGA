"""Parameterized single-stream K-ary ROSA UDP hardware regression."""

from __future__ import annotations

import argparse
import random
import socket
import time

from gen_gold_k import rosa

FPGA_IP = "192.168.0.2"
PC_IP = "192.168.0.3"
PORT = 0x8000


def build_case(rng: random.Random, tokens: int, kb: int, channels: int):
    alphabet = 1 << kb
    streams = [[rng.randrange(alphabet) for _ in range(tokens)]
               for _ in range(channels)]
    gold = [rosa(stream) for stream in streams]
    payload = bytes(sum(streams[ch][token] << (ch * kb)
                        for ch in range(channels))
                    for token in range(tokens))
    expected = bytearray()
    for token in range(tokens):
        word = 0
        for channel in range(channels):
            value = gold[channel][token]
            field = (1 << kb) if value < 0 else value
            word |= field << (channel * (kb + 1))
        expected.extend(((word >> 8) & 0xFF, word & 0xFF))
    return payload, bytes(expected)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(2, 4), required=True)
    parser.add_argument("--C", type=int, required=True)
    parser.add_argument("--frames", type=int, default=20)
    parser.add_argument("--T", type=int, default=256)
    parser.add_argument("--seed", type=int, default=20260802)
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--host-ip", default=PC_IP)
    parser.add_argument("--fpga-ip", default=FPGA_IP)
    parser.add_argument("--port", type=lambda value: int(value, 0), default=PORT)
    parser.add_argument("--progress-every", type=int, default=1)
    args = parser.parse_args()

    if args.C * args.KB > 8 or args.C * (args.KB + 1) > 16:
        raise ValueError("request symbols or reply fields do not fit the protocol")

    rng = random.Random(args.seed)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((args.host_ip, args.port))
    sock.settimeout(args.timeout)

    channel_tokens = byte_errors = failed_frames = retries = 0
    started = time.time()
    for frame in range(args.frames):
        payload, expected = build_case(rng, args.T, args.KB, args.C)
        data = None
        for attempt in range(4):
            sock.sendto(payload, (args.fpga_ip, args.port))
            try:
                candidate, _ = sock.recvfrom(4096)
            except socket.timeout:
                retries += 1
                continue
            data = candidate
            break

        if data is None or len(data) != 2 * args.T:
            failed_frames += 1
            print(f"[frame {frame}] FAILED reply={0 if data is None else len(data)}")
            continue

        errors = sum(actual != wanted for actual, wanted in zip(data, expected))
        channel_tokens += args.T * args.C
        byte_errors += errors
        if errors:
            failed_frames += 1
        if errors or (args.progress_every and
                      (frame % args.progress_every == 0 or frame == args.frames - 1)):
            print(f"[frame {frame}] {args.T} tokens x {args.C}ch: "
                  f"{'OK' if errors == 0 else f'{errors} byte errors'}")

    sock.close()
    elapsed = time.time() - started
    print("=" * 56)
    print(f"KB={args.KB} C={args.C} frames={args.frames} "
          f"failed={failed_frames} retries={retries} "
          f"channel-token checks={channel_tokens} byte_errors={byte_errors}")
    if elapsed:
        print(f"elapsed={elapsed:.2f}s throughput={channel_tokens / elapsed:,.0f} channel-token/s")
    print("RESULT: ALL PASS" if failed_frames == 0 and byte_errors == 0
          else "RESULT: FAILURES")


if __name__ == "__main__":
    main()
