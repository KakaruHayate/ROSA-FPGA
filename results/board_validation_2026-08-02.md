# AC620 / EP4CE10 board validation — 2026-08-02

[中文](#中文摘要)

## Scope and evidence policy

This report records the remaining feasible board-level configurations and reset recovery tests. Dense 8-bit is excluded because one transition table already exceeds all embedded memory on EP4CE10.

Evidence was taken from Quartus reports, fresh artifacts, protocol-specific behavior, strict reply-length checks, and complete per-token/per-byte comparison with software gold.

## Implementation and timing

Target: Cyclone IV E `EP4CE10F17C8`, Quartus II 13.0, `T=256`.

| Design | Logic elements | Memory bits | Worst setup slack | Worst hold slack | SOF checksum |
|---|---:|---:|---:|---:|---|
| Single-stream KB2/C4 | 6,862 / 10,320 (66%) | 134,144 / 423,936 (32%) | 9.332 ns | 0.161 ns | `0x007B744F` |
| Single-stream KB4/C1 | 5,626 / 10,320 (55%) | 89,856 / 423,936 (21%) | 9.388 ns | 0.199 ns | `0x00687210` |
| QKV KB1/C4 | 5,782 / 10,320 (56%) | 97,280 / 423,936 (23%) | 9.474 ns | 0.173 ns | `0x005DF402` |

All three fitted designs have zero TNS and positive setup/hold slack. A standalone TimeQuest `report_ucp` audit identified the original unconstrained ports as only the asynchronous mechanical reset and non-synchronous status/constant outputs. The checked-in SDC files now use endpoint-scoped reset exceptions and explicit no-timing-requirement output exceptions. Reruns reported:

- unconstrained clocks: 0;
- unconstrained input ports/paths: 0/0;
- unconstrained output ports/paths: 0/0;
- setup and hold fully constrained;
- no ignored or unmatched SDC constraints;
- 0 errors and 0 warnings.

The display exceptions apply to the validated `HAS_SEG=0` builds. Enabling the display requires new constraints based on the external device timing.

## Simulation and hardware correctness

Single-stream KB2/C4 and KB4/C1 passed normal multi-frame UDP simulation and abnormal cases covering bad CRC, short frames, first-frame recovery, duplicate requests, reset during processing, and post-reset recovery.

| Design | Hardware frames | Channel-token checks | Failed | Retries | Content errors |
|---|---:|---:|---:|---:|---:|
| Single-stream KB2/C4 | 1,000 | 1,024,000 | 0 | 0 | 0 |
| Single-stream KB4/C1 | 1,000 | 256,000 | 0 | 0 | 0 |
| QKV KB1/C4 | 100 | 102,400 | 0 | 0 | 0 |

Each design also passed protocol probes and smoke tests after programming.

## Physical reset recovery

With QKV KB1/C4 under continuous verified UDP traffic, a physical KEY reset produced one observable interruption at frame 4405. Frame 4406 was the first correct reply after reset, followed by 20 consecutive correct frames and zero token-content errors. This directly validates asynchronous assertion, per-domain synchronized release, and receiver re-arm behavior.

The board was then restored to the recommended public QKV KB2/C2 image and verified with 1,024 channel-token checks and zero errors.

## 中文摘要

本报告补齐了所有可在 AC620 / EP4CE10 上实现但此前缺少证据的配置：旧单流 KB2/C4、旧单流 KB4/C1、QKV KB1/C4，以及运行中的物理 KEY 复位恢复。

三套工程均完成拟合和 TimeQuest 复核，最差 setup/hold 均为正，TNS 为 0；未约束时钟、输入端口/路径、输出端口/路径全部归零。约束修复只覆盖机械异步复位同步器和无外部同步采样要求的状态/常量输出，没有放宽 MII 数据路径或 CDC 数据路径。

实机逐 token/逐字节验证结果分别为：单流 KB2/C4 共 1,024,000 channel-token、单流 KB4/C1 共 256,000 channel-token、QKV KB1/C4 共 102,400 channel-token，全部 0 failed、0 retries、0 content errors。人工按下 KEY 后观察到真实通信中断，下一帧即恢复，并连续 20 帧正确。最后板卡已恢复到公开推荐的 QKV KB2/C2 配置。
