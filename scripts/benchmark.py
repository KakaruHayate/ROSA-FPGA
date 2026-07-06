"""
ROSA FPGA Benchmark — same-algorithm comparison
================================================
All implementations compute the standard SAM (Suffix Automaton) on
W binary channels × T tokens.

  Python (list)  : W sequential rosa() calls (gold reference)
  Torch CPU      : per-channel rosa() wrapped in torch tensor
  Torch CUDA     : same, on GPU
  FPGA (UDP)     : W/4 frames, 4 channels each, via Ethernet

Usage:
  python benchmark.py [--T 256] [--W 256] [--reps 3] [--no-fpga]

Requires:
  - Python 3.8+, torch, numpy
  - gen_gold.py in the same directory
  - FPGA board with rosa_eth bitstream (optional, --no-fpga to skip)
"""
import socket
import time
import sys
import os
import argparse
import statistics
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gen_gold import rosa as rosa_py

# ── FPGA interface ────────────────────────────────────────────────────
FPGA_IP = "192.168.0.2"
PC_IP = "192.168.0.3"
PORT = 0x8000
DECODE = {0: -1, 1: 0, 2: 1}


class RosaFPGA:
    """UDP client for the FPGA ROSA accelerator.

    Protocol:
      request:  T bytes, byte k low C bits = x_bits of C channels at token k
      reply:    T bytes, byte k = {y3,y2,y1,y0} 2 bits each (00=-1,01=0,10=+1)
    """
    def __init__(self, timeout=2.0):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind((PC_IP, PORT))
        self.sock.settimeout(timeout)

    def query(self, x_bits):
        """Send T bytes, return T-byte reply."""
        for _ in range(4):
            self.sock.sendto(bytes(x_bits), (FPGA_IP, PORT))
            try:
                data, _ = self.sock.recvfrom(len(x_bits) + 32)
                return data
            except socket.timeout:
                continue
        raise TimeoutError("FPGA not responding")

    def close(self):
        self.sock.close()


# ── Benchmark harness ─────────────────────────────────────────────────

def median_time(fn, reps=3, warmup=1, sync_func=None):
    """Run fn() reps times, return median/min/max time in seconds."""
    for _ in range(warmup):
        fn()
    if sync_func:
        sync_func()
    times = []
    for _ in range(reps):
        t0 = time.perf_counter()
        fn()
        if sync_func:
            sync_func()
        times.append(time.perf_counter() - t0)
    return statistics.median(times), min(times), max(times)


def main():
    ap = argparse.ArgumentParser(
        description="ROSA FPGA Benchmark — same-algorithm comparison")
    ap.add_argument("--T", type=int, default=256, help="sequence length")
    ap.add_argument("--W", type=int, default=256, help="binary channels")
    ap.add_argument("--reps", type=int, default=3, help="repetitions per impl")
    ap.add_argument("--no-fpga", action="store_true", help="skip FPGA test")
    args = ap.parse_args()

    T, W = args.T, args.W
    JOB = W * T  # total SAM operations
    print(f"Job: {W} binary channels x {T} tokens = {JOB:,} SAM ops")
    print(f"Reps: {args.reps} (median time)")

    has_cuda = False
    try:
        import torch
        has_cuda = torch.cuda.is_available()
        if has_cuda:
            print(f"CUDA: {torch.cuda.get_device_name()}")
    except ImportError:
        print("Torch not available — skipping Torch implementations")

    # ── Generate test data ──
    rng = np.random.RandomState(42)
    x_np = rng.randint(0, 2, size=(W, T)).astype(np.int32)

    # Python gold reference
    gold = [rosa_py(x_np[c].tolist()) for c in range(W)]
    rows = []

    # ── 1) Python (list-based) ──
    def job_py():
        for c in range(W):
            rosa_py(x_np[c].tolist())
    med, lo, hi = median_time(job_py, reps=args.reps)
    rows.append(("Python (list)", med, lo, hi, "gold reference"))

    # ── 2) Torch CPU ──
    if 'torch' in dir():
        x_cpu = torch.from_numpy(x_np).to(torch.long)  # (W, T)

        def job_tcpu():
            idx = torch.empty((W, T), dtype=torch.long)
            for c in range(W):
                idx[c] = torch.tensor(rosa_py(x_cpu[c].tolist()), dtype=torch.long)
        med, lo, hi = median_time(job_tcpu, reps=args.reps)
        rows.append(("Torch CPU", med, lo, hi, ""))

        # ── 3) Torch CUDA ──
        if has_cuda:
            x_gpu = x_cpu.cuda()

            def job_tcuda():
                idx = torch.empty((W, T), dtype=torch.long, device="cuda")
                for c in range(W):
                    idx[c] = torch.tensor(
                        rosa_py(x_cpu[c].tolist()), dtype=torch.long, device="cuda")
            med, lo, hi = median_time(job_tcuda, reps=args.reps, sync_func=torch.cuda.synchronize)
            rows.append(("Torch CUDA", med, lo, hi, ""))

    # ── 4) FPGA ──
    fpga_acc = None
    if not args.no_fpga:
        try:
            fpga = RosaFPGA(timeout=2.0)
            # Pack W channels into W/4 frames of T bytes each
            frames = []
            for f in range(W // 4):
                frame = bytes(
                    sum((x_np[f * 4 + c, k] & 1) << c for c in range(4))
                    for k in range(T))
                frames.append(frame)
            replies = [None] * len(frames)

            def job_fpga():
                for i, fr in enumerate(frames):
                    replies[i] = fpga.query(fr)
            med, lo, hi = median_time(job_fpga, reps=args.reps)
            rows.append(("FPGA (UDP, 4ch/fr)", med, lo, hi,
                         f"{len(frames)} r-trips"))

            # Accuracy check
            errs = 0
            for f in range(W // 4):
                for k in range(T):
                    b = replies[f][k]
                    for c in range(4):
                        got = DECODE[(b >> (2 * c)) & 3]
                        if got != gold[f * 4 + c][k]:
                            errs += 1
            fpga_acc = 1.0 - errs / JOB
            fpga.close()
        except Exception as e:
            print(f"FPGA: SKIP ({e})")

    # ── Report ──
    print()
    print(f"{'─' * 80}")
    print(f"{'Implementation':<24} {'job time':>10} {'tokens/s':>13} "
          f"{'vs Python':>10}  note")
    print(f"{'─' * 80}")
    base = rows[0][1]
    for name, med, lo, hi, note in rows:
        tps = JOB / med
        print(f"{name:<24} {med*1000:>8.1f}ms {tps:>13,.0f} "
              f"{base/med:>9.2f}x  {note}")
    print(f"{'─' * 80}")

    print("\nAccuracy:")
    print(f"  Python          : gold reference")
    if fpga_acc is not None:
        print(f"  FPGA            : {fpga_acc:.4%} vs gold")

    # Summary
    fastest = max(rows, key=lambda r: JOB / r[1])
    print(f"\nFastest: {fastest[0]} @ {JOB / fastest[1]:,.0f} tokens/s")


if __name__ == "__main__":
    main()