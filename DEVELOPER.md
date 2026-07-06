# Developer Guide — Porting ROSA-FPGA to New Hardware

This document covers migrating the ROSA SAM accelerator to different
FPGA boards and communication interfaces.

## Architecture Overview

```
┌─────────────────────────────────────────────────┐
│  Host PC (Python / C++ client)                  │
│  ┌─────────────┐   ┌──────────────────────────┐ │
│  │ gen_gold.py │   │ benchmark.py / client     │ │
│  └─────────────┘   └───────────┬──────────────┘ │
│                                │ UDP / UART      │
└────────────────────────────────┼─────────────────┘
                                 │
┌────────────────────────────────┼─────────────────┐
│  FPGA                          │                  │
│  ┌──────────────┐   ┌──────────▼──────────────┐  │
│  │ Comm IF      │◄──│ Control FSM             │  │
│  │ (UDP / UART) │   │ (frame ↔ token dispatch)│  │
│  └──────────────┘   └──────────┬──────────────┘  │
│                                │ x_bits[3:0]     │
│                        ┌───────▼────────┐       │
│                        │  rosa_array    │       │
│                        │  C=4 channels  │       │
│                        │  y_idx[7:0]    │       │
│                        └───────┬────────┘       │
│                                │                 │
│  ┌──────────────┐   ┌──────────▼──────────────┐  │
│  │ Comm IF TX   │◄──│ TX Buffer               │  │
│  │ (UDP / UART) │   │ (NWORD × 32)             │  │
│  └──────────────┘   └─────────────────────────┘  │
└──────────────────────────────────────────────────┘
```

## Module Dependencies

```
rosa_eth_top      (top-level integration: UDP + rosa_array + buffer)
├── rosa_array    (channel controller)
│   └── rosa_core (× C)  ← standalone, reusable
├── iprecieve     (UDP RX — board-specific)
├── ipsend        (UDP TX — board-specific)
└── crc           (CRC32 — board-specific)
```

**`rosa_core.v`** and **`rosa_array.v`** are fully portable.
The top-level integration (`rosa_eth_top.v` and communication modules)
are board-specific and must be adapted.

## Porting Steps

### 1. Determine T and C

- `T` = sequence length (max 256 with 8-bit token counter, 512 with 9-bit)
- `C` = parallel channels (4 in default implementation)
- Node memory = (2T - 1) × (2 × 9 + 9 + 9 + 9) bits ≈ (2T) × 40 bits
- M9K blocks ≈ ceil(N / 512) × 4 (one block per RAM array up to 9b × 512)

Typical configurations for common FPGAs:

| FPGA | LEs | M9K/M10K | Max T×C | Resource usage |
|------|-----|----------|---------|---------------|
| EP4CE10 | 10K | 46 M9K | 256×4 | 4,914 LE, 18 M9K |
| EP4CE22 | 22K | 153 M9K | 256×8 | ~7K LE, ~30 M9K |
| EP4CE55 | 55K | 260 M9K | 512×8 | ~15K LE, ~50 M9K |

### 2. Choose Communication Interface

#### Option A: Ethernet (UDP) — as tested

```
Pros: Higher throughput, standard protocol
Cons: Requires PHY, MAC, IP/UDP stack (~800 LE, 3 M9K)

Porting: Replace iprecieve/ipsend/crc with your PHY's interface.
         Keep the frame protocol (request/response byte layout).
```

#### Option B: UART (Serial)

```
Pros: No PHY needed, ~150 LE, single USB cable
Cons: Lower throughput (~46K tok/s at 921600 baud vs 889K via Ethernet)

Implementation sketch for UART:

1. UART RX: receive T bytes at 921600 baud (or higher)
2. Feed to rosa_array as tokens arrive
3. UART TX: send T bytes of results back

Protocol: same byte layout as UDP, just over serial.
```

#### Option C: PCIe / AXI (for SoC FPGAs)

```
For Zynq / Intel SoC / Agilex:

1. Connect rosa_array to an AXI4-Stream interface
2. Use DMA to transfer frame data without CPU intervention
3. Throughput limited only by the SAM processing latency (~70 cycles/token)

Frame format: same byte layout, streaming via AXI-Stream.
```

### 3. Adapt the Clock Domain

