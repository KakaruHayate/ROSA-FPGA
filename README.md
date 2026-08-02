# RWKV8-ROSA-FPGA

[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/KakaruHayate/RWKV8-ROSA-FPGA)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**English (default)** | [中文说明](#中文说明)

FPGA implementations of Rapid Online Suffix Automata (ROSA) used in [RWKV-v8 "Heron"](https://github.com/BlinkDL/RWKV-LM/tree/main/RWKV-v8). The repository contains the original 1-bit path, a parameterized single-stream K-ary path, and a parameterized three-stream **rosaQKV** path, with software gold models, RTL simulation, MII/UDP integration, Quartus projects, hardware correctness tests, and CPU/FPGA benchmarks.

> **AI-generated code disclosure:** The RTL, scripts, tests, and documentation in this repository were generated with AI assistance and then reviewed and validated through software oracles, RTL simulation, Quartus implementation reports, and physical FPGA tests. AI generation does not replace verification; the evidence and known limits are documented below.

## Why this project matters

RWKV-v8 explores ROSA as a discrete online memory mechanism. This project turns that algorithm into inspectable, synthesizable hardware and provides a reproducible bridge from upstream Python semantics to cycle-driven RTL and a physical Ethernet-connected FPGA. It is useful for:

- studying suffix-automaton-based neural memory without hiding behavior in a software runtime;
- measuring memory, logic, timing, and transport bottlenecks separately;
- validating algorithm changes against independent software references;
- building a base for larger FPGA, SoC FPGA, PCIe, AXI, or streaming accelerator experiments.

This is an algorithm accelerator and verification platform, not a complete RWKV language-model accelerator.

## Upstream correspondence and citations

| This repository | Width | Upstream RWKV-v8 reference | Relationship |
|---|---:|---|---|
| `rtl/rosa_core.v` | 1 bit | [`251014_rosa_1bit_layer.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251014_rosa_1bit_layer.py), [`251016_rosa_1bit_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251016_rosa_1bit_run.py) | Original single-stream ROSA baseline |
| `rtl/rosa_k/rosa_core_k.v` | 2/4/8 bit | [`251018_rosa_4bit_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251018_rosa_4bit_run.py) | Parameterized single-stream K-ary extension; KB4 follows the upstream single-stream semantics |
| `rtl/qkv/rosa_qkv_core_k.v` | 1 bit | [`251024_rosaQKV_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251024_rosaQKV_run.py), [`260212_rosa1bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260212_rosa1bitLM_L12.py) | Three-stream Q/K/V ROSA with query-before-insert |
| `rtl/qkv/rosa_qkv_core_k.v` | 4 bit | [`260222_rosa4bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260222_rosa4bitLM_L12.py) | K-ary QKV longest/recent-match semantics |
| `rtl/qkv/rosa_qkv_core_k.v` | 2 bit | Same QKV semantic family | Intermediate parameterized extension; no separate upstream 2-bit file is claimed |

Primary project references:

- [RWKV-LM](https://github.com/BlinkDL/RWKV-LM)
- [RWKV-v8 directory and overview](https://github.com/BlinkDL/RWKV-LM/tree/main/RWKV-v8)
- [RWKV-v8 ROSA overview image](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-8-ROSA.png)

## Implemented algorithms

### 1. Single-stream ROSA

For each input symbol `x[i]`, the core extends an online suffix automaton, then follows the current state's suffix chain to find the longest state with a previous end position. It emits the symbol that followed the most recent valid occurrence, or asserts `nomatch`.

Implemented widths:

- original 1-bit core;
- parameterized dense KB2 and KB4 cores;
- KB8 functional RTL reference for simulation only.

### 2. rosaQKV

For each token and channel, the QKV core:

1. resumes a persistent `(node, length)` query cursor;
2. walks `Q` through the automaton built from earlier `K` symbols;
3. follows suffix links to the longest usable previous match;
4. returns the successor `V` symbol, or a separate `nomatch` flag;
5. inserts the current `K` symbol and updates end positions.

The query happens **before** insertion. Replacing this core with the older single-stream 4-bit ROSA changes the algorithm and is not valid.

## Supported and verified configurations

| Path | Configuration | Functional RTL | Quartus fit | Physical FPGA |
|---|---|---|---|---|
| Original single-stream | 1-bit array | Yes | Yes | Yes |
| K-ary single-stream | KB2/C4 | Yes | Yes | 1,024,000 channel-token checks, 0 errors |
| K-ary single-stream | KB4/C1 | Yes | Yes | 256,000 channel-token checks, 0 errors |
| K-ary single-stream | KB8/C1 | Yes, simulation reference | No: memory infeasible | No |
| rosaQKV | KB1/C4 | Yes | Yes | 102,400 channel-token checks, 0 errors |
| rosaQKV | KB2/C2 | Yes | Yes | 3,082,240 channel-token checks, 0 errors |
| rosaQKV | KB4/C1 | Yes | Yes | 1,541,120 channel-token checks, 0 errors |
| rosaQKV | KB8/C1 | Storage analysis only | No: memory infeasible | No |

Simulation also covers bad CRC, incorrect length, duplicate requests, asynchronous RX/TX clock phases, reset during processing, and first-frame recovery. A physical KEY reset produced an observable interruption followed by an immediately correct frame and 20 consecutive correct recovery frames.

## Architecture and current bottlenecks

```text
Host gold/test client
        │ UDP over 100-Mbit MII Ethernet
        ▼
Ethernet RX + CRC + strict length checking (E_RXC domain)
        ▼
Frame buffers → ROSA / rosaQKV channel array
        ▼
Dual-clock reply RAM + explicit CDC handshakes
        ▼
Ethernet TX + CRC (E_TXC domain)
```

The main bottlenecks are different for computation, storage, and system transport:

1. **Dense transition memory grows exponentially with symbol width.** Every possible SAM state stores one destination for each symbol, so transition storage is `MAX_N × 2^KB × AW`.
2. **Cyclone IV M9K capacity and organization limit channel count.** KB4 consumes much more embedded RAM per channel than KB2; KB8 is impossible in dense form on EP4CE10.
3. **The current core processes one token per multi-cycle state-machine transaction.** Suffix-link traversal and end-position propagation are iterative rather than deeply pipelined.
4. **UDP fixed cost dominates small jobs.** KB4/C1 performs only 256 channel-token checks per request, so host scheduling and network tail latency can exceed core work.
5. **The byte protocol limits packing.** QKV requires `C×KB <= 8` for requests and `C×(KB+1) <= 8` for replies. The single-stream board protocol uses a 16-bit result word to support KB2/C4.

## Why dense 8-bit cannot run on EP4CE10

The dense transition table requires:

```text
transition_bits = MAX_N × 2^KB × AW
```

At `T=256`, `MAX_N=512`, `AW=9`:

| KB | Alphabet | Transition bits per channel |
|---:|---:|---:|
| 1 | 2 | 9,216 |
| 2 | 4 | 18,432 |
| 4 | 16 | 73,728 |
| 8 | 256 | 1,179,648 |

EP4CE10 provides only **423,936 embedded memory bits in total**. One KB8 transition table alone needs about **2.78× the entire device memory**, before suffix links, lengths, end positions, V history, frame buffers, CRC, and control logic. Therefore the checked-in KB8 single-stream core is a **functional simulation reference**, not an EP4CE10 synthesis or hardware claim.

A deployable 8-bit design requires a different architecture: sparse edge lists, banked hash tables, compressed transitions, external SRAM/DDR/HBM, or a substantially larger FPGA. These options trade deterministic single-cycle lookup for capacity and require new verification.

## CPU/FPGA benchmark with RWKV-v8 mapping

Method: `T=256`; single-process, single-thread pure Python SAM; FPGA figures are verified host→UDP→AC620→UDP→host round trips including the host network stack. Every reply was checked for exact length and every `y_sym`/`nomatch` result. Host CPU: Intel Xeon E5-2675 v3. Results are not a full neural-network benchmark.

| Configuration | RWKV-v8 correspondence | Implementation | Samples | Mean | Median | P95 | Throughput |
|---|---|---|---:|---:|---:|---:|---:|
| KB2/C2 QKV | Parameterized intermediate between [`260212`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260212_rosa1bitLM_L12.py) and [`260222`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260222_rosa4bitLM_L12.py) | Python SAM | 1,000 | 1.798 ms | 1.428 ms | 3.558 ms | 284,714 channel-token/s |
| KB2/C2 QKV | Same | FPGA UDP verified | 1,000 | 1.726 ms | 0.922 ms | 4.140 ms | 296,608 channel-token/s |
| KB4/C1 QKV | [`260222_rosa4bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260222_rosa4bitLM_L12.py) semantics | Python SAM | 1,000 | 0.714 ms | 0.619 ms | 1.410 ms | 358,422 channel-token/s |
| KB4/C1 QKV | Same | Python brute-force semantic oracle | 30 | 1,345.814 ms | 1,348.885 ms | 1,419.814 ms | 190 channel-token/s |
| KB4/C1 QKV | Same | FPGA UDP verified | 1,000 | 2.271 ms | 0.881 ms | 9.280 ms | 112,734 channel-token/s |

Ratios above 1 mean FPGA is faster:

- KB2/C2 FPGA vs Python SAM: **1.042× throughput**, **1.549× median-latency ratio**.
- KB4/C1 FPGA vs Python SAM: **0.315× throughput**; optimized Python is about 3.18× faster end to end.
- KB4/C1 FPGA vs the direct `260222` brute-force oracle: **592.65×**; this is a correctness-reference comparison, not a speedup over optimized CPU code.

See [`results/qkv/benchmark_2026-08-01.md`](results/qkv/benchmark_2026-08-01.md) for methodology and [`results/board_validation_2026-08-02.md`](results/board_validation_2026-08-02.md) for final board evidence.

## Repository layout

```text
rtl/rosa_k/                       parameterized single-stream KB2/4/8 RTL
rtl/qkv/                          parameterized rosaQKV KB1/2/4 RTL
rtl/ethernet/                     MII UDP, CRC, CDC, status, board top levels
sim/rosa_k/                       single-stream core regression
sim/rosa_k_udp/                   single-stream UDP normal/fault regression
sim/qkv/                          QKV core and UDP regression
scripts/rosa_k/, scripts/qkv/     gold models, semantic and hardware tests
hardware/ac620/                   default QKV KB2/C2 Quartus project
hardware/ac620_single_stream/     default single-stream KB2/C4 project
results/                          benchmark, resources, and validation reports
DEVELOPER.md                      bilingual implementation and porting guide
```

## Quick start

Requirements: Python 3.10+, Icarus Verilog, and Quartus II 13.0 for AC620 builds.

```bash
python scripts/rosa_k/run_core_regression.py --KB 2 --samples 20 --tokens 256
python scripts/rosa_k/run_core_regression.py --KB 4 --samples 20 --tokens 256
python scripts/rosa_k/run_core_regression.py --KB 8 --samples 20 --tokens 256

python scripts/qkv/run_core_regression.py --KB 1 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 2 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 4 --samples 20 --tokens 256
```

Open `hardware/ac620/rosa_qkv_eth.qpf` for the default QKV KB2/C2 build, or `hardware/ac620_single_stream/rosa_k_eth.qpf` for single-stream KB2/C4. See [DEVELOPER.md](DEVELOPER.md) before changing parameters, interfaces, or timing constraints.

## Scope and honesty of claims

- Hardware correctness means strict content comparison, not reply-length-only testing.
- FPGA benchmark numbers include transport and host scheduling unless explicitly stated otherwise.
- KB8 is not claimed to fit or run on EP4CE10.
- Upstream RWKV-v8 code is cited and linked; this repository does not claim authorship of the ROSA/rosaQKV algorithm.
- Generated Quartus databases and bitstreams are not committed; reproduce them from the relative-path projects.

## License

MIT. See [LICENSE](LICENSE).

---

# 中文说明

本项目实现 [RWKV-v8 "Heron"](https://github.com/BlinkDL/RWKV-LM/tree/main/RWKV-v8) 中 ROSA（Rapid Online Suffix Automaton）的 FPGA 版本，包含原始 1-bit 单流 ROSA、参数化 2/4/8-bit 单流 K 元 ROSA，以及参数化 1/2/4-bit 三流 rosaQKV。仓库同时提供软件金标、RTL 仿真、MII/UDP 通信、Quartus 工程、实机逐 token 验证和 CPU/FPGA benchmark。

> **AI 生成声明：** 本仓库中的 RTL、脚本、测试和文档由 AI 辅助生成，并经过软件 oracle、RTL 仿真、Quartus 报告和物理 FPGA 测试复核。AI 生成不等于正确，项目只声明有证据支持的功能和边界。

## 项目意义

ROSA 是 RWKV-v8 探索的离散在线记忆机制。本项目把上游 Python 算法转化为可检查、可综合、可测量的 RTL，使算法语义、存储代价、时序、CDC 和主机通信开销能够分别验证。它可作为更大 FPGA、SoC FPGA、PCIe、AXI 或流式加速器研究的基础，但目前不是完整 RWKV 语言模型加速器。

## 算法与上游对应

- 原始 1-bit 单流路径对应 [`251014_rosa_1bit_layer.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251014_rosa_1bit_layer.py) 和 [`251016_rosa_1bit_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251016_rosa_1bit_run.py)。
- 2/4/8-bit 单流 K 元核心以 [`251018_rosa_4bit_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251018_rosa_4bit_run.py) 的单流语义为基准。
- 1-bit QKV 对应 [`251024_rosaQKV_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251024_rosaQKV_run.py) 和 [`260212_rosa1bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260212_rosa1bitLM_L12.py)。
- 4-bit QKV 对应 [`260222_rosa4bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260222_rosa4bitLM_L12.py) 的最长/最近匹配语义。
- KB2 QKV 是同一语义族的参数化中间扩展；不声称上游存在独立 2-bit 文件。

rosaQKV 每个 token 先用持久化查询游标在历史 K 自动机中查询 Q，沿 suffix link 找到最长可用匹配并读取其后继 V，然后才插入当前 K。**查询先于插入**，因此不能用旧单流 4-bit 核心替代。

## 当前瓶颈

1. 稠密转移表随位宽按 `2^KB` 指数增长，是 KB8 的根本瓶颈。
2. EP4CE10 的 M9K 容量和组织方式限制 KB4 通道数。
3. 核心采用多周期状态机逐步遍历 suffix link 和更新 end position，尚未深流水化。
4. 小批次时 UDP 固定开销和 Windows 网络调度长尾会主导端到端延迟。
5. 当前字节协议限制 QKV 请求 `C×KB<=8`、回复 `C×(KB+1)<=8`。

## 8-bit 为什么无法在 EP4CE10 实现

在 `T=256`、`MAX_N=512`、`AW=9` 时，KB8 单通道稠密转移表需要：

```text
512 × 256 × 9 = 1,179,648 bits
```

EP4CE10 全器件只有 423,936 bits 嵌入式存储。仅转移表就需要全器件容量的约 **2.78 倍**，还没有计入 suffix link、长度、end position、V 历史、帧缓存、CRC 和控制逻辑。因此仓库中的单流 KB8 只作为功能仿真参考，不声称可综合或上板。

可部署的 KB8 需要稀疏边表、哈希转移、压缩结构、外部 SRAM/DDR/HBM 或更大 FPGA，并重新验证查找延迟和最坏情况行为。

## Benchmark 结论

- QKV KB2/C2：FPGA UDP 端到端吞吐为 296,608 channel-token/s，Python SAM 为 284,714，FPGA 为 **1.042×**；median 延迟比为 **1.549×**。
- QKV KB4/C1：FPGA 为 112,734 channel-token/s，Python SAM 为 358,422，FPGA 只有 **0.315×**，原因是单通道任务无法摊薄 UDP 和主机调度开销。
- FPGA 相对 `260222` 暴力语义 oracle 为 **592.65×**，该数字只能说明硬件远快于暴力正确性参考，不能作为相对优化 CPU 的加速比。

完整表格、上游对应和测试口径见英文主文及 [`results/qkv/benchmark_2026-08-01.md`](results/qkv/benchmark_2026-08-01.md)。

## 验证结论

单流 KB2/C4、KB4/C1 和 QKV KB1/C4/KB2/C2/KB4/C1 均有对应级别的 RTL、Quartus 或实机证据。新增单流实机测试分别完成 1,024,000 和 256,000 channel-token 零错误；QKV KB1/C4 完成 102,400 channel-token 零错误。物理 KEY 复位测试观察到真实中断，下一帧恢复并连续 20 帧正确。三套新增工程的 TimeQuest 未约束端口和路径均已归零，TNS 为 0。

详细开发、移植、更高端 FPGA 和其他通信方式扩展方案见 [DEVELOPER.md](DEVELOPER.md)。
