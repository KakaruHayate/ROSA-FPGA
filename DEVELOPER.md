# Developer Guide

This guide covers the parameterized RWKV-v8 rosaQKV core, AC620 UDP build,
verification flow, and porting requirements. The original 1-bit ROSA modules
remain available at the top level of `rtl/`.

## 1. Module hierarchy

```text
rosa_qkv_eth_top
├── iprecieve                 MII Ethernet/IP/UDP receiver
├── crc                       RX and TX Ethernet CRC32
├── rosa_qkv_array_k
│   └── rosa_qkv_core_k × C   parameterized QKV suffix automata
├── ipsend                    MII Ethernet/IP/UDP transmitter
└── rosa_status               LEDs and optional seven-segment display
```

Portable algorithm modules:

- `rtl/qkv/rosa_qkv_core_k.v`
- `rtl/qkv/rosa_qkv_array_k.v`

Board/interface-specific modules:

- `rtl/ethernet/*`
- `hardware/ac620/*`

## 2. Parameters and valid configurations

| Parameter | Meaning | Current constraint |
|---|---|---|
| `T` | tokens per sequence | 256 in the verified build |
| `KB` | bits per Q/K/V symbol | 1, 2, or 4 |
| `C` | parallel channels | limited by logic, RAM and byte packing |
| `HAS_SEG` | build optional display logic | 0 by default |

The UDP byte protocol requires:

```text
C * KB       <= 8    request packing
C * (KB + 1) <= 8    reply packing including nomatch
```

Recommended EP4CE10 board configurations:

- KB1/C4
- KB2/C2
- KB4/C1

Only KB2/C2 and KB4/C1 have complete fitted UDP and hardware soak-test results
in the current release.

## 3. QKV processing order

The core differs from the original single-stream ROSA path:

1. query the K automaton with Q using persistent `(node,length)` state;
2. climb suffix links to choose the longest usable previous match;
3. emit the successor symbol from V history, or assert `nomatch`;
4. insert K into the suffix automaton;
5. update end positions.

Query occurs before insertion. Replacing this core with the older single-stream
4-bit ROSA changes the algorithm and is not valid.

## 4. Memory model and 8-bit limit

The dense transition RAM width is `(2^KB) * AW`, with one row per possible SAM
node. For T=256, `MAX_N=512` and `AW=9`.

```text
KB1:   512 *   2 * 9 =     9,216 transition bits/channel
KB2:   512 *   4 * 9 =    18,432 transition bits/channel
KB4:   512 *  16 * 9 =    73,728 transition bits/channel
KB8:   512 * 256 * 9 = 1,179,648 transition bits/channel
```

EP4CE10 contains 423,936 embedded memory bits total. A dense KB8 transition
table cannot fit even before the other RAMs and board integration are added.
A future 8-bit implementation must change the storage architecture rather than
only changing `KB`.

## 5. Core simulation

Requirements:

- Python 3.10 or newer
- Icarus Verilog with SystemVerilog support

Run a QKV core regression from the repository root:

```bash
python scripts/qkv/run_core_regression.py --KB 1 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 2 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 4 --samples 20 --tokens 256
```

The script creates a temporary vector file, compiles `tb_rosa_qkv_k.v`, runs
`vvp`, and requires `RESULT: ALL PASS`.

Direct semantic verification:

```bash
python scripts/qkv/verify_260222_semantics.py \
  --binary-max-tokens 4 --tokens 256 --samples 100
```

This compares the suffix-automaton oracle with a direct longest/recent-match
reference. The direct implementation is intentionally slow and is used for
correctness, not performance.

## 6. UDP simulation

Generate packed frame vectors:

```bash
python scripts/qkv/gen_qkv_multiframe_vectors.py \
  --KB 2 --C 2 --frames 16 --tokens 256 --out-dir build/sim-kb2-c2
```

Compile from the generated-vector directory so `$readmemh` finds the files:

```bash
iverilog -g2012 -s tb_qkv_eth_multiframe \
  -Ptb_qkv_eth_multiframe.KB=2 \
  -Ptb_qkv_eth_multiframe.C=2 \
  -Ptb_qkv_eth_multiframe.TX_PHASE_NS=7 \
  -o multiframe.vvp \
  ../../sim/qkv/tb_qkv_eth_multiframe.v \
  ../../rtl/ethernet/rosa_qkv_eth_top.v \
  ../../rtl/qkv/rosa_qkv_array_k.v \
  ../../rtl/qkv/rosa_qkv_core_k.v \
  ../../rtl/ethernet/rosa_status.v \
  ../../rtl/ethernet/iprecieve.v \
  ../../rtl/ethernet/ipsend.v \
  ../../rtl/ethernet/crc.v
vvp multiframe.vvp
```

