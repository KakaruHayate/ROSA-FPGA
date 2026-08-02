# Single-stream K-ary ROSA 2/4/8-bit verification

Date: 2026-08-02

Target semantics: RWKV-v8 `251018_rosa_4bit_run.py` single-stream ROSA

Implementation: `rtl/rosa_k/rosa_core_k.v`

## Scope

- KB=2: dense 4-symbol RTL core and parameterized array.
- KB=4: dense 16-symbol RTL core and parameterized array.
- KB=8: dense 256-symbol functional RTL reference.
- KB=8 is not an EP4CE10 synthesis or hardware claim. At T=256 its transition table alone is 1,179,648 bits, versus 423,936 embedded memory bits on EP4CE10.

## Verification results

### Independent software semantics

`verify_251018_semantics.py` compares the SAM oracle with a direct longest-suffix / most-recent-successor implementation.

- Binary exhaustive lengths 1..12: 8,190 cases, PASS.
- KB=1/2/4/8, 100 random sequences × T64: PASS.
- KB=1/2/4/8, 20 random sequences × T128: PASS.
- KB=8, 2 random sequences × T256: PASS.

A 20 × T256 direct-oracle run was intentionally not used as a pass criterion because the cubic direct reference was terminated during KB8 after KB1/2/4 completed. The successful bounded direct checks above and the full-length RTL/SAM checks below are the retained evidence.

### RTL versus SAM gold

Icarus Verilog 12.0, seed 42, reset between sequences:

| Width | Sequences × tokens | Token checks | Errors | Result |
|---:|---:|---:|---:|---|
| KB=2 | 20 × 256 | 5,120 | 0 | PASS |
| KB=4 | 20 × 256 | 5,120 | 0 | PASS |
| KB=8 | 20 × 256 | 5,120 | 0 | PASS |

The KB8 vector format is `[x_sym][y_sym][nomatch]`, so valid output values `0x80` and `0xff` cannot collide with the no-match flag. Boundary coverage over 100 × T256 random streams observed 42 matched `0x80` values, 31 matched `0xff` values, and 16,196 no-match values.

### Elaboration and static checks

- `rosa_core_k` elaborated at KB=8, T=256: PASS.
- `rosa_array_k` elaborated for KB2/C2, KB4/C1, and KB8/C1: PASS.
- Icarus `-Wall` for KB=2/4/8: no functional warnings; only inherited-timescale warnings from the testbench.
- Python scripts compile with `py_compile`: PASS.
- Git `diff --check`: PASS.

## Files

- `rtl/rosa_k/rosa_core_k.v`
- `rtl/rosa_k/rosa_array_k.v`
- `scripts/rosa_k/gen_gold_k.py`
- `scripts/rosa_k/run_core_regression.py`
- `scripts/rosa_k/verify_251018_semantics.py`
- `scripts/rosa_k/benchmark_rosa_k.py`
- `sim/rosa_k/tb_rosa_k.v`

## Board-level follow-up

Dedicated single-stream AC620 UDP projects were subsequently added and tested. KB2/C4 and KB4/C1 passed normal and malformed-frame/recovery simulation, full Quartus implementation, TimeQuest constraint closure, and strict hardware content regressions. See [`../board_validation_2026-08-02.md`](../board_validation_2026-08-02.md).

KB=8 still cannot fit EP4CE10 in dense form; deployable KB8 requires sparse/hash/external-memory storage or a larger FPGA. QKV results remain a separate algorithmic path and must not be presented as validation of the single-stream core.

## 中文摘要

单流 KB2、KB4、KB8 的 RTL 均通过 20×T256、每种 5,120 token 的 SAM 金标回归，错误数为 0；独立直接语义检查覆盖二值穷举和多位宽随机序列。KB8 使用独立的输入、输出和 `nomatch` 字节，避免合法 `0x80`、`0xff` 与未匹配状态冲突。后续单流 KB2/C4 和 KB4/C1 已完成 AC620 UDP、异常恢复、Quartus 和实机逐内容验证。KB8 稠密转移表仍超过 EP4CE10 总嵌入式存储，不能上板。
