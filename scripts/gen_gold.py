"""
Gold reference for ROSA SAM — pure Python implementation.

This is the reference implementation of the Online Suffix Automaton (SAM)
with binary alphabet {0,1}. All other implementations (FPGA, Torch, etc.)
are verified against this function.

Usage:
    from gen_gold import rosa
    result = rosa([0, 1, 1, 0, 1, 0, 0, 1])  # returns [-1, -1, 1, 1, 1, 1, 0, 0]
"""


def rosa(x):
    """
    Online Suffix Automaton on a binary sequence.

    Args:
        x: list of int (0 or 1), length T

    Returns:
        y: list of int (each -1, 0, or 1), length T
           y[i] = x[e[v]+1] where v is the longest suffix of x[:i+1]
           that appeared before position i, or -1 if no such suffix exists.
    """
    n = len(x)
    y = [-1] * n
    s = 2 * n + 1
    b = [None] * s
    c = [-1] * s
    d = [0] * s
    e = [-1] * s
    b[0] = {}
    g = 0
    z = 1
    for i, t in enumerate(x):
        r = z
        z += 1
        b[r] = {}
        d[r] = d[g] + 1
        p = g
        while p != -1 and t not in b[p]:
            b[p][t] = r
            p = c[p]
        if p == -1:
            c[r] = 0
        else:
            q = b[p][t]
            if d[p] + 1 == d[q]:
                c[r] = q
            else:
                u = z
                z += 1
                b[u] = b[q].copy()
                d[u] = d[p] + 1
                c[u] = c[q]
                e[u] = e[q]
                while p != -1 and b[p][t] == q:
                    b[p][t] = u
                    p = c[p]
                c[q] = c[r] = u
        v = g = r
        a = -1
        while v != -1:
            if d[v] > 0 and e[v] >= 0:
                a = x[e[v] + 1]
                break
            v = c[v]
        y[i] = a
        v = g
        while v != -1 and e[v] < i:
            e[v] = i
            v = c[v]
    return y