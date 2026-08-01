"""Compare the K-ary SAM oracle with RWKV-v8 260222 brute-force semantics."""

from __future__ import annotations

import argparse
import itertools
import random

from gen_gold_qkv_k import samx_qkv_k


def rosa_slow_ref(q: list[int], k: list[int], v: list[int]) -> tuple[list[int], list[int]]:
    n = len(q)
    idx = [0] * n
    length = [0] * n
    for i in range(n):
        found = False
        for width in range(i + 1, 0, -1):
            suffix = q[i + 1 - width:i + 1]
            for start in range(i - width, -1, -1):
                if k[start:start + width] == suffix:
                    idx[i] = v[start + width]
                    length[i] = width
                    found = True
                    break
            if found:
                break
    return idx, length


def check_case(q: list[int], k: list[int], v: list[int], label: str) -> None:
    slow_y, slow_len = rosa_slow_ref(q, k, v)
    sam_y = samx_qkv_k(q, k, v)
    normalized_sam = [0 if value < 0 else value for value in sam_y]
    sam_match = [value >= 0 for value in sam_y]
    slow_match = [value > 0 for value in slow_len]
    if normalized_sam != slow_y or sam_match != slow_match:
        for token, (got, expected, got_match, expected_match) in enumerate(
                zip(normalized_sam, slow_y, sam_match, slow_match)):
            if got != expected or got_match != expected_match:
                raise AssertionError(
                    f"{label}: token={token} q={q} k={k} v={v} "
                    f"sam=(match={got_match},y={got}) "
                    f"slow=(match={expected_match},y={expected},len={slow_len[token]})"
                )


def exhaustive_binary(max_tokens: int) -> int:
    cases = 0
    for tokens in range(1, max_tokens + 1):
        streams = list(itertools.product(range(2), repeat=tokens))
        for q in streams:
            for k in streams:
                for v in streams:
                    check_case(list(q), list(k), list(v), f"binary-n{tokens}")
                    cases += 1
    return cases


def random_cases(kb: int, tokens: int, samples: int, seed: int) -> int:
    rng = random.Random(seed)
    alphabet = 1 << kb
    for sample in range(samples):
        q = [rng.randrange(alphabet) for _ in range(tokens)]
        k = [rng.randrange(alphabet) for _ in range(tokens)]
        v = [rng.randrange(alphabet) for _ in range(tokens)]
        check_case(q, k, v, f"KB={kb}-sample={sample}")
    return samples


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary-max-tokens", type=int, default=4)
    parser.add_argument("--tokens", type=int, default=256)
    parser.add_argument("--samples", type=int, default=1000)
    parser.add_argument("--seed", type=int, default=260222)
    args = parser.parse_args()

    exhaustive = exhaustive_binary(args.binary_max_tokens)
    print(f"binary exhaustive cases={exhaustive}: PASS")
    for kb in (1, 2, 4):
        count = random_cases(kb, args.tokens, args.samples, args.seed + kb)
        print(f"KB={kb} random cases={count} tokens={args.tokens}: PASS")
    print("RESULT: ALL PASS")


if __name__ == "__main__":
    main()
