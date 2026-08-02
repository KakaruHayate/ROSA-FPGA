"""K-ary ROSA gold reference + test-vector generator.

The rosa() algorithm is alphabet-agnostic — 251018_rosa_4bit_run.py uses the
exact same function, only packing 4 binary channels into one 16-ary symbol.
This script generates vectors for arbitrary KB (bits per symbol).

Vector format (vectors_k.hex), sequences back-to-back:
    KB <= 3: one byte  = (x_sym << 4) | (nomatch ? 0x8 : y_sym)
    KB == 4: two bytes = [x_sym][nomatch<<7 | y_sym]
    KB == 8: three bytes = [x_sym][y_sym][nomatch]
The separate KB=8 flag byte preserves all 256 possible output symbols.

Usage:
    python gen_gold_k.py --KB 1 --T 256 --samples 1000 --seed 42 --out v.hex
"""
import argparse
import random


def rosa(x):
    """Online Suffix Automaton — identical to RWKV-v8 reference, any alphabet."""
    n = len(x); y = [-1]*n; s = 2*n+1
    b = [None]*s; c = [-1]*s; d = [0]*s; e = [-1]*s
    b[0] = {}; g = 0; z = 1
    for i, t in enumerate(x):
        r = z; z += 1; b[r] = {}; d[r] = d[g]+1; p = g
        while p != -1 and t not in b[p]:
            b[p][t] = r; p = c[p]
        if p == -1:
            c[r] = 0
        else:
            q = b[p][t]
            if d[p]+1 == d[q]:
                c[r] = q
            else:
                u = z; z += 1
                b[u] = b[q].copy(); d[u] = d[p]+1; c[u] = c[q]; e[u] = e[q]
                while p != -1 and b[p][t] == q:
                    b[p][t] = u; p = c[p]
                c[q] = c[r] = u
        v = g = r; a = -1
        while v != -1:
            if d[v] > 0 and e[v] >= 0:
                a = x[e[v]+1]; break
            v = c[v]
        y[i] = a; v = g
        while v != -1 and e[v] < i:
            e[v] = i; v = c[v]
    return y


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--KB", type=int, default=1, choices=[1, 2, 3, 4, 8])
    ap.add_argument("--T", type=int, default=256)
    ap.add_argument("--samples", type=int, default=100)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--out", type=str, default="vectors_k.hex")
    args = ap.parse_args()

    K = 1 << args.KB
    random.seed(args.seed)
    wide = args.KB > 3
    bytes_per_token = 3 if args.KB == 8 else (2 if wide else 1)
    lines = []
    stats = {"nomatch": 0, "total": 0}

    for _ in range(args.samples):
        seq = [random.randrange(K) for _ in range(args.T)]
        gold = rosa(seq)
        for x, y in zip(seq, gold):
            stats["total"] += 1
            if y < 0:
                stats["nomatch"] += 1
            if args.KB == 8:
                lines.append(f"{x:02x}")
                lines.append(f"{0 if y < 0 else y:02x}")
                lines.append(f"{1 if y < 0 else 0:02x}")
            elif wide:
                lines.append(f"{x:02x}")
                lines.append(f"{0x80 if y < 0 else y:02x}")
            else:
                lines.append(f"{(x << 4) | (0x8 if y < 0 else y):02x}")

    with open(args.out, "w", encoding="ascii") as f:
        f.write("\n".join(lines) + "\n")

    print(f"KB={args.KB} (K={K})  T={args.T}  samples={args.samples}")
    print(f"  tokens: {stats['total']}, nomatch: {stats['nomatch']} "
          f"({100.0*stats['nomatch']/stats['total']:.1f}%)")
    print(f"  wrote {len(lines)} lines ({bytes_per_token} byte/token) to {args.out}")


if __name__ == "__main__":
    main()
