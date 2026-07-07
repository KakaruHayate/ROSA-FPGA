# ROSA-FPGA

[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/KakaruHayate/ROSA-FPGA)

FPGA accelerator for the **Rapid Online Suffix Automaton (ROSA)** — a core
component of RWKV-v8's sequence mixing mechanism.

Implements the standard 1-bit Suffix Automaton (SAM) in hardware on a
Cyclone IV E (EP4CE10), achieving **6× throughput** over pure Python
despite a 25 MHz MII Ethernet bottleneck.

## What is ROSA?

ROSA (Rapid Online Suffix Automaton) is an online algorithm that builds
a suffix automaton incrementally over a binary sequence. For each position
`i`, it finds the longest suffix of `x[:i+1]` that occurred before,
and outputs `y[i] = x[e+1]` (the symbol that followed the previous
occurrence), or `-1` if no such suffix exists.

Reference: [RWKV-v8 (251014_rosa_1bit_layer.py)](https://github.com/BlinkDL/RWKV-LM)

## Repository Structure

```
ROSA-FPGA/
├── rtl/                    # Verilog RTL source
│   ├── rosa_core.v         # Single-channel SAM core (23-state FSM)
│   ├── rosa_array.v        # C-channel parallel wrapper
│   └── tb_rosa_core.v      # Icarus Verilog testbench
├── scripts/
│   ├── gen_gold.py         # Pure Python gold reference
│   └── benchmark.py        # Cross-platform benchmark harness
├── results/
│   └── benchmark.txt       # Benchmark results
├── README.md               # This file
└── DEVELOPER.md            # Migration and development guide
```

## Hardware Requirements

### Tested Configuration

| Component | Detail |
|-----------|--------|
| FPGA Board | AC620 (Altera) with EP4CE10F17C8N |
| PHY | RTL8201CP (10/100M MII) |
| Clock | 25 MHz (from PHY, E_RXC / E_TXC) |
| FPGA Logic | 4,914 LE (48%), 18 M9K (39%) |
| Host Connection | Wired Ethernet, static IP 192.168.0.0/24 |
| FPGA IP/MAC | 192.168.0.2 / 00:0a:35:01:fe:c0 |
| Host IP/MAC | 192.168.0.3 / (adapter-specific) |
| Protocol | UDP port 0x8000 |
| Toolchain | Quartus II 13.0, Icarus Verilog 12.0 |

### Minimum Requirements

- Any Cyclone IV / Max 10 / similar FPGA with ≥ 4 M9K blocks and ≥ 3K LE
- Ethernet PHY with MII interface (or UART, see DEVELOPER.md)
- Quartus (or open-source toolchain) for synthesis

## Protocol

The FPGA communicates via UDP on port 0x8000:

```
Request:  T bytes, byte k = {ch3_bit, ch2_bit, ch1_bit, ch0_bit}
          (low 4 bits, one bit per channel)
Reply:    T bytes, byte k = {y3[1:0], y2[1:0], y1[1:0], y0[1:0]}
          y encoding: 00 = -1, 01 = 0, 10 = +1
```

The FPGA processes all 4 channels in parallel. Each frame is an independent
sequence — the FPGA resets its SAM cores at the start of each frame.

## Quick Start

### 1. Simulate the RTL

```bash
# Install Icarus Verilog (iverilog)
cd rtl
iverilog -g2012 -o tb_rosa_core.vvp tb_rosa_core.v rosa_core.v
vvp tb_rosa_core.vvp
```

### 2. Generate Python gold reference

```bash
cd scripts
python gen_gold.py --T 256 --samples 1000 --out gold.npz
```

### 3. Run the benchmark

```bash
# Requires a configured FPGA board
python benchmark.py --T 256 --W 256 --reps 3

# Skip FPGA test (benchmark Python and Torch only)
python benchmark.py --T 256 --W 256 --reps 3 --no-fpga
```

### 4. Synthesize for your board

See [DEVELOPER.md](DEVELOPER.md) for migration instructions.

## Benchmark

```
Job: 256 channels x 256 tokens = 65,536 SAM ops
────────────────────────────────────────────────────────────
Implementation      job time    tokens/s    vs Python  acc
────────────────────────────────────────────────────────────
Python (list)       450.9 ms    145,347      1.00x    gold
Torch CPU           465.9 ms    140,680      0.97x    100%
Torch CUDA          514.2 ms    127,444      0.88x    100%
FPGA (UDP)           73.7 ms    888,697      6.11x    100%
────────────────────────────────────────────────────────────
```

## Architecture

```mermaid
graph LR
    A[UDP RX] --> B[RX Buffer]
    B --> C[rosa_array]
    C --> D[TX Buffer]
    D --> E[UDP TX]

    subgraph C [rosa_array]
        C0[rosa_core #0]
        C1[rosa_core #1]
        C2[rosa_core #2]
        C3[rosa_core #3]
    end
```

Each `rosa_core` implements a 23-state FSM that cycles through:

1. **INSERT**: Add the new token to the SAM (create node, walk suffix links,
   write transitions, clone if needed)
2. **QUERY**: Walk suffix links from `g` to find the last occurrence's
   successor symbol
3. **ENDPOS**: Update `endpos` values along the suffix link chain

The FSM uses 4 dual-port M9K RAM blocks per channel (trans, link, depth,
endpos) with per-field write enables to prevent stale-data corruption.

## 作者注

在作者[Peng Bo](https://github.com/BlinkDL)发布[ROSA](https://zhuanlan.zhihu.com/p/1960369250049951081)后，很多人质疑其究竟是否可以训练以及这个东西现在的硬件到底能不能跑。

当时便有了一个念头是否可以在FPGA上运行ROSA，在自己的认知里ROSA机制非常适合在FPGA上运算，奈何本人当年也是学艺不精，仅仅看了些入门课程就草草放弃了相关学习，如今已经功力散尽。

早些时候的Vibe coding模型编写verilog也是纯属扯淡。近日无事，翻出了当年的开发板，一开始让DeepseekV4PRO编写，然而一直卡在仿真，烧了近3亿token。

正当要放弃时经人提醒可以让fable 5试试，结果直接秒杀。看着claude code在直接调试我的开发板，仿佛看见原子弹爆炸后面忘了。

总之结果是比较积极的，一个十六年前的芯片用0.2w的功耗在eager实现里跑出了6x的速度。当然现在ROSA已经有了很多又快又能在GPU跑又能训练的变种了，这个意义不是很大。仅供娱乐。

IO用的网线，芯片本身算力也不太行，如果用现在的芯片在PCIE上应该有更好的结果。

## License

MIT
