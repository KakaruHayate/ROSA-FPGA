"""Generate vectors and run one parameterized QKV RTL regression."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT_DIR = Path(__file__).resolve().parent


def run(command: list[str], cwd: Path) -> str:
    result = subprocess.run(command, cwd=cwd, check=True, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout, end="")
    return result.stdout


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--KB", type=int, choices=(1, 2, 4), required=True)
    parser.add_argument("--tokens", type=int, default=256)
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--pattern",
                        choices=("random", "identical", "constant", "periodic"),
                        default="random")
    parser.add_argument("--iverilog", default="iverilog")
    parser.add_argument("--vvp", default="vvp")
    args = parser.parse_args()

    if not shutil.which(args.iverilog) and not Path(args.iverilog).exists():
        raise FileNotFoundError(f"iverilog not found: {args.iverilog}")
    if not shutil.which(args.vvp) and not Path(args.vvp).exists():
        raise FileNotFoundError(f"vvp not found: {args.vvp}")

    with tempfile.TemporaryDirectory(prefix="rosa-qkv-") as temp_name:
        temp = Path(temp_name)
        vectors = temp / "vectors_qkv_k.hex"
        run([
            sys.executable, str(SCRIPT_DIR / "gen_gold_qkv_k.py"),
            "--KB", str(args.KB), "--T", str(args.tokens),
            "--samples", str(args.samples), "--seed", str(args.seed),
            "--pattern", args.pattern, "--out", str(vectors),
        ], ROOT)
        image = temp / "tb_rosa_qkv_k.vvp"
        run([
            args.iverilog, "-g2012", "-s", "tb_rosa_qkv_k",
            f"-Ptb_rosa_qkv_k.KB={args.KB}",
            f"-Ptb_rosa_qkv_k.T={args.tokens}",
            f"-Ptb_rosa_qkv_k.NSEQ={args.samples}",
            "-o", str(image),
            str(ROOT / "sim/qkv/tb_rosa_qkv_k.v"),
            str(ROOT / "rtl/qkv/rosa_qkv_core_k.v"),
        ], temp)
        output = run([args.vvp, str(image)], temp)
        if "RESULT: ALL PASS" not in output:
            raise RuntimeError("RTL regression did not report ALL PASS")


if __name__ == "__main__":
    main()
