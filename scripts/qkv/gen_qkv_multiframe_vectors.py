"""Generate parameterized K-ary QKV Ethernet vectors."""

from __future__ import annotations

import argparse
import random
from pathlib import Path

from gen_gold_qkv_k import samx_qkv_k


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--C", type=int, required=True)
    parser.add_argument("--frames", type=int, default=16)
    parser.add_argument("--tokens", type=int, default=256)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()

    if args.C * args.KB > 8 or args.C * (args.KB + 1) > 8:
        raise ValueError("request or reply symbols do not fit one byte")
    if args.tokens % 4:
        raise ValueError("tokens must be a multiple of four")

    alphabet = 1 << args.KB
    rng = random.Random(args.seed)
    request: list[int] = []
    expected: list[int] = []

    for _ in range(args.frames):
        q = [[rng.randrange(alphabet) for _ in range(args.tokens)] for _ in range(args.C)]
        k = [[rng.randrange(alphabet) for _ in range(args.tokens)] for _ in range(args.C)]
        v = [[rng.randrange(alphabet) for _ in range(args.tokens)] for _ in range(args.C)]
        gold = [samx_qkv_k(q[ch], k[ch], v[ch]) for ch in range(args.C)]
        for token in range(args.tokens):
            q_byte = sum(q[ch][token] << (ch * args.KB) for ch in range(args.C))
            k_byte = sum(k[ch][token] << (ch * args.KB) for ch in range(args.C))
            v_byte = sum(v[ch][token] << (ch * args.KB) for ch in range(args.C))
            request.extend((q_byte, k_byte, v_byte))
            reply = 0
            for ch in range(args.C):
                value = gold[ch][token]
                shift = ch * (args.KB + 1)
                if value < 0:
                    reply |= 1 << (shift + args.KB)
                else:
                    reply |= value << shift
            expected.append(reply)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    (args.out_dir / "qkv_request_frames.hex").write_text(
        "".join(f"{value:02x}\n" for value in request), encoding="ascii")
    (args.out_dir / "qkv_expected_frames.hex").write_text(
        "".join(f"{value:02x}\n" for value in expected), encoding="ascii")
    print(f"KB={args.KB} C={args.C} frames={args.frames} tokens={args.tokens} "
          f"request={len(request)} expected={len(expected)}")


if __name__ == "__main__":
    main()
