"""Interactive physical-reset recovery test for the parameterized QKV UDP design."""

from __future__ import annotations

import argparse
import random
import socket
import time

from rosa_qkv_hw_test import build_case, count_errors


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), default=1)
    parser.add_argument("--C", type=int, default=4)
    parser.add_argument("--T", type=int, default=256)
    parser.add_argument("--host-ip", default="192.168.0.3")
    parser.add_argument("--fpga-ip", default="192.168.0.2")
    parser.add_argument("--port", type=lambda value: int(value, 0), default=0x8000)
    parser.add_argument("--timeout", type=float, default=0.20)
    parser.add_argument("--duration", type=float, default=60.0)
    parser.add_argument("--required-recovery-passes", type=int, default=20)
    parser.add_argument("--seed", type=int, default=20260802)
    args = parser.parse_args()

    if args.C * args.KB > 8 or args.C * (args.KB + 1) > 8:
        raise ValueError("request or reply symbols do not fit one byte")

    rng = random.Random(args.seed)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((args.host_ip, args.port))
    sock.settimeout(args.timeout)

    print("PHYSICAL RESET TEST ARMED", flush=True)
    print("Press and release the FPGA KEY reset once while frames are running.", flush=True)
    print("A PASS requires an observed interruption followed by consecutive correct frames.", flush=True)

    deadline = time.monotonic() + args.duration
    frame = 0
    failures = 0
    token_errors = 0
    interruption_seen = False
    recovery_streak = 0
    first_recovery_frame = None

    while time.monotonic() < deadline:
        payload, gold = build_case(rng, args.T, args.KB, args.C)
        sock.sendto(payload, (args.fpga_ip, args.port))
        try:
            data, _ = sock.recvfrom(4096)
        except socket.timeout:
            failures += 1
            interruption_seen = True
            recovery_streak = 0
            print(f"[frame {frame}] timeout/interruption observed", flush=True)
            frame += 1
            continue

        if len(data) != args.T:
            failures += 1
            interruption_seen = True
            recovery_streak = 0
            print(f"[frame {frame}] wrong reply length={len(data)}", flush=True)
            frame += 1
            continue

        errors = count_errors(data, gold, args.T, args.KB, args.C)
        token_errors += errors
        if errors:
            failures += 1
            interruption_seen = True
            recovery_streak = 0
            print(f"[frame {frame}] content errors={errors}", flush=True)
        elif interruption_seen:
            if first_recovery_frame is None:
                first_recovery_frame = frame
                print(f"[frame {frame}] first correct frame after interruption", flush=True)
            recovery_streak += 1
            if recovery_streak == 1 or recovery_streak % 5 == 0:
                print(f"[frame {frame}] recovery streak={recovery_streak}", flush=True)
            if recovery_streak >= args.required_recovery_passes:
                print("=" * 64)
                print(f"frames={frame + 1} interruptions={failures} token_errors={token_errors}")
                print(f"first_recovery_frame={first_recovery_frame} recovery_streak={recovery_streak}")
                print("RESULT: ALL PASS - PHYSICAL RESET RECOVERY OBSERVED")
                return 0
        elif frame % 25 == 0:
            print(f"[frame {frame}] running; waiting for physical reset", flush=True)
        frame += 1

    print("=" * 64)
    print(f"frames={frame} interruptions={failures} token_errors={token_errors}")
    print(f"first_recovery_frame={first_recovery_frame} recovery_streak={recovery_streak}")
    if not interruption_seen:
        print("RESULT: INCOMPLETE - NO PHYSICAL RESET INTERRUPTION OBSERVED")
    else:
        print("RESULT: FAIL - RECOVERY STREAK NOT REACHED")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
