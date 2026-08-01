"""K-ary QKV ROSA gold reference and vector generator.

The algorithm is identical for KB=1/2/4; only the symbol alphabet changes.
Vectors use four bytes per token: q, k, v, expected. expected[7] is the
no-match flag and expected[KB-1:0] is y.
"""

from __future__ import annotations

import argparse
import random
from pathlib import Path


def samx_qkv_k(qqq: list[int], kkk: list[int], vvv: list[int]) -> list[int]:
    """Return raw QKV ROSA output, using -1 for no match."""
    n = len(qqq)
    if n != len(kkk) or n != len(vvv):
        raise ValueError("q, k and v lengths must match")

    y = [-1] * n
    size = 2 * n + 1
    trans: list[dict[int, int] | None] = [None] * size
    link = [-1] * size
    maxlen = [0] * size
    endpos = [-1] * size
    trans[0] = {}
    last = 0
    next_node = 1
    query_node = query_len = 0

    for index, (q_sym, k_sym) in enumerate(zip(qqq, kkk)):
        node, length = query_node, query_len
        while node != -1 and q_sym not in trans[node]:
            length = min(length, maxlen[node])
            node = link[node]
        node, length = ((trans[node][q_sym], length + 1)
                        if node != -1 else (0, 0))
        match = node
        while link[match] != -1 and maxlen[link[match]] >= length:
            match = link[match]
        while match != -1 and (maxlen[match] <= 0 or endpos[match] < 0):
            match = link[match]
        y[index] = vvv[endpos[match] + 1] if match != -1 else -1
        query_node, query_len = node, length

        new_node = next_node
        next_node += 1
        trans[new_node] = {}
        maxlen[new_node] = maxlen[last] + 1
        node = last
        while node != -1 and k_sym not in trans[node]:
            trans[node][k_sym] = new_node
            node = link[node]
        if node == -1:
            link[new_node] = 0
        else:
            child = trans[node][k_sym]
            if maxlen[node] + 1 == maxlen[child]:
                link[new_node] = child
            else:
                clone = next_node
                next_node += 1
                trans[clone] = trans[child].copy()
                maxlen[clone] = maxlen[node] + 1
                link[clone] = link[child]
                endpos[clone] = endpos[child]
                link[child] = link[new_node] = clone
                while node != -1 and trans[node].get(k_sym) == child:
                    trans[node][k_sym] = clone
                    node = link[node]

        match = last = new_node
        while match != -1 and endpos[match] < index:
            endpos[match] = index
            match = link[match]

    return y


def make_stream(rng: random.Random, tokens: int, alphabet: int,
                pattern: str, sequence: int) -> tuple[list[int], list[int], list[int]]:
    if pattern == "random":
        q = [rng.randrange(alphabet) for _ in range(tokens)]
        k = [rng.randrange(alphabet) for _ in range(tokens)]
        v = [rng.randrange(alphabet) for _ in range(tokens)]
    elif pattern == "identical":
        q = [rng.randrange(alphabet) for _ in range(tokens)]
        k = list(q)
        v = list(q)
    elif pattern == "constant":
        q = [sequence % alphabet] * tokens
        k = [(sequence + 1) % alphabet] * tokens
        v = [(sequence + 2) % alphabet] * tokens
    elif pattern == "periodic":
        q = [(i + sequence) % alphabet for i in range(tokens)]
        k = [(3 * i + sequence) % alphabet for i in range(tokens)]
        v = [(5 * i + sequence) % alphabet for i in range(tokens)]
    else:
        raise ValueError(f"unknown pattern: {pattern}")
    return q, k, v


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), default=1)
    parser.add_argument("--T", type=int, default=256)
    parser.add_argument("--samples", type=int, default=100)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--pattern", choices=("random", "identical", "constant", "periodic"),
                        default="random")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    alphabet = 1 << args.KB
    rng = random.Random(args.seed)
    lines: list[str] = []
    no_match = 0

    for sequence in range(args.samples):
        q, k, v = make_stream(rng, args.T, alphabet, args.pattern, sequence)
        gold = samx_qkv_k(q, k, v)
        for token in range(args.T):
            expected = gold[token]
            if expected < 0:
                no_match += 1
            lines.extend((f"{q[token]:02x}", f"{k[token]:02x}", f"{v[token]:02x}",
                          f"{0x80 if expected < 0 else expected:02x}"))

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(lines) + "\n", encoding="ascii")
    total = args.samples * args.T
    print(f"KB={args.KB} T={args.T} samples={args.samples} pattern={args.pattern}")
    print(f"tokens={total} nomatch={no_match} vectors={args.out}")


if __name__ == "__main__":
    main()