Repeat with different `TX_PHASE_NS` values to exercise asynchronous MII clock
phase relationships. The regression used phases 1, 7, 13, 19, 25, 31 and 37 ns.

`tb_qkv_eth_abnormal.v` covers:

- bad Ethernet CRC drop;
- short declared payload drop;
- recovery on the first valid frame after a drop;
- duplicate valid frames;
- reset during processing and first-frame recovery.

## 7. Clock-domain and reset rules

MII RX and TX are separate 25 MHz clock domains.

Required rules:

1. mechanical reset asserts asynchronously and de-asserts synchronously in
   each clock domain;
2. the RX-domain completion level is synchronized into TX and converted to a
   one-cycle event before triggering `ipsend`;
3. TX RAM read request detection, read pointer and read data stay entirely in
   the TX clock domain;
4. `tx_finish` is stretched and synchronized back to RX;
5. receiver re-arm includes completed TX, dropped frame, and asserted reset.

Do not sample the short `read_udp_fifo` pulse in the RX clock domain. Doing so
can miss a read request and duplicate the previous 32-bit reply word.

Parallel QKV channels do not necessarily finish in the same cycle. The array
must latch per-channel result and completion state; a direct combinational
`&y_valid` can lose completion events.

## 8. Quartus build for AC620

Open:

```text
hardware/ac620/rosa_qkv_eth.qpf
```

The checked-in QSF uses only repository-relative paths. Set parameters in
`rosa_qkv_eth.qsf`:

```tcl
set_parameter -name T 256
set_parameter -name KB 2
set_parameter -name C 2
set_parameter -name HAS_SEG 0
```

Alternative tested settings:

```tcl
set_parameter -name KB 4
set_parameter -name C 1
```

Run a full compile:

```bash
quartus_sh --flow compile hardware/ac620/rosa_qkv_eth
```

Do not treat Map as final. Verify all of the following:

- Fitter status is successful;
- final LE/register/memory usage fits the target;
- TimeQuest setup and hold slack are positive in all models;
- TNS is zero;
- Assembler generated a new SOF after the current source change.

## 9. Programming and hardware regression

Program the generated SOF using Quartus Programmer or:

```bash
quartus_pgm -c "USB-Blaster [USB-0]" -m JTAG \
  -o "p;hardware/ac620/output_files/rosa_qkv_eth.sof"
```

Configure the host Ethernet interface for the same subnet. The default Python
client uses host `192.168.0.3`, FPGA `192.168.0.2`, UDP port `0x8000`.
The FPGA does not need to answer ICMP for UDP testing to work.

Strict content regression:

```bash
python scripts/qkv/rosa_qkv_hw_test.py \
  --KB 2 --C 2 --frames 1000 --T 256 --progress-every 100
```

The client checks exact reply length and every channel/token result. A reply of
the correct length alone is not considered a pass.

Benchmark CPU and FPGA together:

```bash
python scripts/qkv/benchmark_qkv.py \
  --KB 2 --C 2 --T 256 \
  --software-iterations 1000 --fpga-frames 1000 \
  --out-prefix results/qkv/kb2_c2_local
```

For KB4, use `--skip-bruteforce` for long optimized-SAM runs. The direct
260222 oracle is orders of magnitude slower and should use a smaller sample
count.

## 10. Porting

When targeting another board:

1. retain `rosa_qkv_core_k` and `rosa_qkv_array_k`;
2. replace the Ethernet front end or wrap the array with AXI-Stream, PCIe,
   UART, or another transport;
3. preserve the separate `nomatch` bit;
4. keep per-channel completion latching;
5. re-run semantic, core, malformed-frame, CDC-phase and hardware soak tests;
6. synthesize the exact configuration and use fitted resources, not estimates.

For higher throughput, aggregate multiple sequences per transaction or use a
lower-overhead interface. The current UDP benchmark includes substantial host
network scheduling latency and is not a pure core-cycle measurement.
