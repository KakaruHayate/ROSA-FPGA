"""Generate deterministic multi-frame vectors for parameterized K-ary UDP tests."""

from __future__ import annotations

import argparse
import random
from pathlib import Path

from gen_gold_k import rosa

def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(2, 4), required=True)
    parser.add_argument("--C", type=int, required=True)
    parser.add_argument("--frames", type=int, default=32)
    parser.add_argument("--tokens", type=int, default=64)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()

    if args.tokens % 2:
        raise ValueError("tokens must be even because replies pack two tokens per word")
    if args.C * args.KB > 8 or args.C * (args.KB + 1) > 16:
        raise ValueError("request symbols or reply fields do not fit the protocol")

    kb = args.KB
    channels_count = args.C
    alphabet = 1 << kb
    field_width = kb + 1
    rng = random.Random(args.seed)
    request: list[int] = []
    expected: list[int] = []

    for _ in range(args.frames):
        channels = [[rng.randrange(alphabet) for _ in range(args.tokens)]
                    for _ in range(channels_count)]
        gold = [rosa(sequence) for sequence in channels]

        for token in range(args.tokens):
            request.append(sum(channels[ch][token] << (ch * kb)
                               for ch in range(channels_count)))
            result = 0
            for ch in range(channels_count):
                value = gold[ch][token]
                field = (1 << kb) if value < 0 else value
                result |= field << (ch * field_width)
            expected.extend(((result >> 8) & 0xFF, result & 0xFF))

    args.out_dir.mkdir(parents=True, exist_ok=True)
    request_path = args.out_dir / "request_frames.hex"
    expected_path = args.out_dir / "expected_frames.hex"
    request_path.write_text("".join(f"{value:02x}\n" for value in request), encoding="ascii")
    expected_path.write_text("".join(f"{value:02x}\n" for value in expected), encoding="ascii")

    print(f"KB={kb} C={channels_count} frames={args.frames} "
          f"tokens={args.tokens} seed={args.seed}")
    print(f"request bytes={len(request)} -> {request_path}")
    print(f"expected bytes={len(expected)} -> {expected_path}")


if __name__ == "__main__":
    main()
