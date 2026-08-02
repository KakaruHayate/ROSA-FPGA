"""Compare the single-stream SAM oracle with direct 251018 semantics."""

from __future__ import annotations

import argparse
import itertools
import random
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from gen_gold_k import rosa


def rosa_direct(sequence: list[int]) -> list[int]:
    """Direct longest-suffix / most-recent-successor reference."""
    output = [-1] * len(sequence)
    for index in range(len(sequence)):
        for width in range(index + 1, 0, -1):
            suffix = sequence[index + 1 - width:index + 1]
            found = False
            for end in range(index - 1, width - 2, -1):
                start = end + 1 - width
                if sequence[start:end + 1] == suffix:
                    output[index] = sequence[end + 1]
                    found = True
                    break
            if found:
                break
    return output


def check(sequence: list[int], label: str) -> None:
    sam = rosa(sequence)
    direct = rosa_direct(sequence)
    if sam != direct:
        for index, (got, expected) in enumerate(zip(sam, direct)):
            if got != expected:
                raise AssertionError(
                    f"{label}: token={index} sequence={sequence} "
                    f"sam={got} direct={expected}"
                )


def exhaustive_binary(max_tokens: int) -> int:
    cases = 0
    for tokens in range(1, max_tokens + 1):
        for sequence in itertools.product(range(2), repeat=tokens):
            check(list(sequence), f"binary-n{tokens}")
            cases += 1
    return cases


def random_cases(kb: int, tokens: int, samples: int, seed: int) -> int:
    rng = random.Random(seed)
    alphabet = 1 << kb
    for sample in range(samples):
        sequence = [rng.randrange(alphabet) for _ in range(tokens)]
        check(sequence, f"KB={kb}-sample={sample}")
    return samples


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary-max-tokens", type=int, default=12)
    parser.add_argument("--tokens", type=int, default=256)
    parser.add_argument("--samples", type=int, default=100)
    parser.add_argument("--seed", type=int, default=251018)
    args = parser.parse_args()

    count = exhaustive_binary(args.binary_max_tokens)
    print(f"binary exhaustive cases={count}: PASS")
    for kb in (1, 2, 4, 8):
        count = random_cases(kb, args.tokens, args.samples, args.seed + kb)
        print(f"KB={kb} random cases={count} tokens={args.tokens}: PASS")
    print("RESULT: ALL PASS")


if __name__ == "__main__":
    main()