- `rosa_core.v` runs on a single clock (clk)
- The default integration uses E_RXC (25 MHz from PHY)
- For higher throughput, clock the core at the FPGA's maximum
  (78 MHz on EP4CE10, 100+ MHz on newer FPGAs)
- Token processing takes 25–200 clock cycles depending on suffix
  chain length (average ~70 cycles for T=256)

### 4. Verify with Icarus

```bash
cd rtl
iverilog -g2012 -o tb_rosa_core.vvp tb_rosa_core.v rosa_core.v
vvp tb_rosa_core.vvp
# Expected: 24 checks, 0 errors
```

For random regression:

```bash
cd scripts
python gen_gold.py --T 256 --samples 100 --seed 42
cd ../rtl
# Feed vectors through testbench or FPGA and compare
```

## Performance Optimization

### Bottleneck Analysis (EP4CE10 @ 25 MHz)

```
┌────────────────────────────────────────────────────┐
│ Host Python → UDP sendto (≈100 µs)                 │
│ FPGA: Ethernet RX (≈200 µs @ 25 MHz MII)           │
│ FPGA: rosa_array (≈20–150 µs per 256-token frame)  │
│   ├── INSERT: 10–50 cycles/token (avg 20)          │
│   ├── QUERY:  5–20 cycles/token (avg 8)            │
│   └── ENDPOS: 5–30 cycles/token (avg 12)           │
│ FPGA: Ethernet TX (≈200 µs @ 25 MHz MII)           │
│ Host Python → UDP recvfrom (≈100 µs)               │
└────────────────────────────────────────────────────┘
```

**Dominant bottlenecks** (in order):

1. **UDP round-trip latency** (~3 ms per frame, mostly in host
   network stack, not FPGA)
2. **MII bandwidth** (25 MHz × 4 bits = 12.5 MB/s, ~200 µs per
   256-byte frame each direction)
3. **Actual SAM compute** (fastest of all stages on FPGA)

### To increase throughput

| Approach | Effort | Gain | Notes |
|----------|--------|------|-------|
| UART @ 3 Mbps | Low | ~1.5× | No PHY needed |
| RGMII / Gigabit | High | ~40× | Requires GbE PHY |
| Batch protocol | Low | ~2× | Multiple frames per transaction |
| Higher FPGA clock | Low | ~2–3× | Clock from PLL, not PHY |
| On-chip buffer | Medium | ~5× | DMA, no host per frame |
| PCIe on SoC FPGA | High | ~100× | Zynq / Agilex |

## Extending the Design

### Larger T (sequence length)

- Increase `AW` parameter from 9 to `ceil(log2(2T))`
- Increase `ram_link`, `ram_depth` widths
- Increase token counter `i` from 8 bits to `ceil(log2(T))`
- Update MAX_N (needs to be ≥ 2T - 1)
- For T > 256, M9K depth may not suffice → migrate to external SDRAM

### More Channels (C)

- `rosa_array.v` already supports arbitrary C (via parameter)
- Each channel adds ~300 LE and 4 M9K
- For C > 4, the frame protocol needs more bits per byte

### Folded SAM (run-length compressed)

- The ROSA-Tuning variant only extends the SAM when the symbol changes
- Reduces node count from 2T to 2R (R = run count)
- Increases throughput for long series of identical tokens
- Modify `rosa_core.v` by adding a `prev_x` register and gating
  the S_NEW → S_CHK transition on x_bit change

## Troubleshooting

### "No match" errors on FPGA

- Check `c[0] = INVALID` — root's link must be null to terminate walks
- Verify `bit_hist` is NOT cleared per-token (only shifted)
- Check per-field write enables are correct

### Timing failures in Quartus

- The default 25 MHz clock has large timing margin
- For higher clock speeds, pipeline the `b_rdata_* → b_pt → next_state` path
- Add register stages between RAM read outputs and combinational logic
- Use `FAST_INPUT_REGISTER` / `FAST_OUTPUT_REGISTER` on MII pins

### UDP timeouts

- Verify static ARP entry on host: `arp -s 192.168.0.2 00-0a-35-01-fe-c0`
- Check firewall is not blocking UDP port 0x8000
- FPGA does not respond to ICMP ping — use UDP echo test