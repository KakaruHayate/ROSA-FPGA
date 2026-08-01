# EP4CE10 QKV resource results

Target: Cyclone IV E EP4CE10F17C8, T=256, Quartus II 13.0.

## Core-array exploration

The following Analysis & Synthesis matrix excludes Ethernet, CRC, frame buffers, and status logic.

| KB | Channels | Logic elements | Registers | Memory bits | Result |
|---:|---:|---:|---:|---:|---|
| 1 | 1 | 1,346 | 716 | 23,040 | feasible |
| 1 | 2 | 2,697 | 1,432 | 46,080 | feasible |
| 1 | 4 | 5,395 | 2,864 | 92,160 | feasible |
| 2 | 1 | 1,953 | 1,045 | 32,256 | feasible |
| 2 | 2 | 3,907 | 2,090 | 64,512 | feasible |
| 2 | 4 | — | — | — | does not fit with useful board-level margin |
| 4 | 1 | 5,486 | 1,991 | 87,552 | feasible |
| 4 | 2 | — | — | — | does not fit |
| 4 | 4 | — | — | — | does not fit |

## Fitted AC620 UDP configurations

These results include the QKV array, MII UDP RX/TX, CRC checking, RX/TX buffers, CDC logic, and status output.

| Configuration | Logic elements | Registers | Memory bits | Slow 85 C setup slack (RX/TX) | Hold slack (RX/TX) | TNS |
|---|---:|---:|---:|---:|---:|---:|
| KB2/C2 | 4,493 | 3,109 | 69,120 | 10.009 / 13.436 ns | 0.422 / 0.485 ns | 0 |
| KB4/C1 | 6,017 | 2,896 | 91,904 | 9.911 / 13.757 ns | 0.454 / 0.485 ns | 0 |

Both configurations passed multi-phase MII/UDP simulation, malformed-frame recovery simulation, and hardware content-checked soak tests.

## Why dense 8-bit does not fit EP4CE10

The core stores a dense transition destination for every symbol at every possible SAM node:

`transition_bits = MAX_N × 2^KB × AW`

For T=256, `MAX_N=512` and `AW=9`:

| KB | Alphabet | Transition RAM per channel |
|---:|---:|---:|
| 1 | 2 | 9,216 bits |
| 2 | 4 | 18,432 bits |
| 4 | 16 | 73,728 bits |
| 8 | 256 | 1,179,648 bits |

A single 8-bit channel needs about **1.18 Mbit for transitions alone**. EP4CE10 provides 423,936 embedded memory bits in total. The transition table is therefore about **2.78 times the entire device memory**, before suffix links, max lengths, end positions, V history, Ethernet buffers, or protocol logic are counted.

The current 8-bit dense architecture is consequently not implementable on EP4CE10. Supporting 8-bit symbols requires a different transition representation, such as sparse edge lists, hashed transitions, external memory, or a larger FPGA. Such an architecture is not interchangeable with the verified dense 1/2/4-bit core and is not claimed as implemented here.
