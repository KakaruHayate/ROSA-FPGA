# Developer Guide / 开发指南

**English (default)** | [中文开发指南](#中文开发指南)

This guide describes the algorithm/RTL boundary, verification flow, AC620 builds, timing and CDC rules, and practical routes to larger FPGA and alternative host interfaces.

> The code and documentation were generated with AI assistance and must be treated as untrusted until the relevant oracle, simulation, implementation, and hardware checks pass.

## 1. Design families

Do not merge the two algorithmic paths conceptually:

### Single-stream ROSA

```text
rtl/rosa_core.v                  original 1-bit implementation
rtl/rosa_k/rosa_core_k.v         parameterized KB2/4/8 implementation
rtl/rosa_k/rosa_array_k.v        parallel channel wrapper
rtl/ethernet/rosa_k_eth_top.v    16-bit-result UDP board integration
```

The parameterized path follows the upstream [`251018_rosa_4bit_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251018_rosa_4bit_run.py) single-stream behavior.

### Three-stream rosaQKV

```text
rtl/qkv/rosa_qkv_core_k.v        parameterized KB1/2/4 QKV core
rtl/qkv/rosa_qkv_array_k.v       parallel channel wrapper
rtl/ethernet/rosa_qkv_eth_top.v  byte-result UDP board integration
```

It corresponds to the QKV family in [`251024_rosaQKV_run.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/251024_rosaQKV_run.py), [`260212_rosa1bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260212_rosa1bitLM_L12.py), and [`260222_rosa4bitLM_L12.py`](https://github.com/BlinkDL/RWKV-LM/blob/main/RWKV-v8/260222_rosa4bitLM_L12.py).

QKV query occurs before insertion and keeps a persistent query cursor. The single-stream core is not a drop-in replacement.

## 2. Parameters and state storage

| Parameter | Meaning | Verified values |
|---|---|---|
| `T` | tokens per sequence | 256 board build; smaller simulation values supported |
| `KB` | bits per symbol | single-stream 1/2/4/8; QKV 1/2/4 |
| `C` | parallel channels | depends on RAM, logic, and protocol packing |
| `HAS_SEG` | optional display logic | 0 in fitted releases |

For `T=256`, `MAX_N=512`, `AW=9`, dense transition storage per channel is:

```text
KB1     9,216 bits
KB2    18,432 bits
KB4    73,728 bits
KB8 1,179,648 bits
```

This is only the transition table. The full design also needs suffix links, maximum lengths, end positions, query state, V history for QKV, frame buffers, and transport logic.

## 3. Core verification

Requirements:

- Python 3.10 or later;
- Icarus Verilog with SystemVerilog support.

Single-stream regression:

```bash
python scripts/rosa_k/run_core_regression.py --KB 2 --samples 20 --tokens 256
python scripts/rosa_k/run_core_regression.py --KB 4 --samples 20 --tokens 256
python scripts/rosa_k/run_core_regression.py --KB 8 --samples 20 --tokens 256
python scripts/rosa_k/verify_251018_semantics.py \
  --binary-max-tokens 12 --tokens 64 --samples 100
```

KB8 vectors store `[input][output][nomatch]` separately so legal values such as `0x80` and `0xff` cannot collide with no-match.

QKV regression:

```bash
python scripts/qkv/run_core_regression.py --KB 1 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 2 --samples 20 --tokens 256
python scripts/qkv/run_core_regression.py --KB 4 --samples 20 --tokens 256
python scripts/qkv/verify_260222_semantics.py \
  --binary-max-tokens 4 --tokens 256 --samples 100
```

A regression passes only when the simulator prints `RESULT: ALL PASS`. The direct references are correctness oracles, not performance baselines.

## 4. UDP protocols

### QKV byte protocol

For each token, the request contains packed Q, K, and V bytes. The reply contains one packed byte with a `(KB+1)`-bit `{nomatch, y_sym}` field per channel.

```text
C × KB       <= 8
C × (KB + 1) <= 8
```

Recommended EP4CE10 configurations: KB1/C4, KB2/C2, KB4/C1.

### Single-stream 16-bit reply protocol

The request contains one packed symbol byte per token. The reply uses a 16-bit word per token because KB2/C4 needs 12 bits to represent four independent five-outcome fields (no-match plus symbols 0..3).

```text
request: T bytes
reply:   2 × T bytes, network byte order per 16-bit packed result
C × KB       <= 8
C × (KB + 1) <= 16
```

## 5. UDP simulation

Generate single-stream vectors:

```bash
python scripts/rosa_k/gen_multiframe_vectors.py \
  --KB 2 --C 4 --frames 16 --tokens 64 --out-dir build/rosa-k-kb2-c4
```

Compile `sim/rosa_k_udp/tb_k_eth_multiframe.v` or `tb_k_eth_abnormal.v` with the single-stream top and shared Ethernet files. Repeat with multiple TX clock phase offsets.

For QKV, use `scripts/qkv/gen_qkv_multiframe_vectors.py` and the testbenches under `sim/qkv/`.

Fault regressions must cover:

- bad Ethernet CRC without a reply;
- strict IP/UDP length rejection;
- first valid frame after a drop;
- duplicate valid requests;
- reset during processing;
- first-frame recovery after reset.

## 6. CDC and reset invariants

MII RX and TX are independent 25 MHz clock domains. Preserve these rules:

1. Mechanical reset asserts asynchronously and releases synchronously through separate RX and TX synchronizers.
2. RX-domain completion is synchronized into TX and edge-detected into exactly one launch pulse.
3. TX reply-RAM request detection, pointer, and registered read data remain in the TX domain.
4. TX completion is stretched before synchronization back to RX.
5. Receiver re-arm includes successful TX, dropped frame, and asserted reset.
6. Per-channel completion and result values are latched; channels may finish on different cycles.

Do not sample the short TX RAM read-request pulse in RX. That failure mode can repeat a previous 32-bit word. Do not use a direct combinational `&y_valid` across parallel cores.

## 7. TimeQuest constraints

The checked-in SDC files define MII clocks, MII I/O delays, and asynchronous RX/TX clock groups. They also contain narrowly scoped exceptions:

- `rst` is false-pathed only to the reset synchronizer registers;
- constant and human-visible status outputs have no synchronous external timing requirement;
- display-output exceptions are valid only for `HAS_SEG=0`.

After a fitted build, run both ordinary STA and an unconstrained-path audit. Acceptance criteria:

- setup and hold slack positive in every model;
- TNS zero;
- unconstrained clocks zero;
- unconstrained input/output ports and paths zero;
- no ignored or unmatched SDC constraints.

Do not create broad clock-domain false paths to make warnings disappear. If `HAS_SEG=1`, replace the display exception with external 74HC595 timing constraints.

## 8. AC620 Quartus builds

QKV default KB2/C2:

```text
hardware/ac620/rosa_qkv_eth.qpf
```

Single-stream default KB2/C4:

```text
hardware/ac620_single_stream/rosa_k_eth.qpf
```

Alternative tested settings are QKV KB1/C4, QKV KB4/C1, and single-stream KB4/C1. Modify `KB` and `C` together and verify protocol width limits.

```bash
quartus_sh --flow compile hardware/ac620/rosa_qkv_eth
quartus_sh --flow compile hardware/ac620_single_stream/rosa_k_eth
```

Do not accept Map alone. Check Fitter, Assembler, TimeQuest, fresh output timestamps, resources, and the exact configuration encoded in the bitstream. Generated databases and SOF files are intentionally ignored by Git.

## 9. Hardware regression and benchmark

QKV strict content test:

```bash
python scripts/qkv/rosa_qkv_hw_test.py \
  --KB 2 --C 2 --frames 1000 --T 256 --progress-every 100
```

Single-stream strict content test:

```bash
python scripts/rosa_k/rosa_k_hw_test.py \
  --KB 2 --C 4 --frames 1000 --T 256 --progress-every 100
```

Physical reset test:

```bash
python scripts/qkv/physical_reset_test.py \
  --KB 1 --C 4 --duration 60 --required-recovery-passes 20
```

A physical reset pass requires an observed interruption followed by the required number of correct frames. Continuous traffic with no observed interruption is incomplete, not a pass.

Benchmark:

```bash
python scripts/qkv/benchmark_qkv.py \
  --KB 2 --C 2 --T 256 \
  --software-iterations 1000 --fpga-frames 1000 \
  --out-prefix results/qkv/kb2_c2_local
```

Keep per-token validation enabled. Separate three quantities in reports:

- pure core cycles, if measured by an RTL counter;
- FPGA transaction time;
- host end-to-end time including network and scheduling.

## 10. Porting to larger or newer FPGA

### Minimum porting layer

Retain the algorithm cores and replace:

- pin constraints and device family settings;
- embedded-memory inference if the new vendor does not map the packed RAM shape efficiently;
- reset primitives and CDC attributes if required;
- Ethernet MAC/PHY interface and timing constraints.

Always re-run semantic regression before synthesis, then post-fit timing and physical content tests.

### Recommended device classes

- **Mid-range FPGA with more BRAM:** enables more KB4 channels but does not solve dense KB8 unless memory exceeds the 1.18-Mbit/channel transition minimum plus overhead.
- **SoC FPGA (Zynq, Zynq UltraScale+, Agilex SoC):** place control, batching, and software orchestration on the CPU; connect the ROSA array through AXI-Stream/AXI4 and DMA.
- **High-end FPGA with URAM or HBM:** bank transitions by state/symbol, replicate metadata RAM, and batch many sequences to amortize interface cost.
- **External DDR/HBM architecture:** store sparse or dense transitions externally, add caches for hot states, and define deterministic behavior for misses and collisions.

Capacity alone is insufficient. Check memory port count, random-access latency, bank conflicts, routing pressure, and update bandwidth for suffix-link propagation.

### 8-bit architecture options

1. Sparse edge lists per state: low capacity for natural data, variable lookup latency.
2. Open-addressed or cuckoo hash transitions: bounded table size, collision and worst-case rules required.
3. Hybrid dense/sparse states: dense rows for high-degree states, sparse rows elsewhere.
4. External memory with on-chip cache: highest capacity, but latency hiding and batching become mandatory.
5. Alphabet remapping/compression: only valid if the model semantics preserve the mapping.

Every replacement must be checked against the direct semantic oracle, including clone states and most-recent end-position behavior.

## 11. Alternative communication interfaces

### AXI-Stream + DMA

Recommended for SoC FPGA or PCIe shell integration. Define independent request and response streams with explicit frame boundaries and configuration registers for `T`, `KB`, and `C`. Use DMA descriptors to batch many sequences. Preserve `nomatch` as a separate bit.

### PCIe

Use a vendor DMA bridge or open shell, map host buffers into request/response rings, and interrupt only per batch. PCIe removes UDP software-stack overhead but requires flow control, ordering, reset recovery, and error reporting.

### On-chip FPGA-to-FPGA links

For another FPGA or accelerator feeding ROSA, use AXI-Stream, Avalon-ST, FIFO-style ready/valid, or a deterministic serial link. Add sequence IDs so out-of-order or parallel engines can be reassembled safely.

### 1G/10G Ethernet

Replace the nibble MII front end with GMII/RGMII/XGMII or a vendor MAC. Keep CRC/length checking at the correct layer, increase frame batching, and recalculate I/O timing constraints. UDP remains useful for portability but should use multiple sequences per packet.

### UART/SPI

Suitable only for control, demonstrations, or low-rate correctness testing. Add framing, length, checksum, timeout, and resynchronization; these links are not competitive for throughput.

### Memory-mapped host interface

Expose command, status, and buffer windows through AXI4-Lite/Avalon-MM plus a high-throughput data path. Avoid per-token register transactions; transfer complete frames or batches.

## 12. Release checklist

Before publishing a change:

1. run all affected software/RTL regressions;
2. run `git diff --check`;
3. scan tracked text for absolute paths, usernames, host-specific identifiers, secrets, and conversation/process background;
4. verify all links and benchmark claims against source files;
5. rebuild every affected Quartus configuration;
6. inspect fitter, assembler, STA, unconstrained paths, and fresh artifacts;
7. run strict physical content tests if board behavior changed;
8. document limitations and AI-generated-code disclosure.

---

# 中文开发指南

## 1. 两条算法路径

旧单流 ROSA 与三流 rosaQKV 必须分开维护。单流参数化核心对应上游 `251018`；QKV 核心对应 `251024`、`260212` 和 `260222`。QKV 每个 token 先查询历史 K，再输出后继 V，最后插入当前 K，并保存查询游标；用单流 4-bit 核心替代会改变算法语义。

## 2. 验证流程

先运行独立软件语义对拍，再运行 RTL 回归。仿真必须明确输出 `RESULT: ALL PASS`。直接最长/最近匹配实现只作为正确性 oracle，不作为优化 CPU benchmark。

UDP 仿真还必须覆盖 bad CRC、严格长度、异常后首帧恢复、重复帧、处理中复位和复位后恢复。实机测试必须检查准确回复长度和全部 token 内容，不能只凭收到回复判断通过。

## 3. CDC 与复位

- E_RXC 和 E_TXC 是独立时钟域。
- 机械复位异步置位、每个时钟域独立同步释放。
- 完成信号进入 TX 后必须转换成一次性脉冲，防止重复回包。
- TX RAM 请求、读指针和数据寄存器必须全部留在 TX 域。
- TX 完成返回 RX 前需要拉宽并同步。
- 多通道结果必须分别锁存，不能直接组合 `&y_valid`。

## 4. TimeQuest 判据

SDC 需要包含 MII 输入/输出 delay、RX/TX 异步时钟组，以及仅到复位同步器端点的 `rst` 例外。`HAS_SEG=0` 时状态/常量输出可声明无同步时序要求；若启用显示器，必须按外部器件重新约束。

完整通过条件是 setup/hold 为正、TNS 为 0、未约束时钟和端口/路径全为 0，并且没有 ignored/unmatched SDC。禁止用宽泛 false path 隐藏真实 CDC。

## 5. 更高级 FPGA 扩展

更大 BRAM 可增加 KB4 通道，但 KB8 单通道转移表最低仍需 1.18 Mbit，必须预留其他状态和通信存储。SoC FPGA 适合用 AXI-Stream/AXI4 + DMA；高端带 URAM/HBM FPGA 适合 banked transition 和批处理；外部 DDR/HBM 方案需要片上 cache、延迟隐藏和冲突策略。

KB8 可研究稀疏边表、哈希转移、稠密/稀疏混合、外存缓存或语义允许时的 alphabet remap。任何新结构都必须重新验证 clone state、suffix link、最长匹配和最近 end-position 语义。

## 6. 其他通信方式

- **AXI-Stream + DMA：** SoC FPGA 和 PCIe shell 的首选，按批传输序列。
- **PCIe：** 使用请求/回复环形缓冲和批量中断，降低 UDP 固定开销。
- **FPGA-to-FPGA：** ready/valid、Avalon-ST 或 AXI-Stream，增加 sequence ID。
- **1G/10G Ethernet：** 替换 MII 为 GMII/RGMII/XGMII 或厂商 MAC，重新约束 I/O 时序并批量封包。
- **UART/SPI：** 仅适合低速演示和正确性测试，必须增加帧、长度、校验和重同步。
- **内存映射接口：** 控制面用 AXI4-Lite/Avalon-MM，数据面按帧或批量 DMA，避免逐 token 寄存器访问。

## 7. 发布检查

发布前运行受影响的全部回归、`git diff --check`、绝对路径和身份信息扫描、链接与 benchmark 一致性检查、完整 Quartus fit/asm/STA，并在板级行为变化时重新进行逐 token 实机测试。所有文档必须保留 AI 生成声明和不能实现部分的明确边界。
