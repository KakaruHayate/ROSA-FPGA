# RWKV8-ROSA-FPGA

FPGA implementations of Rapid Online Suffix Automata used by
[RWKV-v8](https://github.com/BlinkDL/RWKV-LM/tree/main/RWKV-v8), including the
original 1-bit ROSA path and the three-stream **rosaQKV** algorithm.

The QKV core is parameterized by symbol width and implements verified dense
transition tables for **1-bit, 2-bit, and 4-bit symbols**. An 8-bit dense
instance is documented but does not fit the target Cyclone IV EP4CE10; see
[Why 8-bit does not fit](#why-8-bit-does-not-fit-ep4ce10).

## Supported implementations

| Path | Symbol width | FPGA implementation | Verification status |
|---|---:|---|---|
| Original ROSA | 1 bit | `rtl/rosa_core.v`, `rtl/rosa_array.v` | core simulation and AC620 UDP hardware |
| RWKV-v8 rosaQKV | 1 bit | `rtl/qkv/rosa_qkv_core_k.v` with `KB=1` | oracle and RTL regression |
| RWKV-v8 rosaQKV | 2 bit | same core with `KB=2` | RTL, UDP simulation, Quartus, AC620 soak test |
| RWKV-v8 rosaQKV | 4 bit | same core with `KB=4` | 260222 oracle, RTL, UDP simulation, Quartus, AC620 soak test |
| RWKV-v8 rosaQKV | 8 bit | dense transition analysis only | does not fit EP4CE10 |

The QKV implementation follows the query-before-insert ordering and persistent
query cursor used by RWKV-v8 rosaQKV. The 4-bit implementation was checked
against the direct longest/recent-match semantics in
[`260222_rosa4bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260222_rosa4bitLM_L12.py).

## Repository layout

```text
rtl/
  rosa_core.v, rosa_array.v       original 1-bit ROSA
  qkv/                            parameterized 1/2/4-bit rosaQKV
  ethernet/                       MII UDP integration, CRC and status
sim/qkv/                          core, multi-frame and fault testbenches
scripts/qkv/                      gold model, semantic checks and benchmarks
hardware/ac620/                   Quartus project for EP4CE10F17C8
results/qkv/                      resource and benchmark reports
DEVELOPER.md                      build, porting and verification guide
```

## rosaQKV algorithm

For each token, one channel consumes `q`, `k`, and `v` symbols:

1. resume the persistent query cursor and walk Q through the K automaton;
2. select the longest valid previous match and return its successor V symbol;
3. insert the current K symbol into the suffix automaton;
4. update end positions along suffix links.

A no-match result is carried separately from `y_sym`; it is not conflated with
symbol zero.

## UDP protocol

Default endpoint: FPGA `192.168.0.2`, UDP port `0x8000`. Host address defaults
to `192.168.0.3` in the Python client and can be overridden in the script.
The reply destination MAC is learned from the accepted request frame.

For sequence length `T`:

```text
Request payload: 3*T bytes
  byte[3*i+0] = packed Q symbols, channel 0 in the least-significant bits
  byte[3*i+1] = packed K symbols
  byte[3*i+2] = packed V symbols

Reply payload: T bytes
  channel c occupies KB+1 bits at c*(KB+1)
  bits [KB-1:0] = y_sym
  bit  [KB]     = nomatch
```

The byte protocol requires both `C*KB <= 8` and `C*(KB+1) <= 8`. Tested
board configurations are KB2/C2 and KB4/C1.

The receiver verifies Ethernet CRC32 and the exact IP/UDP length, drops invalid
frames, and re-arms without emitting a reply. MII RX and TX use separate clock
domains with explicit completion handshakes.

## Quick start

### Original 1-bit core

```bash
cd rtl
iverilog -g2012 -o tb_rosa_core.vvp tb_rosa_core.v rosa_core.v
vvp tb_rosa_core.vvp
```

### Parameterized QKV core

Generate vectors and run a configuration from the repository root:

```bash
python scripts/qkv/run_core_regression.py --KB 2 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 4 --samples 20 --tokens 256
```

Check the software oracle against direct RWKV-v8 longest/recent-match semantics:

```bash
python scripts/qkv/verify_260222_semantics.py \
  --binary-max-tokens 4 --tokens 256 --samples 100
```

### Quartus / AC620

Open `hardware/ac620/rosa_qkv_eth.qpf`. The checked-in default is KB2/C2.
Change `KB` and `C` in `rosa_qkv_eth.qsf` for another supported configuration,
then run a full compile. See [DEVELOPER.md](DEVELOPER.md) for programming and
hardware regression commands.

## Fitted resource results

Target: EP4CE10F17C8, T=256, Quartus II 13.0. Results include QKV, MII UDP,
CRC, buffers, CDC and status logic.

| Configuration | Logic elements | Registers | Memory bits | Slow 85 C setup slack RX/TX | TNS |
|---|---:|---:|---:|---:|---:|
| KB2/C2 | 4,493 | 3,109 | 69,120 | 10.009 / 13.436 ns | 0 |
| KB4/C1 | 6,017 | 2,896 | 91,904 | 9.911 / 13.757 ns | 0 |

Detailed core-array exploration is in
[`results/qkv/resources_ep4ce10.md`](results/qkv/resources_ep4ce10.md).

## Hardware correctness

Both fitted configurations passed strict-length, per-token UDP regression:

| Configuration | Frames | Channel-token checks | Failed | Retries | Errors |
|---|---:|---:|---:|---:|---:|
| KB2/C2 | 6,020 | 3,082,240 | 0 | 0 | 0 |
| KB4/C1 | 6,020 | 1,541,120 | 0 | 0 | 0 |

Simulation additionally covers multiple RX/TX clock phases, bad CRC, short
frames, duplicate frames, and reset during processing followed by first-frame
recovery.

## CPU baseline benchmark

T=256, pure Python single-thread SAM baseline; FPGA numbers include the full
host/UDP/FPGA round trip and per-token correctness checks.

| Configuration | Implementation | Samples | Mean | Median | P95 | Throughput |
|---|---|---:|---:|---:|---:|---:|
| KB2/C2 | Python SAM | 1000 | 1.798 ms | 1.428 ms | 3.558 ms | 284,714 channel-token/s |
| KB2/C2 | FPGA UDP | 1000 | 1.726 ms | 0.922 ms | 4.140 ms | 296,608 channel-token/s |
| KB4/C1 | Python SAM | 1000 | 0.714 ms | 0.619 ms | 1.410 ms | 358,422 channel-token/s |
| KB4/C1 | FPGA UDP | 1000 | 2.271 ms | 0.881 ms | 9.280 ms | 112,734 channel-token/s |

KB2/C2 reaches 1.042x the Python SAM throughput and 1.549x the median-latency
ratio. KB4/C1 is only 0.315x the optimized Python SAM throughput because a
single-channel job does not amortize UDP and host scheduling overhead. Against
the direct 260222 brute-force correctness oracle, KB4/C1 is 592.65x faster;
that figure is not a comparison with an optimized CPU implementation.

Full methodology and raw summary are in
[`results/qkv/benchmark_2026-08-01.md`](results/qkv/benchmark_2026-08-01.md).

## Why 8-bit does not fit EP4CE10

The verified core uses a dense transition row at every possible SAM node:

```text
transition_bits = MAX_N * 2^KB * AW
```

At T=256, `MAX_N=512` and node address width `AW=9`:

```text
KB=8: 512 * 256 * 9 = 1,179,648 bits per channel
```

EP4CE10 has only 423,936 embedded memory bits in total. One 8-bit transition
table alone needs about **2.78 times the entire device memory**, before suffix
links, max lengths, end positions, V history, Ethernet buffers, and control
logic are included.

Therefore the dense 8-bit architecture cannot be implemented on EP4CE10.
Possible future approaches are sparse edge lists, hashed transitions, external
memory, or a larger FPGA. None is claimed as equivalent to the verified dense
1/2/4-bit implementation.

## License

MIT
